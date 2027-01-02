require "queryflow-engine"

module QueryFlow
  module Search
    # Registers vectorized full-text search SQL UDFs onto `session`:
    # - `fts_match(text, query)` -> `Bool` (all query terms must appear)
    # - `fts_match_any(text, query)` -> `Bool` (any query term matches)
    # - `fts_query(text, lucene_query)` -> `Bool` (full Lucene boolean/phrase/wildcard/fuzzy syntax)
    # - `bm25_score(text, query)` -> `Float64` (Okapi BM25 relevance score)
    #
    # Optionally accepts global corpus-wide BM25 stats (`corpus_stats` or explicit
    # `doc_count`, `avgdl`, `df`) so `bm25_score` produces consistent rankings across
    # batches and cold storage segments.
    #
    # ```
    # session = QueryFlow::Session.new
    # QueryFlow::Search.register_all(session)
    # ```
    def self.register_all(
      session : Session,
      analyzer : Analyzer = Analyzer.new,
      k1 : Float64 = 1.2,
      b : Float64 = 0.75,
      corpus_stats : CorpusStats? = nil,
      doc_count : Int64? = nil,
      avgdl : Float64? = nil,
      df : Hash(String, Int64)? = nil,
    ) : Nil
      register_fts_match(session, analyzer, "fts_match", match_all: true)
      register_fts_match(session, analyzer, "fts_match_any", match_all: false)
      register_fts_query(session, analyzer)
      register_bm25_score(
        session,
        analyzer,
        k1,
        b,
        corpus_stats: corpus_stats,
        doc_count: doc_count,
        avgdl: avgdl,
        df: df,
      )
    end

    # Reads a nullable UTF-8 string from `arr` at `row`, unwrapping `Arrow::ConstantArray` if needed.
    private def self.read_string(arr : Arrow::ColumnArray, row : Int32) : String?
      if arr.is_a?(Arrow::ConstantArray)
        return read_string(arr.value, 0)
      end
      return nil if arr.null?(row)
      case arr
      when Arrow::Utf8ViewArray
        String.new(arr.raw_bytes(row))
      else
        raise TypeError.new("Expected Utf8ViewArray, got #{arr.data_type}")
      end
    end

    # Registers `fts_match` (all terms) or `fts_match_any` (any term) as a boolean SQL UDF on `session`.
    private def self.register_fts_match(
      session : Session,
      analyzer : Analyzer,
      udf_name : String,
      match_all : Bool,
    ) : Nil
      session.register_udf(udf_name, Arrow::DataType.boolean) do |args, pool|
        unless args.size == 2
          raise ArgumentError.new("#{udf_name} expects 2 arguments (text, query)")
        end

        text_col = args[0]
        query_col = args[1]
        len = text_col.length

        words = Arrow::ValidityBitmap.words_for_bits(len)
        val_buf = Arrow::AlignedBuffer.allocate(words * 8, pool: pool, zero: true)
        val_ptr = val_buf.data_ptr
        vb = Arrow::ValidityBitmapBuilder.new(len, pool: pool)

        const_query = query_col.is_a?(Arrow::ConstantArray)
        const_query_str = const_query ? read_string(query_col, 0) : nil
        const_query_terms = const_query_str ? analyzer.tokenize(const_query_str).uniq : nil

        last_query : String? = nil
        cached_terms : Array(String)? = nil

        begin
          len.times do |i|
            text = read_string(text_col, i)
            if text.nil?
              vb.append(false)
              next
            end

            q_terms = if const_query
                        const_query_terms
                      else
                        q_str = read_string(query_col, i)
                        if q_str.nil?
                          nil
                        elsif q_str == last_query
                          cached_terms
                        else
                          last_query = q_str
                          cached_terms = analyzer.tokenize(q_str).uniq
                        end
                      end

            if q_terms.nil?
              vb.append(false)
              next
            end

            matched = if q_terms.empty?
                        false
                      else
                        doc_terms = analyzer.tokenize(text)
                        if doc_terms.empty?
                          false
                        elsif q_terms.size == 1
                          doc_terms.includes?(q_terms[0])
                        else
                          doc_set = doc_terms.to_set
                          if match_all
                            q_terms.all? { |t| doc_set.includes?(t) }
                          else
                            q_terms.any? { |t| doc_set.includes?(t) }
                          end
                        end
                      end

            if matched
              val_ptr[i >> 3] |= (1_u8 << (i & 7))
            end
            vb.append(true)
          end

          Arrow::BooleanArray.new(Arrow::ValidityBitmap.new(val_buf, 0, len), vb.finish, len)
        rescue ex
          val_buf.release
          vb.release
          raise ex
        end
      end
    end

    # Registers `fts_query(text, lucene_query)` as a boolean SQL UDF supporting Lucene query syntax on `session`.
    private def self.register_fts_query(
      session : Session,
      analyzer : Analyzer,
    ) : Nil
      session.register_udf("fts_query", Arrow::DataType.boolean) do |args, pool|
        unless args.size == 2
          raise ArgumentError.new("fts_query expects 2 arguments (text, lucene_query)")
        end

        text_col = args[0]
        query_col = args[1]
        len = text_col.length

        words = Arrow::ValidityBitmap.words_for_bits(len)
        val_buf = Arrow::AlignedBuffer.allocate(words * 8, pool: pool, zero: true)
        val_ptr = val_buf.data_ptr
        vb = Arrow::ValidityBitmapBuilder.new(len, pool: pool)

        const_query = query_col.is_a?(Arrow::ConstantArray)
        const_query_str = const_query ? read_string(query_col, 0) : nil
        const_parsed : Query? = if const_query_str
          begin
            QueryParser.parse(const_query_str)
          rescue ArgumentError
            nil
          end
        else
          nil
        end

        last_query : String? = nil
        cached_parsed : Query? = nil

        begin
          len.times do |i|
            text = read_string(text_col, i)
            if text.nil?
              vb.append(false)
              next
            end

            parsed = if const_query
                       const_parsed
                     else
                       q_str = read_string(query_col, i)
                       if q_str.nil?
                         nil
                       elsif q_str == last_query
                         cached_parsed
                       else
                         last_query = q_str
                         cached_parsed = begin
                           QueryParser.parse(q_str)
                         rescue ArgumentError
                           nil
                         end
                       end
                     end

            if parsed.nil?
              vb.append(false)
              next
            end

            if parsed.matches_text?(text, analyzer)
              val_ptr[i >> 3] |= (1_u8 << (i & 7))
            end
            vb.append(true)
          end

          Arrow::BooleanArray.new(Arrow::ValidityBitmap.new(val_buf, 0, len), vb.finish, len)
        rescue ex
          val_buf.release
          vb.release
          raise ex
        end
      end
    end

    # Registers `bm25_score(text, query)` as a `Float64` SQL UDF computing Okapi BM25 scores on `session`.
    private def self.register_bm25_score(
      session : Session,
      analyzer : Analyzer,
      k1 : Float64,
      b : Float64,
      corpus_stats : CorpusStats? = nil,
      doc_count : Int64? = nil,
      avgdl : Float64? = nil,
      df : Hash(String, Int64)? = nil,
    ) : Nil
      global_n = doc_count || corpus_stats.try(&.doc_count)
      global_avgdl = avgdl || corpus_stats.try(&.avgdl)
      global_df = df || corpus_stats.try(&.df)

      session.register_udf("bm25_score", Arrow::DataType.float64) do |args, pool|
        unless args.size == 2
          raise ArgumentError.new("bm25_score expects 2 arguments (text, query)")
        end

        text_col = args[0]
        query_col = args[1]
        len = text_col.length

        # Pass 1: Tokenize batch documents to collect per-row TF, doc lengths,
        # and fallback batch-corpus DF statistics when global stats aren't supplied.
        row_tfs = Array(Hash(String, Int32)?).new(len, nil)
        row_lens = Array(Int32).new(len, 0)
        batch_df = {} of String => Int64
        batch_docs = 0_i64
        total_len = 0_i64

        len.times do |i|
          text = read_string(text_col, i)
          next if text.nil?

          tokens = analyzer.tokenize(text)
          tf_map = {} of String => Int32
          tokens.each do |tok|
            tf_map[tok] = (tf_map[tok]? || 0) + 1
          end
          unless global_df
            tf_map.each_key do |tok|
              batch_df[tok] = (batch_df[tok]? || 0_i64) + 1_i64
            end
          end

          row_tfs[i] = tf_map
          row_lens[i] = tokens.size
          batch_docs += 1_i64
          total_len += tokens.size.to_i64
        end

        n_docs = global_n || batch_docs
        eff_avgdl = global_avgdl || (batch_docs > 0 ? total_len.to_f64 / batch_docs.to_f64 : 0.0)
        eff_df = global_df || batch_df

        # Pass 2: Score each row using Okapi BM25.
        const_query = query_col.is_a?(Arrow::ConstantArray)
        const_query_str = const_query ? read_string(query_col, 0) : nil
        const_query_terms = const_query_str ? analyzer.tokenize(const_query_str).uniq : nil

        last_query : String? = nil
        cached_terms : Array(String)? = nil

        builder = Arrow::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
        begin
          len.times do |i|
            tf_map = row_tfs[i]
            if tf_map.nil?
              builder.append_null
              next
            end

            q_terms = if const_query
                        const_query_terms
                      else
                        q_str = read_string(query_col, i)
                        if q_str.nil?
                          nil
                        elsif q_str == last_query
                          cached_terms
                        else
                          last_query = q_str
                          cached_terms = analyzer.tokenize(q_str).uniq
                        end
                      end

            if q_terms.nil?
              builder.append_null
              next
            end

            if q_terms.empty? || n_docs == 0
              builder.append(0.0)
              next
            end

            dl = row_lens[i]
            dl_norm = eff_avgdl > 0.0 ? (1.0 - b + b * (dl.to_f64 / eff_avgdl)) : 1.0
            score = 0.0

            q_terms.each do |term|
              tf = tf_map[term]?
              next unless tf
              doc_freq = eff_df[term]? || 0_i64
              idf = Math.log(1.0 + (n_docs - doc_freq + 0.5) / (doc_freq + 0.5))
              score += idf * (tf.to_f64 * (k1 + 1.0)) / (tf.to_f64 + k1 * dl_norm)
            end

            builder.append(score)
          end

          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end
    end
  end
end
