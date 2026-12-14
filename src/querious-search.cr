require "querious-engine"
require "./querious/search/analyzer"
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
    ) : Nil
      Search.register_all(self, analyzer: analyzer, k1: k1, b: b)
    end
  end
end
