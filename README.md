# querious-search

Pure-Crystal full-text search engine, inverted index, BM25 ranking, and vectorized SQL FTS UDFs for [Querious](https://github.com/querious-cr/querious)—the Crystal counterpart to Rust's `tantivy` integrated directly with Apache DataFusion-style SQL queries.

## Features

- **Text analysis pipeline (`Analyzer`):** Configurable tokenization, lowercasing, stop-word filtering, and stemming for indexing and query parsing.
- **Inverted index & WAND BM25 scoring:** `InvertedIndex` stores term frequencies and positional postings, supporting fast BM25 ranking with Block-Max/WAND pruning, `search_phrase`, `search_prefix`, Lucene-style `QueryParser` / boolean `Query` clauses (`Must`/`Should`/`MustNot`), wildcard/fuzzy matching, highlighting (`Search.highlight`), and `delete_document`.
- **Immutable segments & trigrams:** Re-exports segmented posting layouts (`InvertedIndexSegment` / `Segment` / `SegmentPosting`), `TrigramIndex`, and `CorpusStats` from `algo-cr/fulltext`.
- **SQL integration (`FullTextSearchTable` & UDFs):** Register `FullTextSearchTable` (`QueryMode::Standard`, `MatchAll`, `Phrase`, `Prefix`, `Lucene`) as a `TableProvider` yielding `(doc_id, score)` rows, or call `Session#register_search_functions` to add vectorized `fts_match`, `fts_match_any`, `fts_query`, and `bm25_score` SQL UDFs.

## Architecture / Built On

`querious-search` wraps the standalone [`algo-cr/fulltext`](https://github.com/algo-cr/fulltext) shard. All indexing, analysis, query AST, segment, trigram, and highlighting types are re-exported as `::Fulltext::*` aliases under `Querious::Search`, while `querious-search` adds the Querious SQL adapters:

- `Querious::Search::FullTextSearchTable` & `Querious::Search::FullTextSearchExec` — SQL-queryable `TableProvider` yielding Arrow `(doc_id: Int64, score: Float64)` batches with projection and limit pushdown
- `Querious::Search.register_all` & `Querious::Session#register_search_functions` — vectorized SQL UDFs (`fts_match`, `fts_match_any`, `fts_query`, `bm25_score`) with optional global `CorpusStats`

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  querious-search:
    github: querious-cr/search
    branch: main
```

No external native libraries beyond `querious-engine` prerequisites are required.

## Quick Example

```crystal
require "querious-search"

index = Querious::Search::InvertedIndex.new
index.add_document(1_i64, "Querious streaming SQL query engine in Crystal")
index.add_document(2_i64, "Apache Parquet columnar storage format")

hits = index.search("streaming query engine", limit: 5)
puts hits # => [{1_i64, ...}]

session = Querious::Session.new
session.register_search_functions
session.register_table(
  "search_hits",
  Querious::Search::FullTextSearchTable.new(index, "streaming query", limit: 10)
)

batches = session.collect(session.sql("SELECT doc_id, score FROM search_hits ORDER BY score DESC"))
batches.each(&.release)
```

## Testing & Benchmarking

```bash
crystal spec
crystal spec -Dexecution_context
crystal run --release -Dexecution_context bench/benchmark.cr
```

## License

MIT
