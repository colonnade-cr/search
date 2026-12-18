# querious-search

Pure-Crystal full-text search engine, inverted index, BM25 ranking, and vectorized SQL FTS UDFs for Querious—the Crystal counterpart to Rust's `tantivy` integrated directly with Apache DataFusion-style SQL queries.

## Features

- **Text analysis pipeline (`Analyzer`):** Configurable tokenization, lowercasing, stop-word filtering, and stemming for indexing and query parsing.
- **Inverted index & WAND BM25 scoring:** `InvertedIndex` stores term frequencies and positional postings, supporting fast BM25 ranking with Block-Max/WAND pruning, `search_phrase`, `search_prefix`, boolean `Query` clauses (`Must`/`Should`/`MustNot`), and `delete_document`.
- **Immutable segments:** Supports segmented posting layouts (`segment.cr`) for compact memory footprints and fast merges.
- **SQL integration (`FullTextSearchTable` & UDFs):** Register `FullTextSearchTable` as a `TableProvider` yielding `(doc_id, score)` rows, or call `Session#register_search_functions` to add vectorized `fts_match`, `fts_match_any`, and `bm25_score` SQL UDFs.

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
session.register_table("search_hits", Querious::Search::FullTextSearchTable.new(index, "streaming query", limit: 10))
```

## Testing & Benchmarking

```bash
crystal spec
crystal spec -Dexecution_context
crystal run --release -Dexecution_context bench/benchmark.cr
```
