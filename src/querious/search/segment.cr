require "digest/crc32"
require "./analyzer"

module Querious
  module Search
    # Global corpus-wide BM25 statistics used to compute consistent BM25 scores
    # across multiple batches, partitions, or cold storage segments.
    struct CorpusStats
      getter doc_count : Int64
      getter avgdl : Float64
      getter df : Hash(String, Int64)

      def initialize(
        @doc_count : Int64,
        @avgdl : Float64,
        @df : Hash(String, Int64) = {} of String => Int64,
      )
      end

      def self.merge(segments : Array(CorpusStats)) : CorpusStats
        total_docs = 0_i64
        total_len = 0.0
        merged_df = {} of String => Int64

        segments.each do |cs|
          total_docs += cs.doc_count
          total_len += cs.avgdl * cs.doc_count.to_f64
          cs.df.each do |term, freq|
            merged_df[term] = (merged_df[term]? || 0_i64) + freq
          end
        end

        avg = total_docs > 0 ? total_len / total_docs.to_f64 : 0.0
        new(total_docs, avg, merged_df)
      end
    end

    # Compact sorted posting entry stored inside an immutable `InvertedIndexSegment`.
    struct SegmentPosting
      getter doc_id : Int64
      getter tf : Int32
      getter positions : Array(Int32)

      def initialize(@doc_id : Int64, @tf : Int32, @positions : Array(Int32) = [] of Int32)
      end
    end

    # Immutable, deterministic, binary-serializable inverted index segment for
    # persisted cold-storage full-text search (`.fts` sidecars).
    #
    # Stores a lexicographically sorted term dictionary with delta-varint
    # compressed sorted `doc_id` posting lists (plus optional delta-varint
    # token positions) and an IEEE CRC32 integrity checksum.
    class InvertedIndexSegment
      MAGIC            = Bytes[81, 70, 84, 83] # "QFTS"
      VERSION          = 1_u16
      FLAG_POSITIONS   = 0x0001_u16
      ANALYZER_STOP    = 0x01_u8
      ANALYZER_STEM    = 0x02_u8

      getter analyzer : Analyzer
      getter k1 : Float64
      getter b : Float64
      getter doc_count : Int64
      getter total_doc_length : Int64
      getter? has_positions : Bool
      getter terms : Array(String)

      @postings : Array(Array(SegmentPosting))
      @doc_ids : Array(Int64)
      @doc_lengths : Array(Int32)

      def initialize(
        @terms : Array(String),
        @postings : Array(Array(SegmentPosting)),
        @doc_ids : Array(Int64),
        @doc_lengths : Array(Int32),
        @total_doc_length : Int64,
        @analyzer : Analyzer = Analyzer.new,
        @k1 : Float64 = 1.2,
        @b : Float64 = 0.75,
        @has_positions : Bool = true,
      )
        @doc_count = @doc_ids.size.to_i64
      end

      # Builds an immutable `InvertedIndexSegment` from an enumerable of `{doc_id, text}` pairs.
      def self.build(
        docs : Enumerable({Int64, String}),
        analyzer : Analyzer = Analyzer.new,
        k1 : Float64 = 1.2,
        b : Float64 = 0.75,
        include_positions : Bool = true,
        max_terms : Int64? = nil,
      ) : InvertedIndexSegment
        doc_len_map = {} of Int64 => Int32
        term_map = {} of String => Hash(Int64, SegmentPosting)
        total_len = 0_i64

        docs.each do |doc_id, text|
          if prev_len = doc_len_map[doc_id]?
            total_len -= prev_len.to_i64
          end

          if include_positions
            tokens = analyzer.tokenize_with_positions(text)
            doc_len = tokens.size
            doc_len_map[doc_id] = doc_len
            total_len += doc_len.to_i64

            tpos = {} of String => Array(Int32)
            tokens.each do |term, pos|
              list = tpos[term]?
              if list
                list << pos
              else
                tpos[term] = [pos]
              end
            end

            tpos.each do |term, positions|
              plist = term_map[term]?
              unless plist
                next if max_terms && term_map.size.to_i64 >= max_terms
                plist = {} of Int64 => SegmentPosting
                term_map[term] = plist
              end
              plist[doc_id] = SegmentPosting.new(doc_id, positions.size, positions)
            end
          else
            tokens = analyzer.tokenize(text)
            doc_len = tokens.size
            doc_len_map[doc_id] = doc_len
            total_len += doc_len.to_i64

            tfs = {} of String => Int32
            tokens.each { |term| tfs[term] = (tfs[term]? || 0) + 1 }

            tfs.each do |term, tf|
              plist = term_map[term]?
              unless plist
                next if max_terms && term_map.size.to_i64 >= max_terms
                plist = {} of Int64 => SegmentPosting
                term_map[term] = plist
              end
              plist[doc_id] = SegmentPosting.new(doc_id, tf)
            end
          end
        end

        sorted_docs = doc_len_map.keys.sort!
        sorted_doc_lens = Array(Int32).new(sorted_docs.size) { |i| doc_len_map[sorted_docs[i]] }

        sorted_terms = term_map.keys.sort!
        sorted_postings = Array(Array(SegmentPosting)).new(sorted_terms.size) do |i|
          plist = term_map[sorted_terms[i]]
          arr = plist.values
          arr.sort_by!(&.doc_id)
          arr
        end

        new(
          sorted_terms,
          sorted_postings,
          sorted_docs,
          sorted_doc_lens,
          total_len,
          analyzer: analyzer,
          k1: k1,
          b: b,
          has_positions: include_positions,
        )
      end

      def term_count : Int32
        @terms.size
      end

      def avg_doc_length : Float64
        return 0.0 if @doc_count == 0
        @total_doc_length.to_f64 / @doc_count.to_f64
      end

      def doc_length(doc_id : Int64) : Int32?
        idx = @doc_ids.bsearch_index { |d| d >= doc_id }
        return nil unless idx && @doc_ids[idx] == doc_id
        @doc_lengths[idx]
      end

      # Binary-searches the sorted term dictionary for an already-analyzed `term`.
      def lookup_term(term : String) : Array(SegmentPosting)?
        idx = @terms.bsearch_index { |t| t >= term }
        return nil unless idx && @terms[idx] == term
        @postings[idx]
      end

      def contains_term?(term : String) : Bool
        !lookup_term(term).nil?
      end

      # Returns the sorted list of matching `doc_id`s for an already-analyzed `term`.
      def doc_ids_for(term : String) : Array(Int64)
        plist = lookup_term(term)
        return [] of Int64 unless plist
        plist.map(&.doc_id)
      end

      # Fast file/segment skip check for query predicates (`fts_match` / `fts_match_any`).
      def might_match_query?(query : String, match_all : Bool = true) : Bool
        q_terms = @analyzer.tokenize(query).uniq
        return true if q_terms.empty?
        if match_all
          !match_doc_ids(query, match_all: true).empty?
        else
          q_terms.any? { |t| contains_term?(t) }
        end
      end

      # Returns sorted matching `doc_id`s using linear merge intersection (when `match_all`)
      # or k-way union (when `!match_all`).
      def match_doc_ids(query : String, match_all : Bool = true) : Array(Int64)
        q_terms = @analyzer.tokenize(query).uniq
        return [] of Int64 if q_terms.empty? || @doc_count == 0

        if match_all
          lists = Array(Array(SegmentPosting)).new(q_terms.size)
          q_terms.each do |t|
            plist = lookup_term(t)
            return [] of Int64 unless plist
            lists << plist
          end
          intersect_sorted_postings(lists)
        else
          seen = Set(Int64).new
          q_terms.each do |t|
            if plist = lookup_term(t)
              plist.each { |p| seen << p.doc_id }
            end
          end
          seen.to_a.sort!
        end
      end

      # BM25-ranked search over this persisted segment, optionally using global `corpus_stats`.
      def search(
        query : String,
        limit : Int32 = 10,
        match_all : Bool = false,
        corpus_stats : CorpusStats? = nil,
      ) : Array({Int64, Float64})
        return [] of {Int64, Float64} if limit <= 0 || @doc_count == 0
        q_terms = @analyzer.tokenize(query).uniq
        return [] of {Int64, Float64} if q_terms.empty?

        if match_all
          search_conjunctive(q_terms, limit, corpus_stats)
        else
          search_disjunctive(q_terms, limit, corpus_stats)
        end
      end

      # Exact consecutive positional phrase search over this persisted segment.
      def search_phrase(
        phrase : String,
        limit : Int32 = 10,
        corpus_stats : CorpusStats? = nil,
      ) : Array({Int64, Float64})
        return [] of {Int64, Float64} if limit <= 0 || @doc_count == 0 || !@has_positions

        phrase_tokens = @analyzer.tokenize_with_positions(phrase)
        return [] of {Int64, Float64} if phrase_tokens.empty?

        if phrase_tokens.size == 1
          return search_disjunctive([phrase_tokens[0][0]], limit, corpus_stats)
        end

        first_pos = phrase_tokens[0][1]
        lists = Array(Array(SegmentPosting)).new(phrase_tokens.size)
        rel_offsets = Array(Int32).new(phrase_tokens.size)

        phrase_tokens.each do |term, pos|
          plist = lookup_term(term)
          return [] of {Int64, Float64} unless plist
          lists << plist
          rel_offsets << (pos - first_pos)
        end

        cand_ids = intersect_sorted_postings(lists)
        return [] of {Int64, Float64} if cand_ids.empty?

        unique_terms = phrase_tokens.map(&.[0]).uniq
        n = corpus_stats ? corpus_stats.doc_count : @doc_count
        avgdl = corpus_stats ? corpus_stats.avgdl : avg_doc_length
        scored = [] of {Int64, Float64}

        cand_ids.each do |doc_id|
          p0 = find_posting(lists[0], doc_id)
          next unless p0
          matched = p0.positions.any? do |start_pos|
            ok = true
            i = 1
            while i < lists.size
              pi = find_posting(lists[i], doc_id)
              unless pi && has_position?(pi.positions, start_pos + rel_offsets[i])
                ok = false
                break
              end
              i += 1
            end
            ok
          end
          next unless matched
          scored << {doc_id, bm25_doc_score(doc_id, unique_terms, n, avgdl, corpus_stats)}
        end

        rank_and_limit(scored, limit)
      end

      # Prefix search using binary search range scan on the sorted term dictionary.
      def search_prefix(
        prefix : String,
        limit : Int32 = 10,
        corpus_stats : CorpusStats? = nil,
      ) : Array({Int64, Float64})
        return [] of {Int64, Float64} if limit <= 0 || @doc_count == 0
        prefixes = @analyzer.normalize_prefixes(prefix).uniq
        return [] of {Int64, Float64} if prefixes.empty?

        matched_terms = [] of String
        prefixes.each do |pref|
          start_idx = @terms.bsearch_index { |t| t >= pref }
          next unless start_idx
          i = start_idx
          while i < @terms.size && @terms[i].starts_with?(pref)
            matched_terms << @terms[i]
            i += 1
          end
        end

        matched_terms.uniq!
        return [] of {Int64, Float64} if matched_terms.empty?
        search_disjunctive(matched_terms, limit, corpus_stats)
      end

      # Extracts corpus-level BM25 statistics (`doc_count`, `avgdl`, `df`) for
      # cross-segment score normalization.
      def corpus_stats : CorpusStats
        df_map = Hash(String, Int64).new(initial_capacity: @terms.size)
        @terms.each_with_index do |t, i|
          df_map[t] = @postings[i].size.to_i64
        end
        CorpusStats.new(@doc_count, avg_doc_length, df_map)
      end

      # Deterministic binary serialization with trailing IEEE CRC32 checksum.
      def write_to(io : IO) : Nil
        buf = IO::Memory.new
        buf.write(MAGIC)
        buf.write_bytes(VERSION, IO::ByteFormat::LittleEndian)
        flags = @has_positions ? FLAG_POSITIONS : 0_u16
        buf.write_bytes(flags, IO::ByteFormat::LittleEndian)

        buf.write_bytes(@doc_count, IO::ByteFormat::LittleEndian)
        buf.write_bytes(@total_doc_length, IO::ByteFormat::LittleEndian)
        buf.write_bytes(@k1, IO::ByteFormat::LittleEndian)
        buf.write_bytes(@b, IO::ByteFormat::LittleEndian)

        aflags = 0_u8
        aflags |= ANALYZER_STOP if @analyzer.remove_stopwords?
        aflags |= ANALYZER_STEM if @analyzer.stem?
        buf.write_byte(aflags)
        buf.write_byte(@analyzer.min_token_length.clamp(0, 255).to_u8)

        # Document table: sorted doc_ids (first absolute Int64, then delta uvarint) + doc_len uvarint
        buf.write_bytes(@doc_ids.size.to_u32, IO::ByteFormat::LittleEndian)
        if !@doc_ids.empty?
          buf.write_bytes(@doc_ids[0], IO::ByteFormat::LittleEndian)
          write_uvarint(buf, @doc_lengths[0].to_u64)
          prev_id = @doc_ids[0]
          (1...@doc_ids.size).each do |i|
            did = @doc_ids[i]
            delta = (did - prev_id).to_u64
            write_uvarint(buf, delta)
            write_uvarint(buf, @doc_lengths[i].to_u64)
            prev_id = did
          end
        end

        # Sorted term dictionary + delta-compressed posting lists
        buf.write_bytes(@terms.size.to_u32, IO::ByteFormat::LittleEndian)
        @terms.each_with_index do |term, ti|
          tbytes = term.to_slice
          write_uvarint(buf, tbytes.size.to_u64)
          buf.write(tbytes) unless tbytes.empty?

          plist = @postings[ti]
          write_uvarint(buf, plist.size.to_u64)
          unless plist.empty?
            first = plist[0]
            buf.write_bytes(first.doc_id, IO::ByteFormat::LittleEndian)
            write_uvarint(buf, first.tf.to_u64)
            write_positions(buf, first.positions) if @has_positions
            prev_did = first.doc_id

            (1...plist.size).each do |pi|
              p = plist[pi]
              write_uvarint(buf, (p.doc_id - prev_did).to_u64)
              write_uvarint(buf, p.tf.to_u64)
              write_positions(buf, p.positions) if @has_positions
              prev_did = p.doc_id
            end
          end
        end

        body = buf.to_slice
        crc = Digest::CRC32.checksum(body)
        io.write(body)
        io.write_bytes(crc, IO::ByteFormat::LittleEndian)
      end

      def to_bytes : Bytes
        io = IO::Memory.new
        write_to(io)
        io.to_slice
      end

      def self.from_bytes(bytes : Bytes) : InvertedIndexSegment
        raise Error.new("InvertedIndexSegment data too short (#{bytes.size} bytes)") if bytes.size < 8
        body = bytes[0, bytes.size - 4]
        stored_crc = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[bytes.size - 4, 4])
        actual_crc = Digest::CRC32.checksum(body)
        raise Error.new("InvertedIndexSegment CRC32 mismatch") unless stored_crc == actual_crc
        read_body(IO::Memory.new(body, writable: false))
      end

      def self.read_from(io : IO) : InvertedIndexSegment
        raw = io.getb_to_end
        from_bytes(raw)
      end

      private def self.read_body(io : IO) : InvertedIndexSegment
        magic = Bytes.new(4)
        io.read_fully(magic)
        raise Error.new("Invalid InvertedIndexSegment magic header") unless magic == MAGIC

        version = io.read_bytes(UInt16, IO::ByteFormat::LittleEndian)
        raise Error.new("Unsupported InvertedIndexSegment version #{version}") unless version == VERSION

        flags = io.read_bytes(UInt16, IO::ByteFormat::LittleEndian)
        has_positions = (flags & FLAG_POSITIONS) != 0_u16

        _doc_count = io.read_bytes(Int64, IO::ByteFormat::LittleEndian)
        total_doc_length = io.read_bytes(Int64, IO::ByteFormat::LittleEndian)
        k1 = io.read_bytes(Float64, IO::ByteFormat::LittleEndian)
        b = io.read_bytes(Float64, IO::ByteFormat::LittleEndian)

        aflags = io.read_byte || raise Error.new("Unexpected EOF reading analyzer flags")
        min_tok = (io.read_byte || 1_u8).to_i32
        analyzer = Analyzer.new(
          remove_stopwords: (aflags & ANALYZER_STOP) != 0_u8,
          stem: (aflags & ANALYZER_STEM) != 0_u8,
          min_token_length: min_tok,
        )

        doc_table_count = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian).to_i32
        doc_ids = Array(Int64).new(doc_table_count)
        doc_lengths = Array(Int32).new(doc_table_count)
        if doc_table_count > 0
          first_id = io.read_bytes(Int64, IO::ByteFormat::LittleEndian)
          first_len = read_uvarint(io).to_i32
          doc_ids << first_id
          doc_lengths << first_len
          prev_id = first_id
          (1...doc_table_count).each do
            did = prev_id + read_uvarint(io).to_i64
            dlen = read_uvarint(io).to_i32
            doc_ids << did
            doc_lengths << dlen
            prev_id = did
          end
        end

        term_count = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian).to_i32
        terms = Array(String).new(term_count)
        postings = Array(Array(SegmentPosting)).new(term_count)

        term_count.times do
          tlen = read_uvarint(io).to_i32
          tbuf = Bytes.new(tlen)
          io.read_fully(tbuf) if tlen > 0
          terms << String.new(tbuf)

          pcount = read_uvarint(io).to_i32
          plist = Array(SegmentPosting).new(pcount)
          if pcount > 0
            did = io.read_bytes(Int64, IO::ByteFormat::LittleEndian)
            tf = read_uvarint(io).to_i32
            pos_arr = has_positions ? read_positions(io) : [] of Int32
            plist << SegmentPosting.new(did, tf, pos_arr)
            prev_did = did
            (1...pcount).each do
              did = prev_did + read_uvarint(io).to_i64
              tf = read_uvarint(io).to_i32
              pos_arr = has_positions ? read_positions(io) : [] of Int32
              plist << SegmentPosting.new(did, tf, pos_arr)
              prev_did = did
            end
          end
          postings << plist
        end

        new(
          terms,
          postings,
          doc_ids,
          doc_lengths,
          total_doc_length,
          analyzer: analyzer,
          k1: k1,
          b: b,
          has_positions: has_positions,
        )
      end

      private def intersect_sorted_postings(lists : Array(Array(SegmentPosting))) : Array(Int64)
        return [] of Int64 if lists.empty?
        sorted_lists = lists.sort_by(&.size)
        acc = sorted_lists[0].map(&.doc_id)
        (1...sorted_lists.size).each do |li|
          break if acc.empty?
          other = sorted_lists[li]
          next_acc = [] of Int64
          i = 0
          j = 0
          while i < acc.size && j < other.size
            a = acc[i]
            b = other[j].doc_id
            if a == b
              next_acc << a
              i += 1
              j += 1
            elsif a < b
              i += 1
            else
              j += 1
            end
          end
          acc = next_acc
        end
        acc
      end

      private def find_posting(sorted_list : Array(SegmentPosting), doc_id : Int64) : SegmentPosting?
        idx = sorted_list.bsearch_index { |p| p.doc_id >= doc_id }
        return nil unless idx && sorted_list[idx].doc_id == doc_id
        sorted_list[idx]
      end

      private def search_disjunctive(
        terms : Array(String),
        limit : Int32,
        corpus_stats : CorpusStats?,
      ) : Array({Int64, Float64})
        scores = {} of Int64 => Float64
        n = corpus_stats ? corpus_stats.doc_count : @doc_count
        avgdl = corpus_stats ? corpus_stats.avgdl : avg_doc_length

        terms.each do |term|
          plist = lookup_term(term)
          next unless plist
          df = corpus_stats ? (corpus_stats.df[term]? || plist.size.to_i64) : plist.size.to_i64
          idf = compute_idf(n, df)
          plist.each do |p|
            dl = doc_length(p.doc_id) || 0
            term_score = idf * compute_tf_component(p.tf, dl, avgdl)
            scores[p.doc_id] = (scores[p.doc_id]? || 0.0) + term_score
          end
        end

        return [] of {Int64, Float64} if scores.empty?
        scored = Array({Int64, Float64}).new(scores.size)
        scores.each { |did, sc| scored << {did, sc} }
        rank_and_limit(scored, limit)
      end

      private def search_conjunctive(
        terms : Array(String),
        limit : Int32,
        corpus_stats : CorpusStats?,
      ) : Array({Int64, Float64})
        lists = Array(Array(SegmentPosting)).new(terms.size)
        terms.each do |t|
          plist = lookup_term(t)
          return [] of {Int64, Float64} unless plist
          lists << plist
        end

        cand_ids = intersect_sorted_postings(lists)
        return [] of {Int64, Float64} if cand_ids.empty?

        n = corpus_stats ? corpus_stats.doc_count : @doc_count
        avgdl = corpus_stats ? corpus_stats.avgdl : avg_doc_length
        scored = Array({Int64, Float64}).new(cand_ids.size)
        cand_ids.each do |did|
          scored << {did, bm25_doc_score(did, terms, n, avgdl, corpus_stats)}
        end
        rank_and_limit(scored, limit)
      end

      private def bm25_doc_score(
        doc_id : Int64,
        terms : Array(String),
        n : Int64,
        avgdl : Float64,
        corpus_stats : CorpusStats?,
      ) : Float64
        dl = doc_length(doc_id) || 0
        total = 0.0
        terms.each do |term|
          plist = lookup_term(term)
          next unless plist
          posting = find_posting(plist, doc_id)
          next unless posting
          df = corpus_stats ? (corpus_stats.df[term]? || plist.size.to_i64) : plist.size.to_i64
          total += compute_idf(n, df) * compute_tf_component(posting.tf, dl, avgdl)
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

      private def write_positions(io : IO, positions : Array(Int32)) : Nil
        write_uvarint(io, positions.size.to_u64)
        prev = 0
        positions.each do |pos|
          write_uvarint(io, (pos - prev).to_u64)
          prev = pos
        end
      end

      private def self.read_positions(io : IO) : Array(Int32)
        count = read_uvarint(io).to_i32
        out = Array(Int32).new(count)
        prev = 0
        count.times do
          pos = prev + read_uvarint(io).to_i32
          out << pos
          prev = pos
        end
        out
      end

      private def write_uvarint(io : IO, v : UInt64) : Nil
        n = v
        loop do
          b = (n & 0x7F_u64).to_u8
          n >>= 7
          if n != 0_u64
            io.write_byte(b | 0x80_u8)
          else
            io.write_byte(b)
            break
          end
        end
      end

      private def self.read_uvarint(io : IO) : UInt64
        res = 0_u64
        shift = 0
        loop do
          b = io.read_byte || raise Error.new("Unexpected EOF in segment varint")
          res |= ((b & 0x7F_u8).to_u64 << shift)
          break if (b & 0x80_u8) == 0_u8
          shift += 7
          raise Error.new("Segment varint overflow") if shift >= 64
        end
        res
      end
    end
  end
end
