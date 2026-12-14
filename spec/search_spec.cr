require "./spec_helper"

include Querious
include Querious::Columnar
include Querious::Search

describe "Querious::Search::Analyzer" do
  it "performs Unicode lowercase normalization and alphanumeric splitting" do
    analyzer = Analyzer.new(remove_stopwords: false, stem: false)
    analyzer.tokenize("Hello, WORLD! Café-ÜBER 2026_v1.").should eq([
      "hello", "world", "café", "über", "2026", "v1",
    ])
  end

  it "filters English stop words when configured" do
    with_sw = Analyzer.new(remove_stopwords: true, stem: false)
    without_sw = Analyzer.new(remove_stopwords: false, stem: false)

    with_sw.tokenize("The quick brown fox jumps over the lazy dog").should eq([
      "quick", "brown", "fox", "jumps", "lazy", "dog",
    ])
    without_sw.tokenize("The quick brown fox").should eq([
      "the", "quick", "brown", "fox",
    ])
  end

  it "stems common English suffixes cleanly" do
    analyzer = Analyzer.new(remove_stopwords: true, stem: true)

    analyzer.stem_word("running").should eq("run")
    analyzer.stem_word("databases").should eq("databas")
    analyzer.stem_word("database").should eq("databas")
    analyzer.stem_word("queries").should eq("queri")
    analyzer.stem_word("query").should eq("queri")
    analyzer.stem_word("indexed").should eq("index")
    analyzer.stem_word("indexing").should eq("index")
    analyzer.stem_word("indexes").should eq("index")
    analyzer.stem_word("streaming").should eq("stream")
    analyzer.stem_word("streamed").should eq("stream")
    analyzer.stem_word("streams").should eq("stream")
    analyzer.stem_word("string").should eq("string")
    analyzer.stem_word("class").should eq("class")

    analyzer.tokenize("Running streaming queries against indexed databases").should eq([
      "run", "stream", "queri", "index", "databas",
    ])
  end

  it "preserves original token positions across removed stop words" do
    analyzer = Analyzer.new(remove_stopwords: true, stem: true)
    analyzer.tokenize_with_positions("The fast streaming engine in Crystal").should eq([
      {"fast", 1},
      {"stream", 2},
      {"engin", 3},
      {"crystal", 5},
    ])
  end
end

describe "Querious::Search::InvertedIndex" do
  it "ranks documents accurately using Okapi BM25" do
    index = InvertedIndex.new
    index.add_document(1_i64, "Crystal streaming engine for fast analytics", fields: {"title" => "Doc 1"})
    index.add_document(2_i64, "Streaming crystal queries with crystal streaming pipelines and crystal memory", fields: {"title" => "Doc 2"})
    index.add_document(3_i64, "Python batch processing and relational tables", fields: {"title" => "Doc 3"})
    index.add_document(4_i64, "Crystal streaming", fields: {"title" => "Doc 4"})

    index.doc_count.should eq(4_i64)
    index.avg_doc_length.should be > 0.0
    index.stored_field(2_i64, "title").should eq("Doc 2")

    # Shorter focused doc (doc 4) or higher-TF doc (doc 2) should both outrank doc 1,
    # while doc 3 does not match at all.
    hits = index.search("streaming crystal", limit: 10)
    hits.map(&.[0]).should_not contain(3_i64)
    hits.size.should eq(3)
    hits[0][1].should be >= hits[1][1]
    hits[1][1].should be >= hits[2][1]
    # Doc 1 has tf=1 for both terms and longer length than doc 4 (tf=1, len=2)
    doc4_score = hits.find! { |id, _| id == 4_i64 }[1]
    doc1_score = hits.find! { |id, _| id == 1_i64 }[1]
    doc4_score.should be > doc1_score

    # Conjunctive (match_all) search requires all terms
    all_hits = index.search("crystal pipelines", limit: 10, match_all: true)
    all_hits.map(&.[0]).should eq([2_i64])

    # Limit caps results
    top1 = index.search("crystal", limit: 1)
    top1.size.should eq(1)
  end

  it "supports incremental delete_document and update_document" do
    index = InvertedIndex.new
    index.add_document(10_i64, "Rust query engine", fields: {"lang" => "rust"})
    index.add_document(20_i64, "Crystal streaming database", fields: {"lang" => "crystal"})

    index.doc_count.should eq(2_i64)
    index.search("rust").map(&.[0]).should eq([10_i64])

    # Delete doc 10
    index.delete_document(10_i64).should be_true
    index.delete_document(999_i64).should be_false
    index.doc_count.should eq(1_i64)
    index.has_document?(10_i64).should be_false
    index.stored_fields(10_i64).should be_nil
    index.search("rust").should be_empty

    # Update doc 20
    index.update_document(20_i64, "Vectorized columnar Parquet reader", fields: {"lang" => "crystal-v2"})
    index.doc_count.should eq(1_i64)
    index.stored_field(20_i64, "lang").should eq("crystal-v2")
    index.search("streaming").should be_empty
    index.search("parquet columnar").map(&.[0]).should eq([20_i64])
  end

  it "supports exact positional phrase search" do
    index = InvertedIndex.new
    index.add_document(1_i64, "Building a streaming analytics engine in Crystal")
    index.add_document(2_i64, "Crystal analytics for distributed streaming workloads")
    index.add_document(3_i64, "Fast streaming analytics with zero-copy buffers")
    index.add_document(4_i64, "Analytics streaming reversed order")

    # Consecutive phrase "streaming analytics" matches docs 1 and 3, not 2 or 4
    phrase_hits = index.search_phrase("streaming analytics", limit: 10)
    phrase_hits.map(&.[0]).sort.should eq([1_i64, 3_i64])
    # Shorter doc 1 (5 analyzed tokens) scores higher than longer doc 3 (6 analyzed tokens)
    phrase_hits[0][0].should eq(1_i64)

    # Phrase with internal stop word preserves position gap
    gap_hits = index.search_phrase("engine in crystal", limit: 10)
    gap_hits.map(&.[0]).should eq([1_i64])

    # Missing stop word gap should not falsely match non-adjacent terms
    index.search_phrase("engine crystal", limit: 10).should be_empty
  end

  it "supports prefix search ranked by BM25" do
    index = InvertedIndex.new
    index.add_document(1_i64, "Databases and datasets for analytics")
    index.add_document(2_i64, "Database indexing")
    index.add_document(3_i64, "Streaming queries in Crystal")

    hits = index.search_prefix("datab", limit: 10)
    hits.map(&.[0]).sort.should eq([1_i64, 2_i64])
    # Shorter doc 2 scores higher for the same prefix term
    hits[0][0].should eq(2_i64)

    stream_hits = index.search_prefix("crys", limit: 10)
    stream_hits.map(&.[0]).should eq([3_i64])

    index.search_prefix("zzzz", limit: 10).should be_empty
  end
