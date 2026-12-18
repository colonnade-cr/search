require "querious-engine"
require "./querious/search/analyzer"
require "./querious/search/query"
require "./querious/search/segment"
require "./querious/search/inverted_index"
require "./querious/search/search_functions"

module Querious
  class Session
    # Registers the vectorized full-text search SQL UDFs
    # (`fts_match`, `fts_match_any`, `bm25_score`).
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
