require "fulltext"
require "querious-engine"

module Querious
  # Full-text search engine, inverted index, BM25 ranking (re-exported from
  # `algo-cr/fulltext`), SQL-queryable `FullTextSearchTable`, and vectorized
  # SQL FTS UDFs (`fts_match`, `fts_match_any`, `fts_query`, `bm25_score`).
  #
  # ```
  # require "querious-search"
  #
  # index = Querious::Search::InvertedIndex.new
  # index.add_document(1_i64, "Querious streaming SQL query engine in Crystal")
  # hits = index.search("streaming query", limit: 5)
  #
  # session = Querious::Session.new
  # session.register_search_functions
  # session.register_table("hits", Querious::Search::FullTextSearchTable.new(index, "streaming", limit: 10))
  # ```
  module Search
    alias Error = ::Fulltext::Error
    alias Analyzer = ::Fulltext::Analyzer
    alias TrigramIndex = ::Fulltext::TrigramIndex
    alias QueryParser = ::Fulltext::QueryParser
    alias Occur = ::Fulltext::Occur
    alias BooleanClause = ::Fulltext::BooleanClause
    alias Query = ::Fulltext::Query
    alias TermQuery = ::Fulltext::TermQuery
    alias PhraseQuery = ::Fulltext::PhraseQuery
    alias PrefixQuery = ::Fulltext::PrefixQuery
    alias WildcardQuery = ::Fulltext::WildcardQuery
    alias FuzzyQuery = ::Fulltext::FuzzyQuery
    alias BooleanQuery = ::Fulltext::BooleanQuery
    alias CorpusStats = ::Fulltext::CorpusStats
    alias SegmentPosting = ::Fulltext::SegmentPosting
    alias InvertedIndexSegment = ::Fulltext::InvertedIndexSegment
    alias Segment = ::Fulltext::Segment
    alias Posting = ::Fulltext::Posting
    alias InvertedIndex = ::Fulltext::InvertedIndex

    def self.sloppy_phrase_match?(
      pos_lists : Array(Slice(Int32)),
      rel_offsets : Array(Int32),
      slop : Int32,
    ) : Bool
      ::Fulltext.sloppy_phrase_match?(pos_lists, rel_offsets, slop)
    end

    def self.wildcard_match?(pattern : String, text : String) : Bool
      ::Fulltext.wildcard_match?(pattern, text)
    end

    def self.damerau_levenshtein(a : String, b : String, max_dist : Int32 = 2) : Int32
      ::Fulltext.damerau_levenshtein(a, b, max_dist)
    end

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

require "./querious/search/inverted_index"
require "./querious/search/search_functions"

module Querious
  class Session
    # Registers the vectorized full-text search SQL UDFs
    # (`fts_match`, `fts_match_any`, `fts_query`, `bm25_score`) on this session.
    #
    # ```
    # session = Querious::Session.new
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
