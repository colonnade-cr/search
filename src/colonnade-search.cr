require "fulltext"
require "colonnade-engine"

module Colonnade
  # Full-text search engine, inverted index, BM25 ranking (re-exported from
  # `algo-cr/fulltext`), SQL-queryable `FullTextSearchTable`, and vectorized
  # SQL FTS UDFs (`fts_match`, `fts_match_any`, `fts_query`, `bm25_score`).
  #
  # ```
  # require "colonnade-search"
  #
  # index = Colonnade::Search::InvertedIndex.new
  # index.add_document(1_i64, "Colonnade streaming SQL query engine in Crystal")
  # hits = index.search("streaming query", limit: 5)
  #
  # session = Colonnade::Session.new
  # session.register_search_functions
  # session.register_table("hits", Colonnade::Search::FullTextSearchTable.new(index, "streaming", limit: 10))
  # ```
  module Search
    # Base error class for full-text search operations, delegated to `::Fulltext::Error`.
    alias Error = ::Fulltext::Error
    # Text tokenization, normalization, stemming, and stop-word analyzer delegated to `::Fulltext::Analyzer`.
    alias Analyzer = ::Fulltext::Analyzer
    # Character-trigram index for fast substring and wildcard filtering, delegated to `::Fulltext::TrigramIndex`.
    alias TrigramIndex = ::Fulltext::TrigramIndex
    # Lucene-style boolean, phrase, prefix, wildcard, and fuzzy query parser delegated to `::Fulltext::QueryParser`.
    alias QueryParser = ::Fulltext::QueryParser
    # Boolean clause occurrence modifier (`Must`, `Should`, `MustNot`) delegated to `::Fulltext::Occur`.
    alias Occur = ::Fulltext::Occur
    # Single clause (`query` + `occur`) inside a `BooleanQuery`, delegated to `::Fulltext::BooleanClause`.
    alias BooleanClause = ::Fulltext::BooleanClause
    # Abstract base class for parsed full-text query AST nodes, delegated to `::Fulltext::Query`.
    alias Query = ::Fulltext::Query
    # Single-term query node delegated to `::Fulltext::TermQuery`.
    alias TermQuery = ::Fulltext::TermQuery
    # Exact or sloppy multi-term phrase query node delegated to `::Fulltext::PhraseQuery`.
    alias PhraseQuery = ::Fulltext::PhraseQuery
    # Term-prefix query node delegated to `::Fulltext::PrefixQuery`.
    alias PrefixQuery = ::Fulltext::PrefixQuery
    # Glob/wildcard (`*`, `?`) query node delegated to `::Fulltext::WildcardQuery`.
    alias WildcardQuery = ::Fulltext::WildcardQuery
    # Edit-distance fuzzy query node delegated to `::Fulltext::FuzzyQuery`.
    alias FuzzyQuery = ::Fulltext::FuzzyQuery
    # Composite boolean query combining `BooleanClause` nodes, delegated to `::Fulltext::BooleanQuery`.
    alias BooleanQuery = ::Fulltext::BooleanQuery
    # Corpus-wide BM25 statistics (`doc_count`, `avgdl`, `df`) delegated to `::Fulltext::CorpusStats`.
    alias CorpusStats = ::Fulltext::CorpusStats
    # Posting entry stored inside an immutable index segment, delegated to `::Fulltext::SegmentPosting`.
    alias SegmentPosting = ::Fulltext::SegmentPosting
    # Immutable full-text inverted index segment delegated to `::Fulltext::InvertedIndexSegment`.
    alias InvertedIndexSegment = ::Fulltext::InvertedIndexSegment
    # Shorthand alias for `InvertedIndexSegment`, delegated to `::Fulltext::Segment`.
    alias Segment = ::Fulltext::Segment
    # Document posting (`doc_id`, term frequency, positions) delegated to `::Fulltext::Posting`.
    alias Posting = ::Fulltext::Posting
    # Mutable/segmented BM25 full-text inverted index delegated to `::Fulltext::InvertedIndex`.
    alias InvertedIndex = ::Fulltext::InvertedIndex

    # Returns `true` if the sorted term position slices in `pos_lists` match the
    # relative phrase positions in `rel_offsets` within edit/position distance `slop`.
    def self.sloppy_phrase_match?(
      pos_lists : Array(Slice(Int32)),
      rel_offsets : Array(Int32),
      slop : Int32,
    ) : Bool
      ::Fulltext.sloppy_phrase_match?(pos_lists, rel_offsets, slop)
    end

    # Returns `true` if `text` matches the wildcard `pattern` supporting `*` and `?`.
    #
    # ```
    # Colonnade::Search.wildcard_match?("quer*", "colonnade") # => true
    # ```
    def self.wildcard_match?(pattern : String, text : String) : Bool
      ::Fulltext.wildcard_match?(pattern, text)
    end

    # Computes the optimal string alignment (Damerau-Levenshtein) edit distance
    # between `a` and `b`, short-circuiting above `max_dist`.
    #
    # ```
    # Colonnade::Search.damerau_levenshtein("crystal", "crytsal") # => 1
    # ```
    def self.damerau_levenshtein(a : String, b : String, max_dist : Int32 = 2) : Int32
      ::Fulltext.damerau_levenshtein(a, b, max_dist)
    end

    # Extracts a snippet up to `max_len` characters from `text` with matching terms
    # for `query` wrapped in `pre_tag` and `post_tag`.
    #
    # ```
    # Colonnade::Search.highlight("Fast streaming SQL engine", "streaming")
    # # => "Fast <b>streaming</b> SQL engine"
    # ```
    def self.highlight(
      text : String,
      query : String | Query,
      analyzer : Analyzer = Analyzer.new,
      pre_tag : String = "<b>",
      post_tag : String = "</b>",
      max_len : Int32 = 160,
    ) : String
      ::Fulltext.highlight(
        text,
        query,
        analyzer: analyzer,
        pre_tag: pre_tag,
        post_tag: post_tag,
        max_len: max_len,
      )
    end
  end
end

require "./colonnade/search/inverted_index"
require "./colonnade/search/search_functions"

module Colonnade
  class Session
    # Registers the vectorized full-text search SQL UDFs
    # (`fts_match`, `fts_match_any`, `fts_query`, `bm25_score`) on this session.
    #
    # ```
    # session = Colonnade::Session.new
    # session.register_search_functions
    # batches = session.collect(session.sql("SELECT fts_match('streaming sql engine', 'sql engine')"))
    # batches.each(&.release)
    # ```
    def register_search_functions(
      analyzer : Search::Analyzer = Search::Analyzer.new,
      k1 : Float64 = 1.2,
      b : Float64 = 0.75,
      corpus_stats : Search::CorpusStats? = nil,
      doc_count : Int64? = nil,
      avgdl : Float64? = nil,
      df : Hash(String, Int64)? = nil,
    ) : Nil
      Search.register_all(
        self,
        analyzer: analyzer,
        k1: k1,
        b: b,
        corpus_stats: corpus_stats,
        doc_count: doc_count,
        avgdl: avgdl,
        df: df,
      )
    end
  end
end