end

describe "SQL FTS UDFs and FullTextSearchTable" do
  it "executes inline fts_match, fts_match_any, and bm25_score via SQL with zero leaks" do
    with_checked_pool do |pool|
      session = Session.new(runtime_env: RuntimeEnv.new(memory_pool: pool))
      session.register_search_functions

      schema = Schema.new([
        Field.new("id", DataType.int64, nullable: false),
        Field.new("body", DataType.utf8_view, nullable: true),
      ])

      ids = Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64, 5_i64], pool: pool)
      bodies = Utf8ViewArray.from_nullable([
        "Crystal streaming engine with vectorized queries",
        "Streaming crystal crystal streaming pipelines",
        "Batch SQL analytics in Python",
        "Pure Crystal HTTP server for web routing",
        nil,
      ], pool: pool)
      batch = RecordBatch.new(schema, [ids.as(ColumnArray), bodies.as(ColumnArray)])
      begin
        session.register_batches("articles", schema, [batch])

        # Inline BM25 + fts_match query ordered descending
        sql = <<-SQL
          SELECT id, bm25_score(body, 'streaming crystal') AS score
          FROM articles
          WHERE fts_match(body, 'streaming crystal')
          ORDER BY score DESC
        SQL
        results = session.collect(session.sql(sql))
        begin
          all_ids = [] of Int64
          all_scores = [] of Float64
          results.each do |r|
            id_arr = r["id"].as(Int64Array)
            sc_arr = r["score"].as(Float64Array)
            r.row_count.times do |i|
              all_ids << id_arr.raw_value(i)
              all_scores << sc_arr.raw_value(i)
            end
          end

          # Both doc 1 and doc 2 match 'streaming crystal'; doc 2 has higher TF and shorter length
          all_ids.should eq([2_i64, 1_i64])
          all_scores[0].should be > all_scores[1]
          all_scores[1].should be > 0.0
        ensure
          results.each(&.release)
        end

        # fts_match_any + null handling
        any_sql = <<-SQL
          SELECT
            id,
            fts_match(body, 'streaming crystal') AS all_ok,
            fts_match_any(body, 'streaming crystal') AS any_ok,
            bm25_score(body, 'streaming crystal') AS score
          FROM articles
          ORDER BY id ASC
        SQL
        any_results = session.collect(session.sql(any_sql))
        begin
          r = any_results[0]
          r["all_ok"].as(BooleanArray).to_a.should eq([true, true, false, false, nil])
          r["any_ok"].as(BooleanArray).to_a.should eq([true, true, false, true, nil])

          scores = r["score"].as(Float64Array).to_a
          scores[0].not_nil!.should be > 0.0
          scores[1].not_nil!.should be > scores[0].not_nil!
          scores[2].should eq(0.0)
          scores[3].not_nil!.should be > 0.0
          scores[4].should be_nil
        ensure
          any_results.each(&.release)
        end
      ensure
        batch.release
      end
    end
  end

  it "handles non-constant query columns in fts_match and bm25_score with zero leaks" do
    with_checked_pool do |pool|
      session = Session.new(runtime_env: RuntimeEnv.new(memory_pool: pool))
      Search.register_all(session)

      schema = Schema.new([
        Field.new("doc", DataType.utf8_view, nullable: true),
        Field.new("q", DataType.utf8_view, nullable: true),
      ])

      docs = Utf8ViewArray.from_nullable([
        "Indexed databases running fast queries",
        "Streaming columnar engine",
        "Hello world",
      ], pool: pool)
      queries = Utf8ViewArray.from_nullable([
        "database query",
        "python",
        nil,
      ], pool: pool)
      batch = RecordBatch.new(schema, [docs.as(ColumnArray), queries.as(ColumnArray)])
      begin
        session.register_batches("pairs", schema, [batch])

        results = session.collect(session.sql(
          "SELECT fts_match(doc, q) AS matched, bm25_score(doc, q) AS sc FROM pairs"
        ))
        begin
          r = results[0]
          r["matched"].as(BooleanArray).to_a.should eq([true, false, nil])
          sc = r["sc"].as(Float64Array).to_a
          sc[0].not_nil!.should be > 0.0
          sc[1].should eq(0.0)
          sc[2].should be_nil
        ensure
          results.each(&.release)
        end
      ensure
        batch.release
      end
    end
  end

  it "joins FullTextSearchTable against an analytical table with zero leaks" do
    with_checked_pool do |pool|
      session = Session.new(runtime_env: RuntimeEnv.new(memory_pool: pool))

      # Build InvertedIndex
      index = InvertedIndex.new
      index.add_document(101_i64, "Crystal streaming SQL engine with zero-copy columnar batches")
      index.add_document(102_i64, "Introduction to distributed consensus algorithms")
      index.add_document(103_i64, "Streaming columnar engine in Crystal for real-time streaming")
      index.add_document(104_i64, "Columnar storage formats like Parquet and Arrow")

      # Register FTS query result as a SQL table
      fts_table = FullTextSearchTable.new(index, "streaming crystal", limit: 10)
      session.register_table("fts_hits", fts_table)

      # Register analytical metadata table
      docs_schema = Schema.new([
        Field.new("id", DataType.int64, nullable: false),
        Field.new("title", DataType.utf8_view, nullable: false),
        Field.new("category", DataType.utf8_view, nullable: false),
      ])
      ids = Int64Array.from_values([101_i64, 102_i64, 103_i64, 104_i64], pool: pool)
      titles = Utf8ViewArray.from_values([
        "Querious Architecture",
        "Raft Consensus",
        "Real-Time Streaming Guide",
        "Parquet Internals",
      ], pool: pool)
      categories = Utf8ViewArray.from_values([
        "database",
        "systems",
        "streaming",
        "storage",
      ], pool: pool)
      docs_batch = RecordBatch.new(docs_schema, [
        ids.as(ColumnArray),
        titles.as(ColumnArray),
        categories.as(ColumnArray),
      ])

      begin
        session.register_batches("docs", docs_schema, [docs_batch])

        sql = <<-SQL
          SELECT d.title, h.score
          FROM fts_hits h
          JOIN docs d ON h.doc_id = d.id
          ORDER BY score DESC
        SQL
        results = session.collect(session.sql(sql))
        begin
          titles_out = [] of String
          scores_out = [] of Float64
          results.each do |r|
            t_col = r["title"].as(Utf8ViewArray)
            s_col = r["score"].as(Float64Array)
            r.row_count.times do |i|
              titles_out << t_col[i].not_nil!
              scores_out << s_col.raw_value(i)
            end
          end

          titles_out.should eq(["Real-Time Streaming Guide", "Querious Architecture"])
          scores_out[0].should be > scores_out[1]
          scores_out[1].should be > 0.0
        ensure
          results.each(&.release)
        end

        # Test phrase mode, projection pushdown, LIMIT pushdown, and empty results
        session.register_table("phrase_hits", FullTextSearchTable.new(index, "columnar engine", mode: QueryMode::Phrase))
        phrase_res = session.collect(session.sql("SELECT doc_id FROM phrase_hits LIMIT 1"))
        begin
          phrase_res.size.should eq(1)
          phrase_res[0]["doc_id"].as(Int64Array).to_a.should eq([103_i64])
        ensure
          phrase_res.each(&.release)
        end

        session.register_table("empty_hits", FullTextSearchTable.new(index, "nonexistent_term_xyz"))
        empty_res = session.collect(session.sql("SELECT doc_id, score FROM empty_hits"))
        begin
          empty_res.should be_empty
        ensure
          empty_res.each(&.release)
        end
      ensure
        docs_batch.release
      end
    end
  end
end
