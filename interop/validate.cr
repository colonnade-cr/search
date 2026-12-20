require "file_utils"
require "../src/querious-search"

# ==============================================================================
# Standalone Naive Linear-Scan & Okapi BM25 Oracle Validator for querious-search
#
# Validates:
# 1. Tokenization & stemming edge cases (Unicode, accents/case folding,
#    punctuation, hyphenated terms, numbers, empty strings, stop words + gap
#    preservation, long >256B tokens, ASCII fast-path vs Unicode parity).
# 2. Independent naive linear-scan evaluator & exact Okapi BM25 reference oracle
#    compared against InvertedIndex (WAND & exhaustive), InvertedIndexSegment
#    (to_segment, .build, ::Builder), and multi-segment CorpusStats.merge over a
#    320-doc 4-segment corpus with deletes, updates, compact!, and merges.
# 3. 140+ fuzzed queries covering all supported QueryParser syntax (single terms,
#    AND/OR/NOT/+/-, pure negation, exact & sloppy phrases, prefix, wildcard,
#    fuzzy ~1/~2, grouped parentheses, boosts, stored fields) asserting ZERO
#    false positives, ZERO false negatives, and exact BM25 score/ranking match.
# 4. Binary segment persistence round-trip (IO::Memory + disk .fts file, v2
#    custom stopwords, extreme Int64 IDs, CRC32 tamper detection).
# 5. Concurrent multi-fiber read/write stress (ExecutionContext::Parallel) +
#    SQL FTS UDFs & FullTextSearchTable verified with 0 leaked MemoryPool bytes.
# ==============================================================================

