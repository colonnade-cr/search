require "querious-engine"
require "./analyzer"
require "./segment"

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
      # Compact cache-contiguous posting list for a single term.
      # `idocs` is strictly ascending because internal doc IDs increase monotonically.
      # When `tf == 1` (the common case), `pos_or_off` stores the single position
      # directly without touching `extra_positions`.
      private class TermPostingList
        getter idocs : Array(Int32)
        getter tfs : Array(Int32)
        getter pos_or_off : Array(Int32)
        getter extra_positions : Array(Int32)
        property live_count : Int32 = 0
        getter total_positions : Int32 = 0

        def initialize
          @idocs = Array(Int32).new(4)
          @tfs = Array(Int32).new(4)
          @pos_or_off = Array(Int32).new(4)
          @extra_positions = [] of Int32
        end

        @[AlwaysInline]
        def append_one(idoc : Int32, pos : Int32) : Nil
          @idocs << idoc
          @tfs << 1
          @pos_or_off << pos
          @live_count += 1
          @total_positions += 1
        end

        @[AlwaysInline]
        def begin_multi(idoc : Int32, tf : Int32) : Nil
          @idocs << idoc
          @tfs << tf
          @pos_or_off << @extra_positions.size
          @live_count += 1
          @total_positions += tf
        end

        @[AlwaysInline]
        def push_pos(pos : Int32) : Nil
          @extra_positions << pos
        end

        @[AlwaysInline]
        def find_idoc_index(idoc : Int32) : Int32
          ptr = @idocs.to_unsafe
          lo = 0
          hi = @idocs.size - 1
          while lo <= hi
            mid = lo + ((hi - lo) >> 1)
            v = ptr[mid]
            if v == idoc
              return mid
            elsif v < idoc
              lo = mid + 1
            else
              hi = mid - 1
            end
          end
          -1
        end

        @[AlwaysInline]
        def has_position_at?(posting_idx : Int32, target : Int32) : Bool
          tf = @tfs.to_unsafe[posting_idx]
          if tf == 1
            return @pos_or_off.to_unsafe[posting_idx] == target
          end
          ps = @pos_or_off.to_unsafe[posting_idx]
          pptr = @extra_positions.to_unsafe
          lo = ps
          hi = ps + tf - 1
          while lo <= hi
            mid = lo + ((hi - lo) >> 1)
            v = pptr[mid]
            if v == target
              return true
            elsif v < target
              lo = mid + 1
            else
              hi = mid - 1
            end
          end
          false
        end
      end

      # Fast Fibonacci-hashed open-addressing Int64 -> Int32 map (avoids SipHash).
      private class DocIdMap
        EMPTY_VAL = -1
        TOMB_VAL  = -2

        @keys : Array(Int64)
        @vals : Array(Int32)
        @mask : Int32
        @size : Int32 = 0
        @used : Int32 = 0

        def initialize(initial_cap : Int32 = 512)
          cap = 16
          while cap < initial_cap
            cap <<= 1
          end
          @keys = Array(Int64).new(cap, 0_i64)
          @vals = Array(Int32).new(cap, EMPTY_VAL)
          @mask = cap - 1
        end

        @[AlwaysInline]
        def []?(key : Int64) : Int32?
          kptr = @keys.to_unsafe
          vptr = @vals.to_unsafe
          mask = @mask
          slot = hash_i64(key, mask)
          loop do
            v = vptr[slot]
            return nil if v == EMPTY_VAL
            return v if v >= 0 && kptr[slot] == key
            slot = (slot + 1) & mask
          end
        end

        @[AlwaysInline]
        def has_key?(key : Int64) : Bool
          !self[key]?.nil?
        end

        @[AlwaysInline]
        def []=(key : Int64, val : Int32) : Nil
          rehash(@vals.size << 1) if (@used + 1) * 10 >= @vals.size * 6
          kptr = @keys.to_unsafe
          vptr = @vals.to_unsafe
          mask = @mask
          slot = hash_i64(key, mask)
          first_tomb = -1
          loop do
            v = vptr[slot]
            if v == EMPTY_VAL
              dst = first_tomb >= 0 ? first_tomb : slot
              kptr[dst] = key
              vptr[dst] = val
              @size += 1
              @used += 1 if first_tomb < 0
              return
            elsif v == TOMB_VAL
              first_tomb = slot if first_tomb < 0
            elsif kptr[slot] == key
              vptr[slot] = val
              return
            end
            slot = (slot + 1) & mask
          end
        end

        def delete(key : Int64) : Int32?
          kptr = @keys.to_unsafe
          vptr = @vals.to_unsafe
          mask = @mask
          slot = hash_i64(key, mask)
          loop do
            v = vptr[slot]
            return nil if v == EMPTY_VAL
            if v >= 0 && kptr[slot] == key
              vptr[slot] = TOMB_VAL
              @size -= 1
              return v
            end
            slot = (slot + 1) & mask
          end
        end

        @[AlwaysInline]
        private def hash_i64(key : Int64, mask : Int32) : Int32
          h = key.unsafe_as(UInt64) &* 0x9e3779b97f4a7c15_u64
          ((h ^ (h >> 32)) & mask.to_u64).to_i32
        end

        private def rehash(new_cap : Int32) : Nil
          old_k = @keys
          old_v = @vals
          @keys = Array(Int64).new(new_cap, 0_i64)
          @vals = Array(Int32).new(new_cap, EMPTY_VAL)
          @mask = new_cap - 1
          @used = 0
          kptr = @keys.to_unsafe
          vptr = @vals.to_unsafe
          mask = @mask
          n = old_v.size
          i = 0
          while i < n
            v = old_v.to_unsafe[i]
            if v >= 0
              k = old_k.to_unsafe[i]
              slot = hash_i64(k, mask)
              while vptr[slot] != EMPTY_VAL
                slot = (slot + 1) & mask
              end
              kptr[slot] = k
              vptr[slot] = v
              @used += 1
            end
            i += 1
          end
        end
      end

      RAW_CACHE_MAX_ENTRIES = 8192

      getter analyzer : Analyzer
      getter k1 : Float64
      getter b : Float64
      getter max_terms : Int64?
      getter max_docs : Int64?

      @mutex = Mutex.new(:reentrant)

      # Zero-allocation Bytes -> term_id open-addressing dictionary
      @terms : Array(String)
      @term_lists : Array(TermPostingList)
      @term_active : Array(Bool)
      @term_hashes : Array(UInt64)
      @term_buckets : Array(Int32)
      @term_mask : Int32
      @active_term_count : Int32 = 0

      # Bounded raw-lowercase-token -> (term_id | -2 stopword) cache to skip
      # repeated stop-word filtering & stemming on recurring vocabulary.
      @raw_cache_keys : Array(Bytes)
      @raw_cache_tids : Array(Int32)
      @raw_cache_hashes : Array(UInt64)
      @raw_cache_buckets : Array(Int32)
      @raw_cache_mask : Int32

      # Dense internal doc storage (idoc = 0, 1, 2, ...)
      @doc_id_to_idoc : DocIdMap
      @idoc_to_doc_id : Array(Int64)
      @idoc_lengths : Array(Int32)
      @idoc_deleted : Array(Bool)
      @idoc_term_starts : Array(Int32)
      @idoc_term_counts : Array(Int32)
      @doc_term_pool : Array(Int32)
      @live_doc_count : Int32 = 0
      @has_deletions : Bool = false
      @docs_sorted : Bool = true
      @last_doc_id : Int64 = Int64::MIN
      @max_doc_id : Int64 = Int64::MIN

      @stored_fields : Hash(Int64, Hash(String, String))
      @total_doc_length : Int64 = 0_i64
      @dropped_terms_count : Int64 = 0_i64
      @dropped_docs_count : Int64 = 0_i64

      # Reusable zero-alloc scratch buffers for add_document
      @add_term_epoch : Array(UInt32)
      @add_term_slot : Array(Int32)
      @add_epoch : UInt32 = 0_u32
      @add_unique_tids : Array(Int32)
      @add_tfs : Array(Int32)
      @add_pos_head : Array(Int32)
      @add_pos_tail : Array(Int32)
      @add_tok_pos : Array(Int32)
      @add_tok_next : Array(Int32)

      # Reusable zero-alloc scratch buffers for search
      @score_epoch : Array(UInt32)
      @score_vals : Array(Float64)
      @score_cur_epoch : UInt32 = 0_u32
      @touched_idocs : Array(Int32)
      @top_heap : Array({Int64, Float64})

      def initialize(
        @analyzer : Analyzer = Analyzer.new,
        @k1 : Float64 = 1.2,
        @b : Float64 = 0.75,
        @max_terms : Int64? = nil,
        @max_docs : Int64? = nil,
      )
        @terms = Array(String).new(128)
        @term_lists = Array(TermPostingList).new(128)
        @term_active = Array(Bool).new(128)
        @term_hashes = Array(UInt64).new(128)
        @term_buckets = Array(Int32).new(256, 0)
        @term_mask = 255

        @raw_cache_keys = Array(Bytes).new(256)
        @raw_cache_tids = Array(Int32).new(256)
        @raw_cache_hashes = Array(UInt64).new(256)
        @raw_cache_buckets = Array(Int32).new(512, 0)
        @raw_cache_mask = 511

        @doc_id_to_idoc = DocIdMap.new(512)
        @idoc_to_doc_id = Array(Int64).new(256)
        @idoc_lengths = Array(Int32).new(256)
        @idoc_deleted = Array(Bool).new(256)
        @idoc_term_starts = Array(Int32).new(256)
        @idoc_term_counts = Array(Int32).new(256)
        @doc_term_pool = Array(Int32).new(2048)

        @stored_fields = {} of Int64 => Hash(String, String)

        @add_term_epoch = Array(UInt32).new(128)
        @add_term_slot = Array(Int32).new(128)
        @add_unique_tids = Array(Int32).new(64)
        @add_tfs = Array(Int32).new(64)
        @add_pos_head = Array(Int32).new(64)
        @add_pos_tail = Array(Int32).new(64)
        @add_tok_pos = Array(Int32).new(64)
        @add_tok_next = Array(Int32).new(64)

        @score_epoch = Array(UInt32).new(256)
        @score_vals = Array(Float64).new(256)
        @touched_idocs = Array(Int32).new(256)
        @top_heap = Array({Int64, Float64}).new(32)
      end

      def dropped_terms_count : Int64
        @mutex.synchronize { @dropped_terms_count }
      end

      def dropped_docs_count : Int64
        @mutex.synchronize { @dropped_docs_count }
      end

      # Total number of indexed documents.
      def doc_count : Int64
        @mutex.synchronize { @live_doc_count.to_i64 }
      end

      # Average analyzed token length across all indexed documents.
      def avg_doc_length : Float64
        @mutex.synchronize do
          return 0.0 if @live_doc_count == 0
          @total_doc_length.to_f64 / @live_doc_count.to_f64
        end
      end

      # Number of distinct indexed terms in the dictionary.
      def term_count : Int32
        @mutex.synchronize { @active_term_count }
      end

      # Returns the analyzed token length for `doc_id`, or `nil` if absent.
      def doc_length(doc_id : Int64) : Int32?
        @mutex.synchronize do
          if idoc = @doc_id_to_idoc[doc_id]?
            @idoc_lengths[idoc]
          else
            nil
          end
        end
      end

      # Returns `true` if `doc_id` is currently indexed.
      def has_document?(doc_id : Int64) : Bool
        @mutex.synchronize { @doc_id_to_idoc.has_key?(doc_id) }
      end

      # Returns a snapshot of the posting map (`doc_id => Posting`) for an already-analyzed `term`.
      def postings_for(term : String) : Hash(Int64, Posting)?
        @mutex.synchronize do
          tid = lookup_term_id_bytes(term.to_slice)
          return nil if tid < 0
          plist = @term_lists[tid]
          out = Hash(Int64, Posting).new(initial_capacity: plist.live_count)
          idocs = plist.idocs.to_unsafe
          tfs = plist.tfs.to_unsafe
          poff = plist.pos_or_off.to_unsafe
          epos = plist.extra_positions.to_unsafe
          del = @idoc_deleted.to_unsafe
          dids = @idoc_to_doc_id.to_unsafe
          n = plist.idocs.size
          i = 0
          while i < n
            idoc = idocs[i]
            unless del[idoc]
              tf = tfs[i]
              pos_arr = if tf == 1
                          [poff[i]]
                        else
                          ps = poff[i]
                          Array(Int32).new(tf) { |k| epos[ps + k] }
                        end
              out[dids[idoc]] = Posting.new(tf, pos_arr)
            end
            i += 1
          end
          out
        end
      end

      # Returns optional stored fields associated with `doc_id`, if any.
      def stored_fields(doc_id : Int64) : Hash(String, String)?
        @mutex.synchronize { @stored_fields[doc_id]?.try(&.dup) }
      end

      # Returns a specific stored field value for `doc_id`, or `nil`.
      def stored_field(doc_id : Int64, key : String) : String?
        @mutex.synchronize { @stored_fields[doc_id]?.try(&.[key]?) }
      end

      # Extracts global corpus-wide BM25 statistics (`doc_count`, `avgdl`, `df`).
      def corpus_stats : CorpusStats
        @mutex.synchronize do
          n = @live_doc_count.to_i64
          avg = n > 0 ? @total_doc_length.to_f64 / n.to_f64 : 0.0
          df = Hash(String, Int64).new(initial_capacity: @active_term_count)
          i = 0
          tn = @terms.size
          while i < tn
            if @term_active[i]
              df[@terms[i]] = @term_lists[i].live_count.to_i64
            end
            i += 1
          end
          CorpusStats.new(n, avg, df)
        end
      end

      # Freezes the current index state into an immutable, binary-serializable
      # `InvertedIndexSegment` for cold-storage persistence (zero intermediate
      # per-posting Array allocations).
      def to_segment(include_positions : Bool = true) : InvertedIndexSegment
        @mutex.synchronize do
          live_n = @live_doc_count
          total_idocs = @idoc_to_doc_id.size
          del = @idoc_deleted.to_unsafe
          dids_all = @idoc_to_doc_id.to_unsafe
          dlens_all = @idoc_lengths.to_unsafe

          # Build sorted doc_ids and doc_lengths
          sorted_docs = Array(Int64).new(live_n)
          sorted_doc_lens = Array(Int32).new(live_n)

          if @docs_sorted && !@has_deletions
            sorted_docs.concat(@idoc_to_doc_id)
            sorted_doc_lens.concat(@idoc_lengths)
          elsif @docs_sorted
            i = 0
            while i < total_idocs
              unless del[i]
                sorted_docs << dids_all[i]
                sorted_doc_lens << dlens_all[i]
              end
              i += 1
            end
          else
            live_idocs = Array(Int32).new(live_n)
            i = 0
            while i < total_idocs
              live_idocs << i unless del[i]
              i += 1
            end
            live_idocs.sort! { |a, b| dids_all[a] <=> dids_all[b] }
            live_idocs.each do |idoc|
              sorted_docs << dids_all[idoc]
              sorted_doc_lens << dlens_all[idoc]
            end
          end

          # Collect and sort active term IDs lexicographically by term string
          active_tids = Array(Int32).new(@active_term_count)
          total_postings = 0
          total_positions = 0
          tn = @terms.size
          ti = 0
          while ti < tn
            if @term_active[ti]
              active_tids << ti
              pl = @term_lists[ti]
              total_postings += pl.live_count
              total_positions += pl.total_positions if include_positions
            end
            ti += 1
          end

          terms_ptr = @terms.to_unsafe
          active_tids.sort! { |a, b| terms_ptr[a] <=> terms_ptr[b] }

          sorted_terms = Array(String).new(active_tids.size)
          term_posting_starts = Array(Int32).new(active_tids.size + 1)
          posting_doc_ids = Array(Int64).new(total_postings)
          posting_tfs = Array(Int32).new(total_postings)
          posting_pos_starts = include_positions ? Array(Int32).new(total_postings + 1) : [] of Int32
          posting_positions = include_positions ? Array(Int32).new(total_positions) : [] of Int32

          no_del = !@has_deletions
          fast_sorted = @docs_sorted
          tids_ptr = active_tids.to_unsafe
          active_n = active_tids.size
          k = 0
          while k < active_n
            tid = tids_ptr[k]
            sorted_terms << terms_ptr[tid]
            term_posting_starts << posting_doc_ids.size

            pl = @term_lists[tid]
            p_idocs = pl.idocs.to_unsafe
            p_tfs = pl.tfs.to_unsafe
            p_poff = pl.pos_or_off.to_unsafe
            p_epos = pl.extra_positions.to_unsafe
            plen = pl.idocs.size

            if fast_sorted && no_del
              pi = 0
              while pi < plen
                posting_doc_ids << dids_all[p_idocs[pi]]
                tf = p_tfs[pi]
                posting_tfs << tf
                if include_positions
                  posting_pos_starts << posting_positions.size
                  if tf == 1
                    posting_positions << p_poff[pi]
                  else
                    ps = p_poff[pi]
                    j = 0
                    while j < tf
                      posting_positions << p_epos[ps + j]
                      j += 1
                    end
                  end
                end
                pi += 1
              end
            elsif fast_sorted
              pi = 0
              while pi < plen
                idoc = p_idocs[pi]
                unless del[idoc]
                  posting_doc_ids << dids_all[idoc]
                  tf = p_tfs[pi]
                  posting_tfs << tf
                  if include_positions
                    posting_pos_starts << posting_positions.size
                    if tf == 1
                      posting_positions << p_poff[pi]
                    else
                      ps = p_poff[pi]
                      j = 0
                      while j < tf
                        posting_positions << p_epos[ps + j]
                        j += 1
                      end
                    end
                  end
                end
                pi += 1
              end
            else
              # Out-of-order doc_ids: sort posting indices by doc_id
              order = Array(Int32).new(pl.live_count)
              pi = 0
              while pi < plen
                idoc = p_idocs[pi]
                order << pi unless del[idoc]
                pi += 1
              end
              order.sort! { |a, b| dids_all[p_idocs[a]] <=> dids_all[p_idocs[b]] }
              order.each do |opi|
                idoc = p_idocs[opi]
                posting_doc_ids << dids_all[idoc]
                tf = p_tfs[opi]
                posting_tfs << tf
                if include_positions
                  posting_pos_starts << posting_positions.size
                  if tf == 1
                    posting_positions << p_poff[opi]
                  else
                    ps = p_poff[opi]
                    j = 0
                    while j < tf
                      posting_positions << p_epos[ps + j]
                      j += 1
                    end
                  end
                end
              end
            end

            k += 1
          end
          term_posting_starts << posting_doc_ids.size
          posting_pos_starts << posting_positions.size if include_positions

          InvertedIndexSegment.from_flat(
            sorted_terms,
            term_posting_starts,
            posting_doc_ids,
            posting_tfs,
            posting_pos_starts,
            posting_positions,
            sorted_docs,
            sorted_doc_lens,
            @total_doc_length,
            analyzer: @analyzer,
            k1: @k1,
            b: @b,
            has_positions: include_positions,
          )
        end
      end

      # Indexes a document under `doc_id`. If `doc_id` already exists, replaces it.
      # Respects optional `max_docs` and `max_terms` cardinality caps.
      def add_document(
        doc_id : Int64,
        text : String,
        fields : Hash(String, String)? = nil,
      ) : Nil
        @mutex.synchronize do
          replacing = if @idoc_to_doc_id.size > 0 && doc_id <= @max_doc_id
                        @doc_id_to_idoc.has_key?(doc_id)
                      else
                        false
                      end
          if !replacing
            if cap = @max_docs
              if @live_doc_count.to_i64 >= cap
                @dropped_docs_count += 1_i64
                return
              end
            end
          else
            delete_document_unlocked(doc_id)
          end

          # Advance per-document deduplication epoch
          @add_epoch &+= 1_u32
          if @add_epoch == 0_u32
            @add_term_epoch.fill(0_u32)
            @add_epoch = 1_u32
          end
          epoch = @add_epoch

          @add_unique_tids.clear
          @add_tfs.clear
          @add_pos_head.clear
          @add_pos_tail.clear
          @add_tok_pos.clear
          @add_tok_next.clear

          doc_len = 0
          tcap = @max_terms

          if text.ascii_only?
            min_len = @analyzer.min_token_length
            do_stem = @analyzer.stem?
            @analyzer.each_raw_ascii_token_bytes(text) do |raw_bytes, pos|
              tid = resolve_raw_ascii_token(raw_bytes, min_len, do_stem, tcap)
              next if tid == -2 # stopword or below min_token_length
              doc_len += 1
              next if tid < 0 # dropped by max_terms

              record_doc_token(tid, pos, epoch)
            end
          else
            @analyzer.each_analyzed_term_bytes(text) do |term_bytes, pos|
              doc_len += 1
              tid = get_or_insert_term_id(term_bytes, tcap)
              next if tid < 0

              record_doc_token(tid, pos, epoch)
            end
          end

          # Register new dense internal doc ID
          idoc = @idoc_to_doc_id.size
          if idoc > 0 && doc_id <= @last_doc_id
            @docs_sorted = false
          end
          @last_doc_id = doc_id
          @max_doc_id = doc_id if idoc == 0 || doc_id > @max_doc_id

          @doc_id_to_idoc[doc_id] = idoc
          @idoc_to_doc_id << doc_id
          @idoc_lengths << doc_len
          @idoc_deleted << false
          @score_epoch << 0_u32
          @score_vals << 0.0
          @live_doc_count += 1
          @total_doc_length += doc_len.to_i64

          u_cnt = @add_unique_tids.size
          @idoc_term_starts << @doc_term_pool.size
          @idoc_term_counts << u_cnt

          u_tids = @add_unique_tids.to_unsafe
          u_tfs = @add_tfs.to_unsafe
          u_heads = @add_pos_head.to_unsafe
          tok_pos = @add_tok_pos.to_unsafe
          tok_next = @add_tok_next.to_unsafe
          lists_ptr = @term_lists.to_unsafe

          si = 0
          while si < u_cnt
            tid = u_tids[si]
            tf = u_tfs[si]
            head = u_heads[si]
            @doc_term_pool << tid
            pl = lists_ptr[tid]
            if tf == 1
              pl.append_one(idoc, tok_pos[head])
            else
              pl.begin_multi(idoc, tf)
              cur = head
              while cur >= 0
                pl.push_pos(tok_pos[cur])
                cur = tok_next[cur]
              end
            end
            si += 1
          end

          @stored_fields[doc_id] = fields.dup if fields
        end
      end

      @[AlwaysInline]
      private def record_doc_token(tid : Int32, pos : Int32, epoch : UInt32) : Nil
        tok_idx = @add_tok_pos.size
        @add_tok_pos << pos
        @add_tok_next << -1

        if @add_term_epoch.to_unsafe[tid] != epoch
          @add_term_epoch.to_unsafe[tid] = epoch
          slot = @add_unique_tids.size
          @add_term_slot.to_unsafe[tid] = slot
          @add_unique_tids << tid
          @add_tfs << 1
          @add_pos_head << tok_idx
          @add_pos_tail << tok_idx
        else
          slot = @add_term_slot.to_unsafe[tid]
          @add_tfs.to_unsafe[slot] += 1
          tail = @add_pos_tail.to_unsafe[slot]
          @add_tok_next.to_unsafe[tail] = tok_idx
          @add_pos_tail.to_unsafe[slot] = tok_idx
        end
      end

      # Resolves a raw lowercased ASCII token via the bounded raw-token cache:
      # - returns `-2` if excluded (stopword / shorter than min_token_length / empty stem)
      # - returns `-1` if dropped by `max_terms`
      # - returns `tid >= 0` for an active term
      @[AlwaysInline]
      private def resolve_raw_ascii_token(
        raw_bytes : Bytes,
        min_len : Int32,
        do_stem : Bool,
        max_terms : Int64?,
      ) : Int32
        ptr = raw_bytes.to_unsafe
        len = raw_bytes.size
        return -2 if len < min_len

        h = hash_term_bytes(ptr, len)
        bptr = @raw_cache_buckets.to_unsafe
        hptr = @raw_cache_hashes.to_unsafe
        kptr = @raw_cache_keys.to_unsafe
        tptr = @raw_cache_tids.to_unsafe
        mask = @raw_cache_mask
        slot = (h & mask.to_u64).to_i32

        loop do
          entry = bptr[slot]
          break if entry == 0
          idx = entry - 1
          if hptr[idx] == h
            ck = kptr[idx]
            if ck.size == len && ck.to_unsafe.memcmp(ptr, len) == 0
              cached_tid = tptr[idx]
              return -2 if cached_tid == -2
              unless @term_active.to_unsafe[cached_tid]
                if tcap = max_terms
                  if @active_term_count.to_i64 >= tcap
                    @dropped_terms_count += 1_i64
                    return -1
                  end
                end
                @term_active.to_unsafe[cached_tid] = true
                @active_term_count += 1
              end
              return cached_tid
            end
          end
          slot = (slot + 1) & mask
        end

        # Cache miss: check stopword, stem in-place (on a stack copy so raw_bytes stays intact for cache),
        # and look up / insert into term dictionary.
        if @analyzer.stopword_bytes?(ptr, len)
          insert_raw_cache(slot, h, raw_bytes, -2)
          return -2
        end

        tid = if do_stem
                if len <= 256
                  sbuf = uninitialized UInt8[256]
                  sbuf.to_unsafe.copy_from(ptr, len)
                  slen = @analyzer.stem_bytes_in_place(sbuf.to_unsafe, len)
                  return -2 if slen == 0
                  get_or_insert_term_id(Slice.new(sbuf.to_unsafe, slen), max_terms)
                else
                  hbuf = Bytes.new(len)
                  hbuf.to_unsafe.copy_from(ptr, len)
                  slen = @analyzer.stem_bytes_in_place(hbuf.to_unsafe, len)
                  return -2 if slen == 0
                  get_or_insert_term_id(hbuf[0, slen], max_terms)
                end
              else
                get_or_insert_term_id(raw_bytes, max_terms)
              end

        insert_raw_cache(slot, h, raw_bytes, tid) if tid >= 0
        tid
      end

      private def insert_raw_cache(slot : Int32, h : UInt64, raw_bytes : Bytes, tid : Int32) : Nil
        return if @raw_cache_keys.size >= RAW_CACHE_MAX_ENTRIES
        copy = Bytes.new(raw_bytes.size)
        raw_bytes.copy_to(copy) unless raw_bytes.empty?
        idx = @raw_cache_keys.size
        @raw_cache_keys << copy
        @raw_cache_tids << tid
        @raw_cache_hashes << h
        @raw_cache_buckets.to_unsafe[slot] = idx + 1

        if @raw_cache_keys.size * 10 >= @raw_cache_buckets.size * 6
          rehash_raw_cache(@raw_cache_buckets.size << 1)
        end
      end

      private def rehash_raw_cache(new_cap : Int32) : Nil
        new_buckets = Array(Int32).new(new_cap, 0)
        bptr = new_buckets.to_unsafe
        hptr = @raw_cache_hashes.to_unsafe
        mask = new_cap - 1
        n = @raw_cache_keys.size
        i = 0
        while i < n
          slot = (hptr[i] & mask.to_u64).to_i32
          while bptr[slot] != 0
            slot = (slot + 1) & mask
          end
          bptr[slot] = i + 1
          i += 1
        end
        @raw_cache_buckets = new_buckets
        @raw_cache_mask = mask
      end

      # Removes `doc_id` from the index, updating document counts and posting lists.
      # Returns `true` if the document existed and was removed.
      def delete_document(doc_id : Int64) : Bool
        @mutex.synchronize { delete_document_unlocked(doc_id) }
      end

      private def delete_document_unlocked(doc_id : Int64) : Bool
        idoc = @doc_id_to_idoc.delete(doc_id)
        return false unless idoc

        @idoc_deleted[idoc] = true
        @has_deletions = true
        @live_doc_count -= 1
        @total_doc_length -= @idoc_lengths[idoc].to_i64

        tstart = @idoc_term_starts[idoc]
        tcnt = @idoc_term_counts[idoc]
        pool = @doc_term_pool.to_unsafe
        i = 0
        while i < tcnt
          tid = pool[tstart + i]
          pl = @term_lists[tid]
          pl.live_count -= 1
          if pl.live_count == 0 && @term_active[tid]
            @term_active[tid] = false
            @active_term_count -= 1
          end
          i += 1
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
        @mutex.synchronize do
          delete_document_unlocked(doc_id)
          add_document(doc_id, text, fields: fields)
        end
      end

      # Searches the index using Okapi BM25 ranking.
      # When `match_all` is `true`, only documents containing every analyzed query
      # term are returned. Results are ordered by descending BM25 score.
      def search(
        query : String,
        limit : Int32 = 10,
        match_all : Bool = false,
        corpus_stats : CorpusStats? = nil,
      ) : Array({Int64, Float64})
        return [] of {Int64, Float64} if limit <= 0

        @mutex.synchronize do
          return [] of {Int64, Float64} if @live_doc_count == 0

          tids = Array(Int32).new(8)
          missing = false
          @analyzer.each_analyzed_term_bytes(query) do |term_bytes, _pos|
            tid = lookup_term_id_bytes(term_bytes)
            if tid < 0
              missing = true
              next
            end
            tids << tid unless tids.includes?(tid)
          end

          if match_all
            return [] of {Int64, Float64} if missing || tids.empty?
            search_conjunctive_tids(tids, limit, corpus_stats)
          else
            return [] of {Int64, Float64} if tids.empty?
            search_disjunctive_tids(tids, limit, corpus_stats)
          end
        end
      end

      # Exact consecutive positional phrase search ranked by BM25.
      # Preserves token position gaps across stop words.
      def search_phrase(
        phrase : String,
        limit : Int32 = 10,
        corpus_stats : CorpusStats? = nil,
      ) : Array({Int64, Float64})
        return [] of {Int64, Float64} if limit <= 0

        @mutex.synchronize do
          return [] of {Int64, Float64} if @live_doc_count == 0

          phrase_tids = Array(Int32).new(8)
          phrase_positions = Array(Int32).new(8)
          missing = false

          @analyzer.each_analyzed_term_bytes(phrase) do |term_bytes, pos|
            tid = lookup_term_id_bytes(term_bytes)
            if tid < 0
              missing = true
              next
            end
            phrase_tids << tid
            phrase_positions << pos
          end

          return [] of {Int64, Float64} if missing || phrase_tids.empty?

          if phrase_tids.size == 1
            return search_disjunctive_tids(phrase_tids, limit, corpus_stats)
          end

          first_pos = phrase_positions[0]
          pcount = phrase_tids.size
          lists = Array(TermPostingList).new(pcount) { |i| @term_lists[phrase_tids[i]] }
          rel_offsets = Array(Int32).new(pcount) { |i| phrase_positions[i] - first_pos }

          # Choose smallest posting list to drive intersection
          smallest_idx = 0
          i = 1
          while i < pcount
            if lists[i].idocs.size < lists[smallest_idx].idocs.size
              smallest_idx = i
            end
            i += 1
          end

          # Deduplicate term IDs and precompute IDFs ONCE outside the candidate loop
          unique_tids = Array(Int32).new(pcount)
          phrase_tids.each { |t| unique_tids << t unless unique_tids.includes?(t) }
          u_lists = Array(TermPostingList).new(unique_tids.size) { |idx| @term_lists[unique_tids[idx]] }

          n = corpus_stats ? corpus_stats.doc_count : @live_doc_count.to_i64
          avgdl = corpus_stats ? corpus_stats.avgdl : (@total_doc_length.to_f64 / @live_doc_count.to_f64)
          u_idfs = Array(Float64).new(unique_tids.size) do |idx|
            tid = unique_tids[idx]
            df = corpus_stats ? (corpus_stats.df[@terms[tid]]? || u_lists[idx].live_count.to_i64) : u_lists[idx].live_count.to_i64
            compute_idf(n, df)
          end

          one_minus_b = 1.0 - @b
          b_over_avgdl = avgdl > 0.0 ? (@b / avgdl) : 0.0
          k1 = @k1
          k1_plus_1 = k1 + 1.0

          del = @idoc_deleted.to_unsafe
          no_del = !@has_deletions
          dids_all = @idoc_to_doc_id.to_unsafe
          dlens_all = @idoc_lengths.to_unsafe

          # Maintain cursor per posting list for O(N) synchronized merge intersection
          cursors = Array(Int32).new(pcount, 0)
          found_pos = Array(Int32).new(pcount, 0)
          cptr = cursors.to_unsafe
          fptr = found_pos.to_unsafe
          lptr = lists.to_unsafe
          roffs = rel_offsets.to_unsafe

          driver = lists[smallest_idx]
          d_idocs = driver.idocs.to_unsafe
          d_len = driver.idocs.size

          heap = @top_heap
          heap.clear
          min_score = -Float64::INFINITY

          di = 0
          while di < d_len
            idoc = d_idocs[di]
            di += 1
            next unless no_del || !del[idoc]

            # Advance all other posting lists to >= idoc using galloping/linear advance
            all_have = true
            li = 0
            while li < pcount
              if li == smallest_idx
                fptr[li] = di - 1
              else
                pl = lptr[li]
                arr = pl.idocs.to_unsafe
                alen = pl.idocs.size
                cur = cptr[li]
                # Gallop forward if far behind
                if cur < alen && arr[cur] < idoc
                  step = 1
                  while cur + step < alen && arr[cur + step] < idoc
                    cur += step
                    step <<= 1
                  end
                  lo = cur
                  hi = Math.min(cur + step, alen - 1)
                  while lo <= hi
                    mid = lo + ((hi - lo) >> 1)
                    if arr[mid] < idoc
                      lo = mid + 1
                    else
                      hi = mid - 1
                    end
                  end
                  cur = lo
                  cptr[li] = cur
                end
                if cur >= alen || arr[cur] != idoc
                  all_have = false
                  break
                end
                fptr[li] = cur
              end
              li += 1
            end
            next unless all_have

            # Verify exact consecutive positional alignment
            pl0 = lptr[0]
            p0_idx = fptr[0]
            tf0 = pl0.tfs.to_unsafe[p0_idx]

            matched = false
            if tf0 == 1
              start_pos = pl0.pos_or_off.to_unsafe[p0_idx]
              all_aligned = true
              li = 1
              while li < pcount
                unless lptr[li].has_position_at?(fptr[li], start_pos + roffs[li])
                  all_aligned = false
                  break
                end
                li += 1
              end
              matched = all_aligned
            else
              ps0 = pl0.pos_or_off.to_unsafe[p0_idx]
              pos0_ptr = pl0.extra_positions.to_unsafe
              k = 0
              while k < tf0
                start_pos = pos0_ptr[ps0 + k]
                all_aligned = true
                li = 1
                while li < pcount
                  unless lptr[li].has_position_at?(fptr[li], start_pos + roffs[li])
                    all_aligned = false
                    break
                  end
                  li += 1
                end
                if all_aligned
                  matched = true
                  break
                end
                k += 1
              end
            end
            next unless matched

            # Score matching doc using precomputed IDFs
            dl = dlens_all[idoc]
            dl_norm = avgdl > 0.0 ? (one_minus_b + b_over_avgdl * dl.to_f64) : 1.0
            k1_dl = k1 * dl_norm
            score = 0.0
            if unique_tids.size == pcount
              # Common case: all phrase terms are distinct — we ALREADY have posting indices in fptr!
              li = 0
              while li < pcount
                tf = lptr[li].tfs.to_unsafe[fptr[li]].to_f64
                score += u_idfs.to_unsafe[li] * (tf * k1_plus_1) / (tf + k1_dl)
                li += 1
              end
            else
              ui = 0
              ulen = u_lists.size
              while ui < ulen
                pidx = u_lists.to_unsafe[ui].find_idoc_index(idoc)
                if pidx >= 0
                  tf = u_lists.to_unsafe[ui].tfs.to_unsafe[pidx].to_f64
                  score += u_idfs.to_unsafe[ui] * (tf * k1_plus_1) / (tf + k1_dl)
                end
                ui += 1
              end
            end

            did = dids_all[idoc]
            min_score = top_k_push(heap, limit, did, score, min_score)
          end

          top_k_finish(heap)
        end
      end

      # Prefix search matching all indexed terms starting with each normalized
      # prefix token, ranked by BM25.
      def search_prefix(
        prefix : String,
        limit : Int32 = 10,
        corpus_stats : CorpusStats? = nil,
      ) : Array({Int64, Float64})
        return [] of {Int64, Float64} if limit <= 0
        prefixes = @analyzer.normalize_prefixes(prefix).uniq
        return [] of {Int64, Float64} if prefixes.empty?

        @mutex.synchronize do
          return [] of {Int64, Float64} if @live_doc_count == 0

          matched_tids = [] of Int32
          tn = @terms.size
          i = 0
          while i < tn
            if @term_active[i]
              term = @terms[i]
              if prefixes.any? { |p| term.starts_with?(p) }
                matched_tids << i
              end
            end
            i += 1
          end

          return [] of {Int64, Float64} if matched_tids.empty?
          search_disjunctive_tids(matched_tids, limit, corpus_stats)
        end
      end

      private def search_disjunctive_tids(
        tids : Array(Int32),
        limit : Int32,
        corpus_stats : CorpusStats?,
      ) : Array({Int64, Float64})
        n = corpus_stats ? corpus_stats.doc_count : @live_doc_count.to_i64
        avgdl = corpus_stats ? corpus_stats.avgdl : (@total_doc_length.to_f64 / @live_doc_count.to_f64)
        one_minus_b = 1.0 - @b
        b_over_avgdl = avgdl > 0.0 ? (@b / avgdl) : 0.0
        k1 = @k1
        k1_plus_1 = k1 + 1.0

        del = @idoc_deleted.to_unsafe
        no_del = !@has_deletions
        dids_all = @idoc_to_doc_id.to_unsafe
        dlens_all = @idoc_lengths.to_unsafe

        # Single-term fast path: skip score accumulator array completely!
        if tids.size == 1
          tid = tids[0]
          pl = @term_lists[tid]
          df = corpus_stats ? (corpus_stats.df[@terms[tid]]? || pl.live_count.to_i64) : pl.live_count.to_i64
          idf = compute_idf(n, df)
          idf_k1p1 = idf * k1_plus_1

          heap = @top_heap
          heap.clear
          min_score = -Float64::INFINITY
          idocs = pl.idocs.to_unsafe
          tfs = pl.tfs.to_unsafe
          plen = pl.idocs.size
          i = 0
          while i < plen
            idoc = idocs[i]
            tf = tfs[i].to_f64
            i += 1
            next unless no_del || !del[idoc]
            dl = dlens_all[idoc]
            dl_norm = avgdl > 0.0 ? (one_minus_b + b_over_avgdl * dl.to_f64) : 1.0
            score = (idf_k1p1 * tf) / (tf + k1 * dl_norm)
            min_score = top_k_push(heap, limit, dids_all[idoc], score, min_score)
          end
          return top_k_finish(heap)
        end

        # Multi-term disjunctive path using generation-stamped dense score array (ZERO Hash allocations!)
        @score_cur_epoch &+= 1_u32
        if @score_cur_epoch == 0_u32
          @score_epoch.fill(0_u32)
          @score_cur_epoch = 1_u32
        end
        epoch = @score_cur_epoch
        se_ptr = @score_epoch.to_unsafe
        sv_ptr = @score_vals.to_unsafe
        touched = @touched_idocs
        touched.clear

        ti = 0
        tcnt = tids.size
        while ti < tcnt
          tid = tids.to_unsafe[ti]
          pl = @term_lists[tid]
          df = corpus_stats ? (corpus_stats.df[@terms[tid]]? || pl.live_count.to_i64) : pl.live_count.to_i64
          idf = compute_idf(n, df)
          idf_k1p1 = idf * k1_plus_1

          idocs = pl.idocs.to_unsafe
          tfs = pl.tfs.to_unsafe
          plen = pl.idocs.size
          i = 0
          while i < plen
            idoc = idocs[i]
            tf = tfs[i].to_f64
            i += 1
            next unless no_del || !del[idoc]
            dl = dlens_all[idoc]
            dl_norm = avgdl > 0.0 ? (one_minus_b + b_over_avgdl * dl.to_f64) : 1.0
            term_score = (idf_k1p1 * tf) / (tf + k1 * dl_norm)
            if se_ptr[idoc] == epoch
              sv_ptr[idoc] += term_score
            else
              se_ptr[idoc] = epoch
              sv_ptr[idoc] = term_score
              touched << idoc
            end
          end
          ti += 1
        end

        return [] of {Int64, Float64} if touched.empty?

        heap = @top_heap
        heap.clear
        min_score = -Float64::INFINITY
        tptr = touched.to_unsafe
        tlen = touched.size
        i = 0
        while i < tlen
          idoc = tptr[i]
          min_score = top_k_push(heap, limit, dids_all[idoc], sv_ptr[idoc], min_score)
          i += 1
        end
        top_k_finish(heap)
      end

      private def search_conjunctive_tids(
        tids : Array(Int32),
        limit : Int32,
        corpus_stats : CorpusStats?,
      ) : Array({Int64, Float64})
        tcnt = tids.size
        if tcnt == 1
          return search_disjunctive_tids(tids, limit, corpus_stats)
        end

        # Sort terms by ascending posting list length so smallest list drives galloping intersection
        lists = Array(TermPostingList).new(tcnt) { |i| @term_lists[tids[i]] }
        order = Array(Int32).new(tcnt) { |i| i }
        order.sort! { |a, b| lists[a].idocs.size <=> lists[b].idocs.size }

        sorted_lists = Array(TermPostingList).new(tcnt) { |i| lists[order[i]] }
        n = corpus_stats ? corpus_stats.doc_count : @live_doc_count.to_i64
        avgdl = corpus_stats ? corpus_stats.avgdl : (@total_doc_length.to_f64 / @live_doc_count.to_f64)
        idfs = Array(Float64).new(tcnt) do |i|
          tid = tids[order[i]]
          pl = sorted_lists[i]
          df = corpus_stats ? (corpus_stats.df[@terms[tid]]? || pl.live_count.to_i64) : pl.live_count.to_i64
          compute_idf(n, df)
        end

        one_minus_b = 1.0 - @b
        b_over_avgdl = avgdl > 0.0 ? (@b / avgdl) : 0.0
        k1 = @k1
        k1_plus_1 = k1 + 1.0

        del = @idoc_deleted.to_unsafe
        no_del = !@has_deletions
        dids_all = @idoc_to_doc_id.to_unsafe
        dlens_all = @idoc_lengths.to_unsafe

        lptr = sorted_lists.to_unsafe
        idf_ptr = idfs.to_unsafe
        cursors = Array(Int32).new(tcnt, 0)
        cptr = cursors.to_unsafe

        driver = sorted_lists[0]
        d_idocs = driver.idocs.to_unsafe
        d_tfs = driver.tfs.to_unsafe
        d_len = driver.idocs.size

        heap = @top_heap
        heap.clear
        min_score = -Float64::INFINITY

        di = 0
        while di < d_len
          idoc = d_idocs[di]
          tf0 = d_tfs[di].to_f64
          di += 1
          next unless no_del || !del[idoc]

          all_have = true
          li = 1
          while li < tcnt
            pl = lptr[li]
            arr = pl.idocs.to_unsafe
            alen = pl.idocs.size
            cur = cptr[li]
            if cur < alen && arr[cur] < idoc
              step = 1
              while cur + step < alen && arr[cur + step] < idoc
                cur += step
                step <<= 1
              end
              lo = cur
              hi = Math.min(cur + step, alen - 1)
              while lo <= hi
                mid = lo + ((hi - lo) >> 1)
                if arr[mid] < idoc
                  lo = mid + 1
                else
                  hi = mid - 1
                end
              end
              cur = lo
              cptr[li] = cur
            end
            if cur >= alen || arr[cur] != idoc
              all_have = false
              break
            end
            li += 1
          end
          next unless all_have

          dl = dlens_all[idoc]
          dl_norm = avgdl > 0.0 ? (one_minus_b + b_over_avgdl * dl.to_f64) : 1.0
          k1_dl = k1 * dl_norm

          score = idf_ptr[0] * (tf0 * k1_plus_1) / (tf0 + k1_dl)
          li = 1
          while li < tcnt
            tfi = lptr[li].tfs.to_unsafe[cptr[li]].to_f64
            score += idf_ptr[li] * (tfi * k1_plus_1) / (tfi + k1_dl)
            li += 1
          end

          min_score = top_k_push(heap, limit, dids_all[idoc], score, min_score)
        end

        top_k_finish(heap)
      end

      # Zero-allocation Bytes lookup in the term dictionary; returns term_id >= 0 if active, else -1.
      @[AlwaysInline]
      private def lookup_term_id_bytes(bytes : Bytes) : Int32
        bptr = @term_buckets.to_unsafe
        hptr = @term_hashes.to_unsafe
        tptr = @terms.to_unsafe
        aptr = @term_active.to_unsafe
        mask = @term_mask
        ptr = bytes.to_unsafe
        len = bytes.size
        h = hash_term_bytes(ptr, len)
        slot = (h & mask.to_u64).to_i32

        loop do
          entry = bptr[slot]
          return -1 if entry == 0
          tid = entry - 1
          if hptr[tid] == h
            s = tptr[tid]
            if s.bytesize == len && (len == 0 || s.to_unsafe.memcmp(ptr, len) == 0)
              return aptr[tid] ? tid : -1
            end
          end
          slot = (slot + 1) & mask
        end
      end

      # Looks up `bytes` in the dictionary without allocating a `String`; only allocates
      # a `String` when inserting a genuinely new term. Returns `-1` if dropped by `max_terms`.
      @[AlwaysInline]
      private def get_or_insert_term_id(bytes : Bytes, max_terms : Int64?) : Int32
        bptr = @term_buckets.to_unsafe
        hptr = @term_hashes.to_unsafe
        tptr = @terms.to_unsafe
        aptr = @term_active.to_unsafe
        mask = @term_mask
        ptr = bytes.to_unsafe
        len = bytes.size
        h = hash_term_bytes(ptr, len)
        slot = (h & mask.to_u64).to_i32

        loop do
          entry = bptr[slot]
          if entry == 0
            if tcap = max_terms
              if @active_term_count.to_i64 >= tcap
                @dropped_terms_count += 1_i64
                return -1
              end
            end

            tid = @terms.size
            @terms << String.new(bytes)
            @term_lists << TermPostingList.new
            @term_active << true
            @term_hashes << h
            @add_term_epoch << 0_u32
            @add_term_slot << 0
            @active_term_count += 1
            bptr[slot] = tid + 1

            if @terms.size * 10 >= @term_buckets.size * 6
              rehash_terms(@term_buckets.size << 1)
            end
            return tid
          end

          tid = entry - 1
          if hptr[tid] == h
            s = tptr[tid]
            if s.bytesize == len && (len == 0 || s.to_unsafe.memcmp(ptr, len) == 0)
              unless aptr[tid]
                if tcap = max_terms
                  if @active_term_count.to_i64 >= tcap
                    @dropped_terms_count += 1_i64
                    return -1
                  end
                end
                aptr[tid] = true
                @active_term_count += 1
              end
              return tid
            end
          end

          slot = (slot + 1) & mask
        end
      end

      private def rehash_terms(new_cap : Int32) : Nil
        new_buckets = Array(Int32).new(new_cap, 0)
        bptr = new_buckets.to_unsafe
        hptr = @term_hashes.to_unsafe
        mask = new_cap - 1
        n = @terms.size
        i = 0
        while i < n
          slot = (hptr[i] & mask.to_u64).to_i32
          while bptr[slot] != 0
            slot = (slot + 1) & mask
          end
          bptr[slot] = i + 1
          i += 1
        end
        @term_buckets = new_buckets
        @term_mask = mask
      end

      @[AlwaysInline]
      private def hash_term_bytes(ptr : Pointer(UInt8), len : Int32) : UInt64
        h = 0xcbf29ce484222325_u64 ^ len.to_u64
        i = 0
        while i + 8 <= len
          w = (ptr + i).as(Pointer(UInt64)).value
          h = (h ^ w) &* 0xbf58476d1ce4e5b9_u64
          h ^= h >> 31
          i += 8
        end
        while i < len
          h = (h ^ ptr[i].to_u64) &* 0x100000001b3_u64
          i += 1
        end
        h ^= h >> 33
        h &*= 0xff51afd7ed558ccd_u64
        h ^= h >> 33
        h
      end

      @[AlwaysInline]
      private def compute_idf(n : Int64, df : Int64) : Float64
        Math.log(1.0 + (n - df + 0.5) / (df + 0.5))
      end

      # Returns true if `a` is WORSE than `b` (min-heap puts worst element at index 0).
      # Ranking order: higher score is better; on tie, smaller doc_id is better.
      @[AlwaysInline]
      private def worse_hit?(a : {Int64, Float64}, b : {Int64, Float64}) : Bool
        a[1] < b[1] || (a[1] == b[1] && a[0] > b[0])
      end

      @[AlwaysInline]
      private def top_k_push(
        heap : Array({Int64, Float64}),
        limit : Int32,
        doc_id : Int64,
        score : Float64,
        min_score : Float64,
      ) : Float64
        if heap.size < limit
          item = {doc_id, score}
          heap << item
          ptr = heap.to_unsafe
          idx = heap.size - 1
          while idx > 0
            parent = (idx - 1) >> 1
            p_item = ptr[parent]
            if worse_hit?(item, p_item)
              ptr[idx] = p_item
              idx = parent
            else
              break
            end
          end
          ptr[idx] = item
          return heap.size == limit ? ptr[0][1] : min_score
        end

        return min_score if score < min_score
        ptr = heap.to_unsafe
        top = ptr[0]
        item = {doc_id, score}
        return min_score unless worse_hit?(top, item)

        # Replace worst element at root and sift down
        n = heap.size
        idx = 0
        half = n >> 1
        while idx < half
          left = (idx << 1) + 1
          right = left + 1
          worst = left
          worst_item = ptr[left]
          if right < n
            r_item = ptr[right]
            if worse_hit?(r_item, worst_item)
              worst = right
              worst_item = r_item
            end
          end
          if worse_hit?(worst_item, item)
            ptr[idx] = worst_item
            idx = worst
          else
            break
          end
        end
        ptr[idx] = item
        ptr[0][1]
      end

      private def top_k_finish(heap : Array({Int64, Float64})) : Array({Int64, Float64})
        n = heap.size
        return [] of {Int64, Float64} if n == 0
        out = Array({Int64, Float64}).new(n) { |i| heap.to_unsafe[i] }
        out.sort! do |a, b|
          cmp = b[1] <=> a[1]
          cmp != 0 ? cmp : (a[0] <=> b[0])
        end
        out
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
