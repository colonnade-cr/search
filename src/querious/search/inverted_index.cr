require "querious-engine"
require "./analyzer"

module Querious
  module Search
    # Single document entry inside a term's posting list.
    struct Posting
      getter tf : Int32
      getter positions : Array(Int32)

      def initialize(@tf : Int32, @positions : Array(Int32))
      end
    end

    # In-memory positional inverted index with Okapi BM25 ranking, incremental
    # add/update/delete support, exact positional phrase search, prefix search,
    # and optional stored document fields.
    class InvertedIndex
      getter analyzer : Analyzer
      getter k1 : Float64
      getter b : Float64

      @postings : Hash(String, Hash(Int64, Posting))
      @doc_lengths : Hash(Int64, Int32)
      @doc_terms : Hash(Int64, Array(String))
      @stored_fields : Hash(Int64, Hash(String, String))
      @total_doc_length : Int64

      def initialize(
        @analyzer : Analyzer = Analyzer.new,
        @k1 : Float64 = 1.2,
        @b : Float64 = 0.75,
      )
        @postings = {} of String => Hash(Int64, Posting)
        @doc_lengths = {} of Int64 => Int32
        @doc_terms = {} of Int64 => Array(String)
        @stored_fields = {} of Int64 => Hash(String, String)
        @total_doc_length = 0_i64
      end

      # Total number of indexed documents.
      def doc_count : Int64
        @doc_lengths.size.to_i64
      end

      # Average analyzed token length across all indexed documents.
      def avg_doc_length : Float64
        n = @doc_lengths.size
        return 0.0 if n == 0
        @total_doc_length.to_f64 / n.to_f64
      end

      # Number of distinct indexed terms in the dictionary.
      def term_count : Int32
        @postings.size
      end

      # Returns the analyzed token length for `doc_id`, or `nil` if absent.
      def doc_length(doc_id : Int64) : Int32?
        @doc_lengths[doc_id]?
      end

      # Returns `true` if `doc_id` is currently indexed.
      def has_document?(doc_id : Int64) : Bool
        @doc_lengths.has_key?(doc_id)
      end

      # Returns the posting map (`doc_id => Posting`) for an already-analyzed `term`.
      def postings_for(term : String) : Hash(Int64, Posting)?
        @postings[term]?
      end

      # Returns optional stored fields associated with `doc_id`, if any.
      def stored_fields(doc_id : Int64) : Hash(String, String)?
        @stored_fields[doc_id]?
      end

      # Returns a specific stored field value for `doc_id`, or `nil`.
      def stored_field(doc_id : Int64, key : String) : String?
        @stored_fields[doc_id]?.try(&.[key]?)
      end

      # Indexes a document under `doc_id`. If `doc_id` already exists, replaces it.
      def add_document(
        doc_id : Int64,
        text : String,
        fields : Hash(String, String)? = nil,
      ) : Nil
        delete_document(doc_id) if @doc_lengths.has_key?(doc_id)

        tokens = @analyzer.tokenize_with_positions(text)
        doc_len = tokens.size
        @doc_lengths[doc_id] = doc_len
        @total_doc_length += doc_len.to_i64

        term_positions = {} of String => Array(Int32)
        tokens.each do |term, pos|
          list = term_positions[term]?
          if list
            list << pos
          else
            term_positions[term] = [pos]
          end
        end

        unique_terms = Array(String).new(term_positions.size)
        term_positions.each do |term, positions|
          unique_terms << term
          plist = @postings[term]?
          unless plist
            plist = {} of Int64 => Posting
            @postings[term] = plist
          end
          plist[doc_id] = Posting.new(positions.size, positions)
        end

        @doc_terms[doc_id] = unique_terms
        @stored_fields[doc_id] = fields.dup if fields
      end

      # Removes `doc_id` from the index, updating document counts and posting lists.
      # Returns `true` if the document existed and was removed.
      def delete_document(doc_id : Int64) : Bool
        doc_len = @doc_lengths.delete(doc_id)
        return false unless doc_len

        @total_doc_length -= doc_len.to_i64

        if terms = @doc_terms.delete(doc_id)
          terms.each do |term|
            if plist = @postings[term]?
              plist.delete(doc_id)
              @postings.delete(term) if plist.empty?
            end
          end
        end

        @stored_fields.delete(doc_id)
        true
      end

      # Updates an existing (or inserts a new) document with new text and optional fields.
      def update_document(
        doc_id : Int64,
        text : String,
        fields : Hash(String, String)? = nil,
      ) : Nil
        delete_document(doc_id)
        add_document(doc_id, text, fields: fields)
      end

      # Searches the index using Okapi BM25 ranking.
      # When `match_all` is `true`, only documents containing every analyzed query
      # term are returned. Results are ordered by descending BM25 score.
      def search(
        query : String,
        limit : Int32 = 10,
        match_all : Bool = false,
      ) : Array({Int64, Float64})
        return [] of {Int64, Float64} if limit <= 0 || @doc_lengths.empty?

        terms = @analyzer.tokenize(query).uniq
        return [] of {Int64, Float64} if terms.empty?

        if match_all
          search_conjunctive(terms, limit)
        else
          search_disjunctive(terms, limit)
        end
      end

      # Exact consecutive positional phrase search ranked by BM25.
      # Preserves token position gaps across stop words.
      def search_phrase(phrase : String, limit : Int32 = 10) : Array({Int64, Float64})
        return [] of {Int64, Float64} if limit <= 0 || @doc_lengths.empty?

        phrase_tokens = @analyzer.tokenize_with_positions(phrase)
        return [] of {Int64, Float64} if phrase_tokens.empty?

        if phrase_tokens.size == 1
          return search_disjunctive([phrase_tokens[0][0]], limit)
        end

        first_pos = phrase_tokens[0][1]
        posting_lists = Array(Hash(Int64, Posting)).new(phrase_tokens.size)
        rel_offsets = Array(Int32).new(phrase_tokens.size)

        phrase_tokens.each do |term, pos|
          plist = @postings[term]?
          return [] of {Int64, Float64} unless plist
          posting_lists << plist
          rel_offsets << (pos - first_pos)
        end

        # Intersect candidates starting from the smallest posting list.
        smallest = posting_lists.min_by(&.size)
        unique_terms = phrase_tokens.map(&.[0]).uniq
        scored = [] of {Int64, Float64}

        n = doc_count
        avgdl = avg_doc_length

        smallest.each_key do |doc_id|
          next unless posting_lists.all? { |pl| pl.has_key?(doc_id) }

          first_positions = posting_lists[0][doc_id].positions
          matched = first_positions.any? do |start_pos|
            all_aligned = true
            i = 1
            while i < posting_lists.size
              target = start_pos + rel_offsets[i]
              unless has_position?(posting_lists[i][doc_id].positions, target)
                all_aligned = false
                break
              end
              i += 1
            end
            all_aligned
          end

          next unless matched

          score = bm25_doc_score(doc_id, unique_terms, n, avgdl)
          scored << {doc_id, score}
        end

        rank_and_limit(scored, limit)
      end

      # Prefix search matching all indexed terms starting with each normalized
      # prefix token, ranked by BM25.
      def search_prefix(prefix : String, limit : Int32 = 10) : Array({Int64, Float64})
        return [] of {Int64, Float64} if limit <= 0 || @doc_lengths.empty?

        prefixes = @analyzer.normalize_prefixes(prefix).uniq
        return [] of {Int64, Float64} if prefixes.empty?

        matched_terms = [] of String
        @postings.each_key do |term|
          if prefixes.any? { |p| term.starts_with?(p) }
            matched_terms << term
          end
        end

        return [] of {Int64, Float64} if matched_terms.empty?
        search_disjunctive(matched_terms, limit)
      end

      private def search_disjunctive(terms : Array(String), limit : Int32) : Array({Int64, Float64})
        scores = {} of Int64 => Float64
        n = doc_count
        avgdl = avg_doc_length

        terms.each do |term|
          plist = @postings[term]?
          next unless plist
          idf = compute_idf(n, plist.size.to_i64)
          plist.each do |doc_id, posting|
            dl = @doc_lengths[doc_id]
            term_score = idf * compute_tf_component(posting.tf, dl, avgdl)
            scores[doc_id] = (scores[doc_id]? || 0.0) + term_score
          end
        end

        return [] of {Int64, Float64} if scores.empty?
        scored = Array({Int64, Float64}).new(scores.size)
        scores.each { |doc_id, score| scored << {doc_id, score} }
        rank_and_limit(scored, limit)
      end

      private def search_conjunctive(terms : Array(String), limit : Int32) : Array({Int64, Float64})
        lists = Array(Hash(Int64, Posting)).new(terms.size)
        terms.each do |term|
          plist = @postings[term]?
          return [] of {Int64, Float64} unless plist
          lists << plist
        end

        smallest = lists.min_by(&.size)
        n = doc_count
        avgdl = avg_doc_length
        scored = [] of {Int64, Float64}

        smallest.each_key do |doc_id|
          next unless lists.all? { |pl| pl.has_key?(doc_id) }
          scored << {doc_id, bm25_doc_score(doc_id, terms, n, avgdl)}
        end

        rank_and_limit(scored, limit)
      end

      private def bm25_doc_score(
        doc_id : Int64,
        terms : Array(String),
        n : Int64,
        avgdl : Float64,
      ) : Float64
        dl = @doc_lengths[doc_id]
        total = 0.0
        terms.each do |term|
          plist = @postings[term]?
          next unless plist
          posting = plist[doc_id]?
          next unless posting
          idf = compute_idf(n, plist.size.to_i64)
          total += idf * compute_tf_component(posting.tf, dl, avgdl)
        end
        total
      end

      @[AlwaysInline]
      private def compute_idf(n : Int64, df : Int64) : Float64
        Math.log(1.0 + (n - df + 0.5) / (df + 0.5))
      end

      @[AlwaysInline]
      private def compute_tf_component(tf : Int32, doc_len : Int32, avgdl : Float64) : Float64
        dl_norm = avgdl > 0.0 ? (1.0 - @b + @b * (doc_len.to_f64 / avgdl)) : 1.0
        (tf.to_f64 * (@k1 + 1.0)) / (tf.to_f64 + @k1 * dl_norm)
      end

      @[AlwaysInline]
      private def has_position?(sorted_positions : Array(Int32), target : Int32) : Bool
        idx = sorted_positions.bsearch_index { |p| p >= target }
        !idx.nil? && sorted_positions[idx] == target
      end

      private def rank_and_limit(scored : Array({Int64, Float64}), limit : Int32) : Array({Int64, Float64})
        scored.sort! do |a, b|
          cmp = b[1] <=> a[1]
          cmp != 0 ? cmp : (a[0] <=> b[0])
        end
        scored.size > limit ? scored[0, limit] : scored
      end
    end

    # Query mode executed by `FullTextSearchTable`.
    enum QueryMode : UInt8
      Standard
      MatchAll
      Phrase
      Prefix
    end

    # `TableProvider` exposing an `InvertedIndex` search result (`doc_id : Int64`,
    # `score : Float64`) directly as a SQL table so FTS rankings can be joined
    # with analytical tables.
    class FullTextSearchTable
      include TableProvider

      SCHEMA = Columnar::Schema.new([
        Columnar::Field.new("doc_id", Columnar::DataType.int64, nullable: false),
        Columnar::Field.new("score", Columnar::DataType.float64, nullable: false),
      ])

      getter index : InvertedIndex
      getter query : String
      getter limit : Int32
      getter mode : QueryMode

      def initialize(
        @index : InvertedIndex,
        @query : String,
        @limit : Int32 = 100,
        match_all : Bool = false,
        mode : QueryMode = QueryMode::Standard,
      )
        @mode = (match_all && mode.standard?) ? QueryMode::MatchAll : mode
      end

      def schema : Columnar::Schema
        SCHEMA
      end

      def boundedness : Boundedness
        Boundedness::Bounded
      end

      def scan(
        projection : Array(Int32)?,
        filters : Array(LogicalExpr),
        fetch : Int64?,
      ) : ExecutionPlan
        FullTextSearchExec.new(@index, @query, @limit, @mode, SCHEMA, projection, fetch)
      end
    end

    # Physical `ExecutionPlan` materializing `InvertedIndex` search hits into
    # off-GC columnar `RecordBatch`es with projection and fetch limit pushdown.
    class FullTextSearchExec < ExecutionPlan
      getter index : InvertedIndex
      getter query : String
      getter limit : Int32
      getter mode : QueryMode
      getter full_schema : Columnar::Schema
      getter schema : Columnar::Schema
      getter projection : Array(Int32)?
      getter fetch : Int64?

      def initialize(
        @index : InvertedIndex,
        @query : String,
        @limit : Int32,
        @mode : QueryMode,
        @full_schema : Columnar::Schema,
        @projection : Array(Int32)? = nil,
        @fetch : Int64? = nil,
      )
        @schema = if proj = @projection
                    @full_schema.project(proj)
                  else
                    @full_schema
                  end
      end

      def boundedness : Boundedness
        Boundedness::Bounded
      end

      def children : Array(ExecutionPlan)
        [] of ExecutionPlan
      end

      def execute(partition : Int32, context : TaskContext) : RecordBatchStream
        if partition != 0
          raise ArgumentError.new("FullTextSearchExec partition #{partition} out of range 0...1")
        end
        FullTextSearchStream.new(
          @index,
          @query,
          @limit,
          @mode,
          @schema,
          @projection,
          @fetch,
          context.memory_pool,
          context.cancellation
        )
      end

      def describe(io : IO, indent : Int32 = 0) : Nil
        parts = ["FullTextSearchExec: query=#{@query.inspect} mode=#{@mode} limit=#{@limit}"]
        if proj = @projection
          parts << "projection=[#{proj.map { |i| @full_schema[i].name }.join(", ")}]"
        end
        if f = @fetch
          parts << "fetch=#{f}"
        end
        write_line(io, indent, parts.join(' '))
      end

      private class FullTextSearchStream < RecordBatchStream
        getter schema : Columnar::Schema

        @index : InvertedIndex
        @query : String
        @limit : Int32
        @mode : QueryMode
        @projection : Array(Int32)?
        @fetch : Int64?
        @pool : Columnar::MemoryPool
        @cancellation : CancellationToken
        @state : Int32 = 0 # 0 = emit batch, 1 = emit watermark, 2 = done

        def initialize(
          @index,
          @query,
          @limit,
          @mode,
          @schema,
          @projection,
          @fetch,
          @pool,
          @cancellation,
        )
        end

        def next_message : StreamMessage
          return EndOfStream.new if @state >= 2 || @cancellation.cancelled?

          if @state == 0
            @state = 1
            effective_limit = @limit
            if f = @fetch
              capped = f > Int32::MAX ? Int32::MAX : f.to_i32
              effective_limit = Math.min(effective_limit, capped)
            end

            hits = run_query(effective_limit)
            unless hits.empty?
              return build_batch(hits)
            end
          end

          if @state == 1
            @state = 2
            return Watermark::MAX
          end

          EndOfStream.new
        end

        def close : Nil
          @state = 2
        end

        private def run_query(effective_limit : Int32) : Array({Int64, Float64})
          return [] of {Int64, Float64} if effective_limit <= 0
          case @mode
          when .standard?
            @index.search(@query, limit: effective_limit, match_all: false)
          when .match_all?
            @index.search(@query, limit: effective_limit, match_all: true)
          when .phrase?
            @index.search_phrase(@query, limit: effective_limit)
          when .prefix?
            @index.search_prefix(@query, limit: effective_limit)
          else
            [] of {Int64, Float64}
          end
        end

        private def build_batch(hits : Array({Int64, Float64})) : Columnar::RecordBatch
          indices = @projection || [0, 1]
          cols = Array(Columnar::ColumnArray).new(indices.size)
          begin
            indices.each do |col_idx|
              case col_idx
              when 0
                builder = Columnar::PrimitiveArrayBuilder(Int64).new(hits.size, pool: @pool)
                begin
                  hits.each { |doc_id, _| builder.append(doc_id) }
                  cols << builder.finish
                rescue ex
                  builder.release
                  raise ex
                end
              when 1
                builder = Columnar::PrimitiveArrayBuilder(Float64).new(hits.size, pool: @pool)
                begin
                  hits.each { |_, score| builder.append(score) }
                  cols << builder.finish
                rescue ex
                  builder.release
                  raise ex
                end
              else
                raise IndexError.new("Invalid projection index #{col_idx} for FullTextSearchTable")
              end
            end
            Columnar::RecordBatch.new(@schema, cols, physical_row_count: hits.size)
          rescue ex
            cols.each(&.release)
            raise ex
          end
        end
      end
    end
  end
end