module SearchOracleValidator
  class ValidationError < Exception
  end

  @@checks_passed = 0

  def self.checks_passed : Int32
    @@checks_passed
  end

  def self.assert_true(cond : Bool, msg : String) : Nil
    raise ValidationError.new("ASSERT FAILED: #{msg}") unless cond
    @@checks_passed += 1
  end

  def self.assert_eq(actual, expected, msg : String) : Nil
    unless actual == expected
      raise ValidationError.new("ASSERT EQ FAILED (#{msg}): expected #{expected.inspect}, got #{actual.inspect}")
    end
    @@checks_passed += 1
  end

  def self.assert_close(actual : Float64, expected : Float64, tol : Float64, msg : String) : Nil
    diff = (actual - expected).abs
    if actual.nan? || expected.nan? || diff > tol
      raise ValidationError.new(
        "ASSERT CLOSE FAILED (#{msg}): expected #{expected} +/- #{tol}, got #{actual} (diff=#{diff})"
      )
    end
    @@checks_passed += 1
  end

  def self.assert_raises(ex_class : T.class, msg : String, &) : Nil forall T
    raised = false
    begin
      yield
    rescue ex : T
      raised = true
    end
    raise ValidationError.new("ASSERT RAISES FAILED (#{msg}): expected #{T} to be raised") unless raised
    @@checks_passed += 1
  end

  # --------------------------------------------------------------------------
  # Independent Naive Reference Corpus & Okapi BM25 Oracle
  # --------------------------------------------------------------------------

  class NaiveCorpusOracle
    struct DocData
      getter text : String
      getter length : Int32
      getter tfs : Hash(String, Int32)
      getter positions : Hash(String, Array(Int32))

      def initialize(@text, @length, @tfs, @positions)
      end
    end

    getter analyzer : Querious::Search::Analyzer
    getter k1 : Float64
    getter b : Float64
    getter docs : Hash(Int64, DocData)
    getter stored : Hash(Int64, Hash(String, String))

    def initialize(
      @analyzer : Querious::Search::Analyzer = Querious::Search::Analyzer.new,
      @k1 : Float64 = 1.2,
      @b : Float64 = 0.75,
    )
      @docs = {} of Int64 => DocData
      @stored = {} of Int64 => Hash(String, String)
    end

    def add(doc_id : Int64, text : String, fields : Hash(String, String)? = nil) : Nil
      toks = @analyzer.tokenize_with_positions(text)
      tfs = {} of String => Int32
      positions = {} of String => Array(Int32)
      toks.each do |term, pos|
        tfs[term] = (tfs[term]? || 0) + 1
        list = positions[term]?
        if list
          list << pos
        else
          positions[term] = [pos]
        end
      end
      @docs[doc_id] = DocData.new(text, toks.size, tfs, positions)
      if f = fields
        @stored[doc_id] = f.dup
      else
        @stored.delete(doc_id)
      end
    end

    def delete(doc_id : Int64) : Bool
      @stored.delete(doc_id)
      !@docs.delete(doc_id).nil?
    end

    def doc_count : Int64
      @docs.size.to_i64
    end

    def avgdl : Float64
      return 0.0 if @docs.empty?
      total = 0_i64
      @docs.each_value { |d| total += d.length.to_i64 }
      total.to_f64 / @docs.size.to_f64
    end

    def df_map : Hash(String, Int64)
      df = {} of String => Int64
      @docs.each_value do |d|
        d.tfs.each_key do |term|
          df[term] = (df[term]? || 0_i64) + 1_i64
        end
      end
      df
    end

    def idf(term : String, df_table : Hash(String, Int64), n : Int64) : Float64
      df = df_table[term]? || 0_i64
      Math.log(1.0 + (n - df + 0.5) / (df + 0.5))
    end

    def bm25_term_score(tf : Int32, dl : Int32, avg : Float64, term_idf : Float64) : Float64
      dl_norm = avg > 0.0 ? (1.0 - @b + @b * (dl.to_f64 / avg)) : 1.0
      term_idf * (tf.to_f64 * (@k1 + 1.0)) / (tf.to_f64 + @k1 * dl_norm)
    end

    def rank_scores(scores : Hash(Int64, Float64), limit : Int32) : Array({Int64, Float64})
      return [] of {Int64, Float64} if limit <= 0 || scores.empty?
      arr = scores.to_a
      arr.sort! do |a, b|
        cmp = b[1] <=> a[1]
        cmp != 0 ? cmp : (a[0] <=> b[0])
      end
      arr.size > limit ? arr[0, limit] : arr
    end

    # Naive linear-scan standard search (OR / match_all AND)
    def search(query : String, limit : Int32 = 10, match_all : Bool = false) : Array({Int64, Float64})
      return [] of {Int64, Float64} if limit <= 0 || @docs.empty?
      q_terms = @analyzer.tokenize(query).uniq
      return [] of {Int64, Float64} if q_terms.empty?

      n = doc_count
      avg = avgdl
      dfs = df_map
      scores = {} of Int64 => Float64

      @docs.each do |did, doc|
        if match_all
          next unless q_terms.all? { |t| doc.tfs.has_key?(t) }
        else
          next unless q_terms.any? { |t| doc.tfs.has_key?(t) }
        end
        sc = 0.0
        q_terms.each do |t|
          if tf = doc.tfs[t]?
            sc += bm25_term_score(tf, doc.length, avg, idf(t, dfs, n))
          end
        end
        scores[did] = sc
      end
      rank_scores(scores, limit)
    end

    # Independent brute-force backtracking sloppy phrase matcher (completely separate
    # from Search.sloppy_phrase_match?): verifies existence of distinct positions p_0..p_{m-1}
    # with max_i(p_i - rel_i) - min_i(p_i - rel_i) <= slop.
    def self.naive_phrase_match?(pos_lists : Array(Array(Int32)), rel_offsets : Array(Int32), slop : Int32) : Bool
      m = pos_lists.size
      return true if m <= 1
      return false if pos_lists.any?(&.empty?)
      chosen = Array(Int32).new(m, 0)
      naive_phrase_dfs(0, pos_lists, rel_offsets, slop, chosen, Int32::MAX, Int32::MIN)
    end

    private def self.naive_phrase_dfs(
      idx : Int32,
      pos_lists : Array(Array(Int32)),
      rel_offsets : Array(Int32),
      slop : Int32,
      chosen : Array(Int32),
      min_s : Int32,
      max_s : Int32,
    ) : Bool
      return true if idx == pos_lists.size
      rel = rel_offsets[idx]
      pos_lists[idx].each do |p|
        # Distinctness check against earlier phrase slots
        dup = false
        idx.times do |j|
          if chosen[j] == p
            dup = true
            break
          end
        end
        next if dup
        s = p - rel
        nmin = s < min_s ? s : min_s
        nmax = s > max_s ? s : max_s
        next if idx > 0 && (nmax - nmin) > slop
        chosen[idx] = p
        return true if naive_phrase_dfs(idx + 1, pos_lists, rel_offsets, slop, chosen, nmin, nmax)
      end
      false
    end

    # Independent DP wildcard glob matcher (* and ?)
    def self.naive_wildcard_match?(pattern : String, text : String) : Bool
      pc = pattern.chars
      tc = text.chars
      m = pc.size
      n = tc.size
      dp = Array(Array(Bool)).new(m + 1) { Array(Bool).new(n + 1, false) }
      dp[0][0] = true
      (1..m).each do |i|
        dp[i][0] = dp[i - 1][0] if pc[i - 1] == '*'
      end
      (1..m).each do |i|
        (1..n).each do |j|
          if pc[i - 1] == '*'
            dp[i][j] = dp[i - 1][j] || dp[i][j - 1]
          elsif pc[i - 1] == '?' || pc[i - 1] == tc[j - 1]
            dp[i][j] = dp[i - 1][j - 1]
          end
        end
      end
      dp[m][n]
    end

    # Independent full-matrix OSA (Damerau-Levenshtein) edit distance
    def self.naive_osa_distance(a : String, b : String) : Int32
      ac = a.chars
      bc = b.chars
      m = ac.size
      n = bc.size
      d = Array(Array(Int32)).new(m + 1) { Array(Int32).new(n + 1, 0) }
      (0..m).each { |i| d[i][0] = i }
      (0..n).each { |j| d[0][j] = j }
      (1..m).each do |i|
        (1..n).each do |j|
          cost = ac[i - 1] == bc[j - 1] ? 0 : 1
          best = Math.min(d[i - 1][j] + 1, Math.min(d[i][j - 1] + 1, d[i - 1][j - 1] + cost))
          if i > 1 && j > 1 && ac[i - 1] == bc[j - 2] && ac[i - 2] == bc[j - 1]
            best = Math.min(best, d[i - 2][j - 2] + 1)
          end
          d[i][j] = best
        end
      end
      d[m][n]
    end

    def search_phrase(phrase : String, limit : Int32 = 10, slop : Int32 = 0) : Array({Int64, Float64})
      return [] of {Int64, Float64} if limit <= 0 || @docs.empty?
      ptoks = @analyzer.tokenize_with_positions(phrase)
      return [] of {Int64, Float64} if ptoks.empty?
      return search(ptoks[0][0], limit: limit, match_all: false) if ptoks.size == 1

      first_pos = ptoks[0][1]
      rel_offsets = ptoks.map { |_, pos| pos - first_pos }
      unique_terms = ptoks.map(&.[0]).uniq

      n = doc_count
      avg = avgdl
      dfs = df_map
      scores = {} of Int64 => Float64

      @docs.each do |did, doc|
        pos_lists = Array(Array(Int32)).new(ptoks.size)
        has_all = true
        ptoks.each do |term, _|
          if plist = doc.positions[term]?
            pos_lists << plist
          else
            has_all = false
            break
          end
        end
        next unless has_all
        next unless NaiveCorpusOracle.naive_phrase_match?(pos_lists, rel_offsets, slop)

        sc = 0.0
        unique_terms.each do |t|
          sc += bm25_term_score(doc.tfs[t], doc.length, avg, idf(t, dfs, n))
        end
        scores[did] = sc
      end
      rank_scores(scores, limit)
    end

    def search_prefix(prefix : String, limit : Int32 = 10) : Array({Int64, Float64})
      return [] of {Int64, Float64} if limit <= 0 || @docs.empty?
      prefs = @analyzer.normalize_prefixes(prefix).uniq
      return [] of {Int64, Float64} if prefs.empty?

      n = doc_count
      avg = avgdl
      dfs = df_map
      matched_terms = dfs.keys.select { |t| prefs.any? { |p| t.starts_with?(p) } }
      return [] of {Int64, Float64} if matched_terms.empty?

      scores = {} of Int64 => Float64
      @docs.each do |did, doc|
        sc = 0.0
        hit = false
        matched_terms.each do |t|
          if tf = doc.tfs[t]?
            hit = true
            sc += bm25_term_score(tf, doc.length, avg, idf(t, dfs, n))
          end
        end
        scores[did] = sc if hit
      end
      rank_scores(scores, limit)
    end

    # Evaluates any parsed Query AST across all docs with exact BM25 & boosts
    def evaluate_query(query : Querious::Search::Query) : Hash(Int64, Float64)
      dfs = df_map
      n = doc_count
      avg = avgdl
      eval_ast(query, dfs, n, avg)
    end

    def search_query(lucene_query : String, limit : Int32 = 10, default_occur : Querious::Search::Occur = Querious::Search::Occur::Should) : Array({Int64, Float64})
      return [] of {Int64, Float64} if limit <= 0 || @docs.empty?
      parsed = Querious::Search::QueryParser.parse(lucene_query, default_occur: default_occur)
      rank_scores(evaluate_query(parsed), limit)
    end

    private def eval_ast(
      query : Querious::Search::Query,
      dfs : Hash(String, Int64),
      n : Int64,
      avg : Float64,
    ) : Hash(Int64, Float64)
      raw = case query
            when Querious::Search::TermQuery
              q_terms = @analyzer.tokenize(query.term).uniq
              res = {} of Int64 => Float64
              unless q_terms.empty?
                @docs.each do |did, doc|
                  next unless q_terms.all? { |t| doc.tfs.has_key?(t) }
                  sc = 0.0
                  q_terms.each { |t| sc += bm25_term_score(doc.tfs[t], doc.length, avg, idf(t, dfs, n)) }
                  res[did] = sc
                end
              end
              res
            when Querious::Search::PhraseQuery
              hits = search_phrase(query.phrase, limit: @docs.size + 1, slop: query.slop)
              res = {} of Int64 => Float64
              hits.each { |did, sc| res[did] = sc }
              res
            when Querious::Search::PrefixQuery
              prefs = @analyzer.normalize_prefixes(query.prefix).uniq
              res = {} of Int64 => Float64
              unless prefs.empty?
                @docs.each do |did, doc|
                  sc = 0.0
                  hit = false
                  doc.tfs.each do |t, tf|
                    if prefs.any? { |p| t.starts_with?(p) }
                      hit = true
                      sc += bm25_term_score(tf, doc.length, avg, idf(t, dfs, n))
                    end
                  end
                  res[did] = sc if hit
                end
              end
              res
            when Querious::Search::WildcardQuery
              pat = query.pattern.downcase
              res = {} of Int64 => Float64
              unless pat.empty?
                @docs.each do |did, doc|
                  sc = 0.0
                  hit = false
                  doc.tfs.each do |t, tf|
                    if NaiveCorpusOracle.naive_wildcard_match?(pat, t)
                      hit = true
                      sc += bm25_term_score(tf, doc.length, avg, idf(t, dfs, n))
                    end
                  end
                  res[did] = sc if hit
                end
              end
              res
            when Querious::Search::FuzzyQuery
              analyzed = @analyzer.tokenize(query.term)
              target = analyzed.first? || query.term.downcase
              raw_target = query.term.downcase
              max_d = query.max_edit_distance
              res = {} of Int64 => Float64
              unless target.empty?
                @docs.each do |did, doc|
                  sc = 0.0
                  hit = false
                  doc.tfs.each do |t, tf|
                    d = NaiveCorpusOracle.naive_osa_distance(target, t)
                    if d > max_d && raw_target != target
                      d = NaiveCorpusOracle.naive_osa_distance(raw_target, t)
                    end
                    next if d > max_d
                    hit = true
                    fuzz_factor = 1.0 - (d.to_f64 / (max_d + 1).to_f64)
                    sc += bm25_term_score(tf, doc.length, avg, idf(t, dfs, n)) * fuzz_factor
                  end
                  res[did] = sc if hit
                end
              end
              res
            when Querious::Search::BooleanQuery
              musts = [] of Querious::Search::Query
              shoulds = [] of Querious::Search::Query
              must_nots = [] of Querious::Search::Query
              query.clauses.each do |c|
                case c.occur
                when .must?     then musts << c.query
                when .should?   then shoulds << c.query
                when .must_not? then must_nots << c.query
                end
              end

              acc = if !musts.empty?
                      cur = eval_ast(musts[0], dfs, n, avg)
                      (1...musts.size).each do |i|
                        nxt = eval_ast(musts[i], dfs, n, avg)
                        inter = {} of Int64 => Float64
                        cur.each do |did, sc|
                          if sc2 = nxt[did]?
                            inter[did] = sc + sc2
                          end
                        end
                        cur = inter
                      end
                      shoulds.each do |sq|
                        s_map = eval_ast(sq, dfs, n, avg)
                        s_map.each { |did, sc| cur[did] += sc if cur.has_key?(did) }
                      end
                      cur
                    elsif !shoulds.empty?
                      uni = {} of Int64 => Float64
                      shoulds.each do |sq|
                        s_map = eval_ast(sq, dfs, n, avg)
                        s_map.each { |did, sc| uni[did] = (uni[did]? || 0.0) + sc }
                      end
                      uni
                    elsif !must_nots.empty?
                      all_live = {} of Int64 => Float64
                      @docs.each_key { |did| all_live[did] = 1.0 }
                      all_live
                    else
                      {} of Int64 => Float64
                    end

              must_nots.each do |mnq|
                excl = eval_ast(mnq, dfs, n, avg)
                excl.each_key { |did| acc.delete(did) }
              end
              acc
            else
              {} of Int64 => Float64
            end

      if query.boost != 1.0 && !raw.empty?
        raw.transform_values! { |v| v * query.boost }
      end
      raw
    end
  end

  def self.assert_hits_match(
    actual : Array({Int64, Float64}),
    expected : Array({Int64, Float64}),
    tol : Float64,
    label : String,
  ) : Nil
    assert_eq(actual.size, expected.size, "#{label}: hit count (actual IDs=#{actual.map(&.[0])}, expected IDs=#{expected.map(&.[0])})")
    # Check exact doc ID set (zero false positives, zero false negatives) when limit covers all hits,
    # and exact top-K ordering + scores (within floating-point tie tolerance).
    actual.each_with_index do |(aid, asc), i|
      eid, esc = expected[i]
      assert_close(asc, esc, tol, "#{label}: score at rank #{i} (actual id=#{aid}, expected id=#{eid})")
      if (asc - esc).abs <= tol && aid != eid
        # Only allow swapped order if expected has an exact score tie at this rank!
        tied = expected.any? { |tid, tsc| tid == aid && (tsc - esc).abs <= tol }
        assert_true(tied, "#{label}: id mismatch at rank #{i}: expected #{eid} (score=#{esc}), got #{aid} (score=#{asc})")
      else
        assert_eq(aid, eid, "#{label}: id at rank #{i}")
      end
    end
  end

  # --------------------------------------------------------------------------
  # Section 1: Tokenization & Stemming Edge Cases
  # --------------------------------------------------------------------------

  def self.validate_tokenization_edge_cases : Nil
    puts "[1/5] Validating tokenization, stemming, Unicode, stop words, and long-token edge cases..."

    no_stop_no_stem = Querious::Search::Analyzer.new(remove_stopwords: false, stem: false)
    default_an = Querious::Search::Analyzer.new(remove_stopwords: true, stem: true)
    custom_sw_an = Querious::Search::Analyzer.new(
      remove_stopwords: true,
      stem: false,
      stopwords: Set{"alpha", "beta", "the"},
      min_token_length: 2,
    )

    # Unicode case folding & accents (Latin, Greek, Cyrillic, CJK)
    assert_eq(
      no_stop_no_stem.tokenize("Café ÜBER NAÏVE Ελληνικά Москва 東京 Ωmega"),
      ["café", "über", "naïve", "ελληνικά", "москва", "東京", "ωmega"],
      "Unicode case folding & splitting",
    )

    # Punctuation, hyphenated terms, underscores, apostrophes, numbers
    assert_eq(
      no_stop_no_stem.tokenize("zero-copy real-time end-to-end foo_bar_2026 don't engine's v2.1-beta 007 sha256!"),
      ["zero", "copy", "real", "time", "end", "to", "end", "foo", "bar", "2026", "don", "t", "engine", "s", "v2", "1", "beta", "007", "sha256"],
      "punctuation, hyphens, underscores, apostrophes, numbers",
    )

    # Empty, whitespace-only, punctuation-only, stop-word-only strings
    ["", "   \t\n\r  ", "---!!!...,,,:::", "the and of in to for is with"].each do |s|
      assert_eq(default_an.tokenize(s), [] of String, "empty/stopwords-only tokenize(#{s.inspect})")
      assert_eq(default_an.tokenize_with_positions(s), [] of {String, Int32}, "empty/stopwords-only positions(#{s.inspect})")
    end

    # Position gap preservation across removed stop words
    assert_eq(
      default_an.tokenize_with_positions("The quick brown fox in the forest"),
      [{"quick", 1}, {"brown", 2}, {"fox", 3}, {"forest", 6}],
      "stopword position gap preservation",
    )

    # Custom stopwords & min_token_length
    assert_eq(
      custom_sw_an.tokenize("a I alpha beta the crystal x 42"),
      ["crystal", "42"],
      "custom stopwords + min_token_length=2",
    )

    # Long tokens (>256 bytes) exercising heap buffer growth in both ASCII & Unicode paths
    long_ascii = ("a" * 340) + "running"
    long_ascii_toks = default_an.tokenize(long_ascii)
    assert_eq(long_ascii_toks.size, 1, "long ASCII token emitted")
    assert_true(long_ascii_toks[0].bytesize > 340, "long ASCII token preserved")

    long_unicode = "café" + ("é" * 160)
    long_uni_toks = no_stop_no_stem.tokenize(long_unicode)
    assert_eq(long_uni_toks, [long_unicode], "long Unicode token preserved")

    # Verify String vs Bytes overload parity and InvertedIndex raw-cache parity on long + mixed tokens
    samples = [
      "Running streaming queries against indexed databases 2026!",
      "Café-ÜBER zero-copy engine's V1_2026 " + long_ascii,
      "happy happiness happily nationalization organization",
      long_ascii + " " + long_ascii + " classes boxes watches ponies",
    ]
    samples.each_with_index do |txt, idx|
      from_str = [] of {String, Int32}
      default_an.each_analyzed_term_bytes(txt) { |b, pos| from_str << {String.new(b), pos} }
      from_bytes = [] of {String, Int32}
      default_an.each_analyzed_term_bytes(txt.to_slice) { |b, pos| from_bytes << {String.new(b), pos} }
      assert_eq(from_bytes, from_str, "String vs Bytes analyzer parity sample #{idx}")

      # Check InvertedIndex indexes the exact same terms/positions/doc_length
      tmp_idx = Querious::Search::InvertedIndex.new(analyzer: default_an)
      tmp_idx.add_document(1_i64, txt)
      assert_eq(tmp_idx.doc_length(1_i64), from_str.size, "InvertedIndex doc_length parity sample #{idx}")
      expected_pos = {} of String => Array(Int32)
      from_str.each { |t, p| (expected_pos[t] ||= [] of Int32) << p }
      expected_pos.each do |term, pos_list|
        posting = tmp_idx.postings_for(term).try(&.[1_i64]?)
        assert_true(!posting.nil?, "InvertedIndex missing term #{term.inspect} in sample #{idx}")
        assert_eq(posting.not_nil!.tf, pos_list.size, "InvertedIndex tf parity #{term.inspect}")
        assert_eq(posting.not_nil!.positions, pos_list, "InvertedIndex positions parity #{term.inspect}")
      end
    end
  end

  # --------------------------------------------------------------------------
  # Deterministic Multi-Segment Corpus Generator
  # --------------------------------------------------------------------------

  VOCAB = [
    "crystal", "rust", "streaming", "columnar", "parquet", "vortex", "engine",
    "query", "queries", "queried", "vector", "vectors", "search", "searching",
    "index", "indexed", "indexing", "cache", "cached", "storage", "database",
    "databases", "analytics", "pipeline", "pipelines", "distributed", "memory",
    "compression", "partition", "segment", "segments", "snapshot", "compaction",
    "zero-copy", "real-time", "café", "über", "naïve", "v2026", "42",
  ]

  STOP_FILLER = ["the", "in", "of", "for", "with", "and", "to", "a", "on", "by"]

  def self.generate_doc(rng : Random::PCG32) : String
    len = 8 + rng.rand(24)
    words = Array(String).new(len)
    len.times do
      if rng.next_float < 0.25
        words << STOP_FILLER[rng.rand(STOP_FILLER.size)]
      else
        w = VOCAB[rng.rand(VOCAB.size)]
        # Mix casing randomly to exercise case-folding
        words << (rng.next_float < 0.15 ? w.upcase : (rng.next_float < 0.15 ? w.capitalize : w))
      end
    end
    # Sprinkle occasional punctuation / hyphens
    String.build do |io|
      words.each_with_index do |w, i|
        if i > 0
          sep = case rng.rand(20)
                when 0 then ", "
                when 1 then ". "
                when 2 then " - "
                else        " "
                end
          io << sep
        end
        io << w
      end
    end
  end

  # --------------------------------------------------------------------------
  # Section 2 & 3: Multi-Segment Corpus, Deletes/Updates/Compaction/Merge,
  #                BM25 Ranking Accuracy & 140+ Fuzzed Queries
  # --------------------------------------------------------------------------

  def self.validate_corpus_and_fuzzed_queries : Nil
    puts "[2/5] Validating multi-segment corpus (320 docs, 4 segments, deletes/updates/compact/merge)..."
    rng = Random::PCG32.new(424242_u64)

    num_segments = 4
    docs_per_seg = 80
    total_docs = num_segments * docs_per_seg

    oracle = NaiveCorpusOracle.new
    unified = Querious::Search::InvertedIndex.new
    seg_indexes = Array(Querious::Search::InvertedIndex).new(num_segments) { Querious::Search::InvertedIndex.new }
    doc_to_seg = {} of Int64 => Int32

    # Insert 320 docs across 4 segments (non-contiguous IDs to test delta encoding & doc_id tie-breaks)
    total_docs.times do |i|
      did = (i * 3 + 10).to_i64
      seg_idx = i // docs_per_seg
      txt = generate_doc(rng)
      fields = {"seg" => "seg_#{seg_idx}", "tag" => "tag_#{i % 7}"}

      oracle.add(did, txt, fields: fields)
      unified.add_document(did, txt, fields: fields)
      seg_indexes[seg_idx].add_document(did, txt, fields: fields)
      doc_to_seg[did] = seg_idx
    end

    assert_eq(unified.doc_count, total_docs.to_i64, "initial doc_count")
    assert_close(unified.avg_doc_length, oracle.avgdl, 1e-12, "initial avgdl")

    # Delete 64 docs across all 4 segments
    deleted_ids = [] of Int64
    64.times do |i|
      did = (i * 15 + 10).to_i64
      deleted_ids << did
      seg_idx = doc_to_seg[did]
      assert_true(oracle.delete(did), "oracle delete #{did}")
      assert_true(unified.delete_document(did), "unified delete #{did}")
      assert_true(seg_indexes[seg_idx].delete_document(did), "seg delete #{did}")
      assert_true(!unified.delete_document(did), "double delete returns false")
    end

    # Update 48 surviving docs across all 4 segments
    updated_count = 0
    total_docs.times do |i|
      break if updated_count >= 48
      did = (i * 3 + 10).to_i64
      next unless oracle.docs.has_key?(did)
      next unless i % 5 == 1
      new_txt = generate_doc(rng)
      new_fields = {"seg" => "seg_#{doc_to_seg[did]}", "tag" => "updated_#{updated_count}"}
      oracle.add(did, new_txt, fields: new_fields)
      unified.update_document(did, new_txt, fields: new_fields)
      seg_indexes[doc_to_seg[did]].update_document(did, new_txt, fields: new_fields)
      updated_count += 1
    end

    assert_eq(unified.doc_count, oracle.doc_count, "post-delete/update doc_count")
    assert_close(unified.avg_doc_length, oracle.avgdl, 1e-12, "post-delete/update avgdl")

    # Verify stored fields after deletes/updates
    deleted_ids.each do |did|
      assert_true(unified.stored_fields(did).nil?, "deleted doc #{did} has no stored fields")
    end
    oracle.stored.each do |did, f|
      assert_eq(unified.stored_fields(did), f, "stored fields match for doc #{did}")
    end

    # Freeze each of the 4 segment indexes into immutable InvertedIndexSegments
    # and merge global CorpusStats across segments
    segments = seg_indexes.map(&.to_segment(include_positions: true))
    merged_stats = Querious::Search::CorpusStats.merge(segments.map(&.corpus_stats))
    assert_eq(merged_stats.doc_count, oracle.doc_count, "merged CorpusStats doc_count")
    assert_close(merged_stats.avgdl, oracle.avgdl, 1e-12, "merged CorpusStats avgdl")

    # Verify InvertedIndexSegment::Builder produces identical search results to to_segment
    builder = Querious::Search::InvertedIndexSegment::Builder.new
    oracle.docs.keys.sort!.each do |did|
      builder.add_bytes(did, oracle.docs[did].text.to_slice)
    end
    merged_seg_from_builder = builder.finish
    merged_seg_from_build = Querious::Search::InvertedIndexSegment.build(
      oracle.docs.map { |did, d| {did, d.text} }
    )
    assert_eq(merged_seg_from_builder.to_bytes, merged_seg_from_build.to_bytes, "Builder vs .build byte-identical segment")

    # Helper to run multi-segment federated search with global CorpusStats
    run_federated = ->(q : String, lim : Int32, match_all : Bool) {
      all_hits = [] of {Int64, Float64}
      segments.each do |seg|
        all_hits.concat(seg.search(q, limit: lim, match_all: match_all, corpus_stats: merged_stats))
      end
      all_hits.sort! do |a, b|
        cmp = b[1] <=> a[1]
        cmp != 0 ? cmp : (a[0] <=> b[0])
      end
      all_hits.size > lim ? all_hits[0, lim] : all_hits
    }

    # Verify WAND == Exhaustive == Multi-Segment Federated == Merged Segment == Naive Oracle (PRE-compact!)
    bm25_queries = [
      "crystal",
      "streaming crystal",
      "crystal streaming engine",
      "parquet vortex columnar cache",
      "café über naïve",
      "zero-copy real-time pipeline",
      "database indexing analytics memory",
      "distributed snapshot compaction v2026",
      "nonexistent_token_xyz crystal",
      "the and of",
    ]

    bm25_queries.each do |q|
      [1, 5, 10, 25, 400].each do |lim|
        [false, true].each do |match_all|
          exp = oracle.search(q, limit: lim, match_all: match_all)
          got_wand = unified.search(q, limit: lim, match_all: match_all, wand: true)
          got_exh = unified.search(q, limit: lim, match_all: match_all, wand: false)
          got_fed = run_federated.call(q, lim, match_all)
          got_mseg = merged_seg_from_builder.search(q, limit: lim, match_all: match_all)

          assert_hits_match(got_wand, exp, 1e-9, "pre-compact WAND q=#{q.inspect} lim=#{lim} all=#{match_all}")
          assert_hits_match(got_exh, exp, 1e-9, "pre-compact EXH q=#{q.inspect} lim=#{lim} all=#{match_all}")
          assert_hits_match(got_fed, exp, 1e-9, "federated 4-seg q=#{q.inspect} lim=#{lim} all=#{match_all}")
          assert_hits_match(got_mseg, exp, 1e-9, "merged-seg q=#{q.inspect} lim=#{lim} all=#{match_all}")
        end
      end
    end

    # Compact unified index & segment indexes, then verify exact BM25 parity AFTER compaction!
    unified.compact!
    seg_indexes.each(&.compact!)
    assert_eq(unified.doc_count, oracle.doc_count, "post-compact doc_count")
    assert_close(unified.avg_doc_length, oracle.avgdl, 1e-12, "post-compact avgdl")
    compacted_seg = unified.to_segment
    assert_eq(compacted_seg.to_bytes, merged_seg_from_builder.to_bytes, "compacted to_segment == Builder byte-identical")

    bm25_queries.each do |q|
      [5, 15, 400].each do |lim|
        exp = oracle.search(q, limit: lim, match_all: false)
        assert_hits_match(unified.search(q, limit: lim, wand: true), exp, 1e-9, "post-compact WAND q=#{q.inspect}")
        assert_hits_match(unified.search(q, limit: lim, wand: false), exp, 1e-9, "post-compact EXH q=#{q.inspect}")
      end
    end

    # Verify custom BM25 parameters (k1: 1.5, b: 0.6) against oracle
    custom_oracle = NaiveCorpusOracle.new(k1: 1.5, b: 0.6)
    custom_idx = Querious::Search::InvertedIndex.new(k1: 1.5, b: 0.6)
    oracle.docs.each do |did, d|
      custom_oracle.add(did, d.text)
      custom_idx.add_document(did, d.text)
    end
    ["crystal streaming", "parquet engine cache", "distributed vector search"].each do |q|
      exp = custom_oracle.search(q, limit: 20)
      assert_hits_match(custom_idx.search(q, limit: 20, wand: true), exp, 1e-9, "custom k1=1.5/b=0.6 WAND q=#{q.inspect}")
      assert_hits_match(custom_idx.search(q, limit: 20, wand: false), exp, 1e-9, "custom k1=1.5/b=0.6 EXH q=#{q.inspect}")
    end

    # ------------------------------------------------------------------------
    # Section 3: 140+ Fuzzed Queries Covering All Supported QueryParser Syntax
    #            Assert ZERO false positives, ZERO false negatives, exact BM25!
    # ------------------------------------------------------------------------
    puts "[3/5] Validating 140+ fuzzed queries (boolean, phrase/slop, prefix, wildcard, fuzzy, groups, boosts)..."
    fuzz_rng = Random::PCG32.new(987654_u64)
    query_terms = [
      "crystal", "rust", "streaming", "columnar", "parquet", "vortex", "engine",
      "query", "vector", "search", "index", "cache", "storage", "database",
      "analytics", "pipeline", "distributed", "memory", "compression", "café",
      "über", "zero-copy", "v2026", "42",
    ]
    pick_term = -> { query_terms[fuzz_rng.rand(query_terms.size)] }

    fuzzed_queries = [] of String

    # Single terms & boosts (15)
    15.times do |i|
      t = pick_term.call
      fuzzed_queries << (i % 3 == 0 ? "#{t}^#{(1.5 + (i % 4) * 0.5).round(1)}" : t)
    end

    # Boolean AND / OR / NOT / + / - / pure negation (35)
    10.times { fuzzed_queries << "#{pick_term.call} AND #{pick_term.call}" }
    10.times { fuzzed_queries << "#{pick_term.call} OR #{pick_term.call} OR #{pick_term.call}" }
    5.times { fuzzed_queries << "#{pick_term.call} AND NOT #{pick_term.call}" }
    5.times { fuzzed_queries << "+#{pick_term.call} #{pick_term.call} -#{pick_term.call}" }
    5.times { fuzzed_queries << "NOT #{pick_term.call}" }

    # Grouped parentheses & nested boolean + group boosts (20)
    10.times do
      fuzzed_queries << "(#{pick_term.call} OR #{pick_term.call}) AND #{pick_term.call}"
    end
    10.times do
      fuzzed_queries << "((#{pick_term.call} OR #{pick_term.call})^2.0 AND (#{pick_term.call} OR -#{pick_term.call})) -#{pick_term.call}"
    end

    # Exact & sloppy phrases (including stop-word gap phrases and repeated-word phrases) (25)
    10.times { fuzzed_queries << %("#{pick_term.call} #{pick_term.call}") }
    10.times { fuzzed_queries << %("#{pick_term.call} #{pick_term.call}"~#{1 + fuzz_rng.rand(3)}) }
    fuzzed_queries << %("crystal in streaming"~2)
    fuzzed_queries << %("streaming engine"~1^2.5 OR "parquet cache")
    fuzzed_queries << %("crystal crystal"~2)
    fuzzed_queries << %("the engine" AND -python)
    fuzzed_queries << %("zero-copy real-time"~1)

    # Prefix queries (15)
    ["crys*", "str*", "par*", "datab*", "ind*", "vec*", "comp*", "dist*", "seg*", "caf*", "20*", "v2*", "zzz*", "mem* AND str*", "(par* OR vor*) -rust"].each do |pq|
      fuzzed_queries << pq
    end

    # Wildcard queries (15)
    ["c?yst*l", "*tream*", "p?rqu*", "*stor*", "??dex", "v*r", "*2026", "ca?h*", "m*m*r*", "r?st AND *eng*", "(*pip* OR *anal*) -cache", "???*", "*z*z*", "d?tab*", "c*l*mn*"].each do |wq|
      fuzzed_queries << wq
    end

    # Fuzzy queries (~, ~1, ~2 including transpositions, typos, insertions, deletions) (15)
    ["crytsal~1", "ruts~1", "streming~1", "parqeut~1", "engnie~1", "vectro~1", "cahce~1", "strage~1", "pythxx~2", "crysta~", "datbas~2", "crytsal~1 AND streaming", "(ruts~1 OR crytsal~1) -parquet", "vortx~1^3.0 OR engine", "nonmatchzzz~2"].each do |fq|
      fuzzed_queries << fq
    end

    # Mixed / colon-prefixed token edge cases (5)
    ["title:crystal", "seg:streaming AND cache", "body:parquet OR rust", "empty_match_zzzz", "+#{pick_term.call} +#{pick_term.call} -#{pick_term.call}"].each do |mq|
      fuzzed_queries << mq
    end

    all_limit = total_docs + 10
    total_checked_queries = 0

    fuzzed_queries.each_with_index do |qstr, qi|
      exp = oracle.search_query(qstr, limit: all_limit)
      got = unified.search_query(qstr, limit: all_limit)

      # ZERO false positives & ZERO false negatives!
      exp_set = exp.map(&.[0]).to_set
      got_set = got.map(&.[0]).to_set
      fp = got_set - exp_set
      fn = exp_set - got_set
      assert_true(fp.empty? && fn.empty?, "query[#{qi}] #{qstr.inspect}: FP=#{fp.to_a} FN=#{fn.to_a}")

      # Exact BM25 scores & top-K ranking order
      assert_hits_match(got, exp, 1e-5, "fuzzed query[#{qi}] #{qstr.inspect}")

      # Also verify top-5 truncation matches oracle top-5
      got_top5 = unified.search_query(qstr, limit: 5)
      exp_top5 = oracle.search_query(qstr, limit: 5)
      assert_hits_match(got_top5, exp_top5, 1e-5, "fuzzed query[#{qi}] top-5 #{qstr.inspect}")

      # Verify Query#matches_text? agrees with oracle on a sampled subset of documents
      parsed = Querious::Search::QueryParser.parse(qstr)
      checked_docs = 0
      oracle.docs.each do |did, doc|
        break if checked_docs >= 40
        m = parsed.matches_text?(doc.text, oracle.analyzer)
        assert_eq(m, exp_set.includes?(did), "matches_text? parity q=#{qstr.inspect} doc=#{did}")
        checked_docs += 1
      end
      total_checked_queries += 1
    end

    # Also verify direct search_phrase (exact & sloppy) and search_prefix on both InvertedIndex and InvertedIndexSegment
    [
      {"crystal streaming", 0},
      {"crystal streaming", 1},
      {"crystal streaming", 2},
      {"streaming engine", 2},
      {"zero-copy real-time", 1},
      {"parquet in cache", 0},
      {"parquet in cache", 2},
    ].each do |phrase, slop|
      exp = oracle.search_phrase(phrase, limit: all_limit, slop: slop)
      assert_hits_match(unified.search_phrase(phrase, limit: all_limit, slop: slop), exp, 1e-9, "InvertedIndex search_phrase #{phrase.inspect} slop=#{slop}")
      assert_hits_match(compacted_seg.search_phrase(phrase, limit: all_limit, slop: slop), exp, 1e-9, "Segment search_phrase #{phrase.inspect} slop=#{slop}")
    end

    ["crys", "str", "par", "datab", "caf", "v2", "nonexist"].each do |pref|
      exp = oracle.search_prefix(pref, limit: all_limit)
      assert_hits_match(unified.search_prefix(pref, limit: all_limit), exp, 1e-9, "InvertedIndex search_prefix #{pref.inspect}")
      assert_hits_match(compacted_seg.search_prefix(pref, limit: all_limit), exp, 1e-9, "Segment search_prefix #{pref.inspect}")
    end

    # Direct sloppy phrase corner case: repeated term colliding while another term has smaller shifted pos
    slop_idx = Querious::Search::InvertedIndex.new
    slop_oracle = NaiveCorpusOracle.new
    slop_idx.add_document(1_i64, "beta alpha alpha")
    slop_oracle.add(1_i64, "beta alpha alpha")
    slop_idx.add_document(2_i64, "alpha beta alpha")
    slop_oracle.add(2_i64, "alpha beta alpha")
    slop_idx.add_document(3_i64, "alpha alpha beta")
    slop_oracle.add(3_i64, "alpha alpha beta")
    slop_idx.add_document(4_i64, "beta alpha alpha alpha")
    slop_oracle.add(4_i64, "beta alpha alpha alpha")
    (0..4).each do |sl|
      exp_sl = slop_oracle.search_phrase("alpha alpha beta", limit: 10, slop: sl)
      assert_hits_match(slop_idx.search_phrase("alpha alpha beta", limit: 10, slop: sl), exp_sl, 1e-9, "sloppy repeated-term phrase slop=#{sl}")
      assert_hits_match(slop_idx.to_segment.search_phrase("alpha alpha beta", limit: 10, slop: sl), exp_sl, 1e-9, "segment sloppy repeated-term phrase slop=#{sl}")
      exp_sl3 = slop_oracle.search_phrase("alpha alpha alpha beta", limit: 10, slop: sl)
      assert_hits_match(slop_idx.search_phrase("alpha alpha alpha beta", limit: 10, slop: sl), exp_sl3, 1e-9, "sloppy 3x repeated-term phrase slop=#{sl}")
    end

    puts "    Verified #{total_checked_queries} fuzzed queries with 0 false positives, 0 false negatives, exact BM25 parity."
  end

  # --------------------------------------------------------------------------
  # Section 4: Segment Persistence Round-Trip (IO + Disk + Custom Stopwords + CRC32)
  # --------------------------------------------------------------------------

  def self.validate_persistence : Nil
    puts "[4/5] Validating InvertedIndexSegment persistence round-trip (IO + disk + CRC32)..."
    rng = Random::PCG32.new(5150_u64)
    idx = Querious::Search::InvertedIndex.new
    oracle = NaiveCorpusOracle.new
    150.times do |i|
      # Include negative & large Int64 doc_ids to exercise unsigned delta-varint encoding
      did = i == 0 ? Int64::MIN : (i == 149 ? Int64::MAX : (i.to_i64 * 1_000_000_007_i64 - 50_000_000_000_i64))
      txt = generate_doc(rng)
      idx.add_document(did, txt)
      oracle.add(did, txt)
    end
    # Delete some docs before freezing to segment
    idx.delete_document(Int64::MIN)
    oracle.delete(Int64::MIN)

    seg = idx.to_segment(include_positions: true)
    bytes1 = seg.to_bytes
    bytes2 = seg.to_bytes
    assert_eq(bytes1, bytes2, "deterministic segment serialization")

    tmp_dir = File.join(Dir.tempdir, "querious_search_interop_#{Process.pid}")
    Dir.mkdir_p(tmp_dir)
    begin
      # 4a. Disk file round-trip
      path = File.join(tmp_dir, "corpus.fts")
      File.open(path, "wb") { |f| seg.write_to(f) }
      restored = File.open(path, "rb") { |f| Querious::Search::InvertedIndexSegment.read_from(f) }

      assert_eq(restored.doc_count, seg.doc_count, "restored doc_count")
      assert_eq(restored.term_count, seg.term_count, "restored term_count")
      assert_eq(restored.has_positions?, true, "restored has_positions?")
      assert_eq(restored.to_bytes, bytes1, "re-serialized bytes identical")

      ["crystal streaming", "parquet columnar cache", "café über", "zero-copy"].each do |q|
        [false, true].each do |all|
          orig_hits = seg.search(q, limit: 20, match_all: all)
          rest_hits = restored.search(q, limit: 20, match_all: all)
          assert_eq(rest_hits.size, orig_hits.size, "persist search size #{q.inspect}")
          rest_hits.each_with_index do |(id, sc), r|
            oid, osc = orig_hits[r]
            assert_eq(id, oid, "persist bit-exact id #{q.inspect} r=#{r}")
            assert_eq(sc.unsafe_as(UInt64), osc.unsafe_as(UInt64), "persist bit-exact score #{q.inspect} r=#{r}")
          end
        end
      end

      assert_eq(restored.search_phrase("crystal streaming", limit: 20, slop: 2), seg.search_phrase("crystal streaming", limit: 20, slop: 2), "persist phrase parity")
      assert_eq(restored.search_prefix("crys", limit: 20), seg.search_prefix("crys", limit: 20), "persist prefix parity")

      # 4b. Custom stopwords v2 round-trip + without positions
      custom_an = Querious::Search::Analyzer.new(
        remove_stopwords: true,
        stem: false,
        stopwords: Set{"customstop", "skipme"},
        min_token_length: 2,
      )
      seg_custom = Querious::Search::InvertedIndexSegment.build([
        {10_i64, "the customstop crystal engine"},
        {20_i64, "the skipme rust engine"},
      ], analyzer: custom_an, include_positions: false)
      io = IO::Memory.new
      seg_custom.write_to(io)
      io.rewind
      rest_custom = Querious::Search::InvertedIndexSegment.read_from(io)
      assert_eq(rest_custom.has_positions?, false, "no-positions flag preserved")
      assert_eq(rest_custom.analyzer.stopwords, Set{"customstop", "skipme"}, "custom stopwords preserved")
      assert_eq(rest_custom.doc_ids_for("the"), [10_i64, 20_i64], "non-stopword 'the' indexed")
      assert_eq(rest_custom.doc_ids_for("customstop"), [] of Int64, "custom stopword filtered")

      # 4c. CRC32 corruption detection
      tampered = bytes1.dup
      tampered[tampered.size // 2] ^= 0xFF_u8
      assert_raises(Querious::Error, "segment CRC32 tamper detection") do
        Querious::Search::InvertedIndexSegment.from_bytes(tampered)
      end
    ensure
      FileUtils.rm_rf(tmp_dir)
    end
  end

  # --------------------------------------------------------------------------
  # Section 5: Concurrency Stress & SQL FTS + MemoryPool Zero-Leak Validation
  # --------------------------------------------------------------------------

  def self.validate_concurrency_and_sql : Nil
    puts "[5/5] Validating concurrent fiber stress and SQL FTS UDFs / FullTextSearchTable (0 leaks)..."
    rng = Random::PCG32.new(7777_u64)
    idx = Querious::Search::InvertedIndex.new
    oracle = NaiveCorpusOracle.new
    200.times do |i|
      txt = generate_doc(rng)
      idx.add_document(i.to_i64, txt)
      oracle.add(i.to_i64, txt)
    end
    seg = idx.to_segment

    queries = [
      "crystal streaming engine",
      "parquet columnar",
      "rust distributed cache",
      "café über naïve",
    ]
    lucene_queries = [
      "(crystal OR rust) AND streaming",
      "c?yst*l AND -parquet",
      "crytsal~1 OR vortex",
      %("crystal streaming"~2),
    ]

    base_idx = queries.map { |q| idx.search(q, limit: 15) }
    base_seg = queries.map { |q| seg.search(q, limit: 15) }
    base_luc = lucene_queries.map { |q| idx.search_query(q, limit: 15) }

    ctx = Fiber::ExecutionContext::Parallel.new("search-interop-stress", maximum: 4)

    # 5a. Parallel concurrent reads on InvertedIndex and InvertedIndexSegment
    read_ch = Channel(String?).new(8)
    8.times do |w|
      ctx.spawn do
        err : String? = nil
        begin
          10.times do
            queries.each_with_index do |q, qi|
              if idx.search(q, limit: 15) != base_idx[qi]
                err = "worker #{w} idx search mismatch q=#{q}"
                break
              end
              if seg.search(q, limit: 15) != base_seg[qi]
                err = "worker #{w} seg search mismatch q=#{q}"
                break
              end
            end
            break if err
            lucene_queries.each_with_index do |lq, lqi|
              if idx.search_query(lq, limit: 15) != base_luc[lqi]
                err = "worker #{w} lucene mismatch q=#{lq}"
                break
              end
            end
            break if err
          end
        rescue ex
          err = "worker #{w} exception: #{ex.message}"
        end
        read_ch.send(err)
      end
    end
    8.times do
      err = read_ch.receive
      assert_true(err.nil?, "parallel search read stress failed: #{err}")
    end

    # 5b. Mixed concurrent writers (add/update/delete) + concurrent readers on InvertedIndex
    mixed_ch = Channel(String?).new(6)
    4.times do |r|
      ctx.spawn do
        err : String? = nil
        begin
          30.times do |iter|
            res = idx.search(queries[(r + iter) % queries.size], limit: 10)
            prev = Float64::INFINITY
            res.each do |_, sc|
              if !sc.finite? || sc > prev + 1e-9
                err = "reader #{r} non-monotonic score #{sc} > #{prev}"
                break
              end
              prev = sc
            end
            break if err
            idx.search_query(lucene_queries[(r + iter) % lucene_queries.size], limit: 10)
          end
        rescue ex
          err = "reader #{r} exception: #{ex.message}"
        end
        mixed_ch.send(err)
      end
    end

    2.times do |w|
      ctx.spawn do
        err : String? = nil
        begin
          base = (5000 + w * 1000).to_i64
          40.times do |i|
            did = base + i.to_i64
            idx.add_document(did, "worker#{w} crystal streaming parquet doc#{i}")
            idx.update_document(did, "worker#{w} crystal vortex updated#{i}") if i % 3 == 0
            idx.delete_document(did) if i % 4 == 0 # deletes 10 -> +30 net per writer
          end
        rescue ex
          err = "writer #{w} exception: #{ex.message}"
        end
        mixed_ch.send(err)
      end
    end
    6.times do
      err = mixed_ch.receive
      assert_true(err.nil?, "mixed search read/write stress failed: #{err}")
    end
    # 200 initial + 2 * (40 - 10) = 260 live docs
    assert_eq(idx.doc_count, 260_i64, "exact doc_count after concurrent writes")

    # 5c. SQL FTS UDFs (fts_match, fts_match_any, fts_query, bm25_score with global CorpusStats)
    #     and FullTextSearchTable joins with 0 leaked MemoryPool bytes
    pool = Querious::Columnar::MemoryPool.new
    begin
      stats = oracle.docs.size > 0 ? Querious::Search::CorpusStats.new(oracle.doc_count, oracle.avgdl, oracle.df_map) : nil
      session = Querious::Session.new(runtime_env: Querious::RuntimeEnv.new(memory_pool: pool))
      session.register_search_functions(corpus_stats: stats)

      schema = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64, nullable: false),
        Querious::Columnar::Field.new("body", Querious::Columnar::DataType.utf8_view, nullable: true),
      ])

      # Split 200 docs into 4 separate batches of 50 rows (+ 1 NULL row) to test multi-batch global BM25
      batches = [] of Querious::Columnar::RecordBatch
      4.times do |b_idx|
        ids_vals = Array(Int64).new(50) { |j| (b_idx * 50 + j).to_i64 }
        body_vals = Array(String?).new(50) { |j| oracle.docs[(b_idx * 50 + j).to_i64].text }
        if b_idx == 3
          ids_vals << 99999_i64
          body_vals << nil
        end
        batches << Querious::Columnar::RecordBatch.new(schema, [
          Querious::Columnar::Int64Array.from_values(ids_vals, pool: pool).as(Querious::Columnar::ColumnArray),
          Querious::Columnar::Utf8ViewArray.from_nullable(body_vals, pool: pool).as(Querious::Columnar::ColumnArray),
        ])
      end

      tbl = session.register_batches("articles", schema, batches)
      begin
        # Compare SQL fts_match, fts_match_any, fts_query, bm25_score against NaiveCorpusOracle
        exp_bm25 = {} of Int64 => Float64
        oracle.search("crystal streaming", limit: 300, match_all: false).each { |id, sc| exp_bm25[id] = sc }
        exp_all = oracle.search("crystal streaming", limit: 300, match_all: true).map(&.[0]).to_set
        exp_any = exp_bm25.keys.to_set
        exp_lq = oracle.search_query(%((crytsal~1 OR rust) AND -parquet), limit: 300).map(&.[0]).to_set

        res = session.collect(session.sql(<<-SQL))
          SELECT
            id,
            fts_match(body, 'crystal streaming') AS m_all,
            fts_match_any(body, 'crystal streaming') AS m_any,
            fts_query(body, '(crytsal~1 OR rust) AND -parquet') AS m_lq,
            bm25_score(body, 'crystal streaming') AS sc
          FROM articles
          ORDER BY id
        SQL
        begin
          res.each do |rb|
            id_c = rb["id"].as(Querious::Columnar::Int64Array)
            all_c = rb["m_all"].as(Querious::Columnar::BooleanArray)
            any_c = rb["m_any"].as(Querious::Columnar::BooleanArray)
            lq_c = rb["m_lq"].as(Querious::Columnar::BooleanArray)
            sc_c = rb["sc"].as(Querious::Columnar::Float64Array)
            rb.row_count.times do |r|
              did = id_c[r].not_nil!
              if did == 99999_i64
                assert_true(all_c[r].nil? && any_c[r].nil? && lq_c[r].nil? && sc_c[r].nil?, "SQL FTS NULL propagation")
              else
                assert_eq(all_c[r], exp_all.includes?(did), "SQL fts_match doc=#{did}")
                assert_eq(any_c[r], exp_any.includes?(did), "SQL fts_match_any doc=#{did}")
                assert_eq(lq_c[r], exp_lq.includes?(did), "SQL fts_query doc=#{did}")
                assert_close(sc_c[r].not_nil!, exp_bm25[did]? || 0.0, 1e-9, "SQL bm25_score global stats doc=#{did}")
              end
            end
          end
        ensure
          res.each(&.release)
        end

        # FullTextSearchTable (Lucene mode) JOIN against articles
        clean_idx = Querious::Search::InvertedIndex.new
        oracle.docs.each { |did, d| clean_idx.add_document(did, d.text) }
        fts_tbl = Querious::Search::FullTextSearchTable.new(
          clean_idx,
          "(crystal OR rust) AND streaming",
          limit: 15,
          mode: Querious::Search::QueryMode::Lucene,
        )
        session.register_table("fts_hits", fts_tbl)

        joined = session.collect(session.sql(<<-SQL))
          SELECT h.doc_id, h.score
          FROM fts_hits h
          JOIN articles a ON h.doc_id = a.id
          ORDER BY score DESC, doc_id ASC
          LIMIT 10
        SQL
        begin
          got_join = [] of {Int64, Float64}
          joined.each do |rb|
            ic = rb["doc_id"].as(Querious::Columnar::Int64Array)
            sc = rb["score"].as(Querious::Columnar::Float64Array)
            rb.row_count.times { |r| got_join << {ic[r].not_nil!, sc[r].not_nil!} }
          end
          exp_join = oracle.search_query("(crystal OR rust) AND streaming", limit: 10)
          assert_hits_match(got_join, exp_join, 1e-9, "FullTextSearchTable Lucene JOIN")
        ensure
          joined.each(&.release)
        end
      ensure
        tbl.release
      end

      assert_eq(pool.used_bytes, 0_i64, "MemoryPool leaked bytes")
      assert_eq(pool.live_allocations, 0_i64, "MemoryPool leaked live allocations")
    ensure
      pool.trim_cache
    end
  end

  def self.run_all : Nil
    t0 = Time.instant
    validate_tokenization_edge_cases
    validate_corpus_and_fuzzed_queries
    validate_persistence
    validate_concurrency_and_sql
    elapsed = (Time.instant - t0).total_seconds.round(3)
    puts "PASS querious-search interop validation (#{checks_passed} assertions in #{elapsed}s)"
  end
end

SearchOracleValidator.run_all
