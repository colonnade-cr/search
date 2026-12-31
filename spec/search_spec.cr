require "./spec_helper"

include QueryFlow
include Arrow
include QueryFlow::Search

describe "QueryFlow::Search::Analyzer" do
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

describe "QueryFlow::Search::InvertedIndex" do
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
        "QueryFlow Architecture",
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

          titles_out.should eq(["Real-Time Streaming Guide", "QueryFlow Architecture"])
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

  it "enforces max_terms and max_docs cardinality caps and is thread-safe under concurrent fibers" do
    # 1. max_terms prevents UUID/high-cardinality heap explosion
    capped_terms = InvertedIndex.new(max_terms: 5_i64)
    20.times do |i|
      capped_terms.add_document(i.to_i64, "shared uuid#{i}abc#{i * 17}")
    end
    capped_terms.term_count.should eq(5)
    capped_terms.dropped_terms_count.should be > 0_i64
    capped_terms.search("shared", limit: 30).size.should eq(20)

    # 2. max_docs bounds total documents while allowing replacement of existing doc_id
    capped_docs = InvertedIndex.new(max_docs: 3_i64)
    5.times { |i| capped_docs.add_document(i.to_i64, "doc body #{i}") }
    capped_docs.doc_count.should eq(3_i64)
    capped_docs.dropped_docs_count.should eq(2_i64)
    capped_docs.update_document(1_i64, "updated document alpha")
    capped_docs.doc_count.should eq(3_i64)
    capped_docs.search("alpha").map(&.[0]).should eq([1_i64])

    # 3. Concurrent fiber safety (writers + readers)
    concurrent = InvertedIndex.new
    done = Channel(Nil).new
    4.times do |worker|
      spawn do
        25.times do |j|
          did = (worker * 100 + j).to_i64
          concurrent.add_document(did, "worker#{worker} crystal streaming error #{j}")
          concurrent.search("crystal streaming", limit: 5)
          concurrent.search_prefix("work", limit: 5)
          if j % 5 == 0
            concurrent.delete_document(did)
          end
        end
        done.send(nil)
      end
    end
    4.times { done.receive }
    concurrent.doc_count.should eq(80_i64)
  end

  it "produces identical bm25_score across different batch splits when global CorpusStats are provided" do
    with_checked_pool do |pool|
      docs = [
        "Crystal streaming engine with vectorized execution",
        "Distributed observability storage engine for logs",
        "Crystal columnar database and streaming pipelines",
        "Unrelated document about weather forecasting",
      ]

      # Build global CorpusStats from the full corpus
      idx = InvertedIndex.new
      docs.each_with_index { |txt, i| idx.add_document(i.to_i64, txt) }
      global_stats = idx.corpus_stats

      schema = Schema.new([
        Field.new("id", DataType.int64, nullable: false),
        Field.new("body", DataType.utf8_view, nullable: false),
      ])

      # Session 1: single batch of all 4 rows
      s1 = Session.new(runtime_env: RuntimeEnv.new(memory_pool: pool))
      s1.register_search_functions(corpus_stats: global_stats)
      b_all = RecordBatch.new(schema, [
        Int64Array.from_values([0_i64, 1_i64, 2_i64, 3_i64], pool: pool),
        Utf8ViewArray.from_values(docs, pool: pool),
      ] of ColumnArray)
      s1.register_batches("t1", schema, [b_all])
      r1 = s1.collect(s1.sql("SELECT id, bm25_score(body, 'crystal streaming') AS sc FROM t1 ORDER BY id"))
      scores_single = r1[0]["sc"].as(Float64Array).to_a.map(&.not_nil!)
      r1.each(&.release)
      b_all.release

      # Session 2: split into 4 separate 1-row batches with explicit doc_count/avgdl/df
      s2 = Session.new(runtime_env: RuntimeEnv.new(memory_pool: pool))
      s2.register_search_functions(doc_count: global_stats.doc_count, avgdl: global_stats.avgdl, df: global_stats.df)
      one_row_batches = docs.map_with_index do |txt, i|
        RecordBatch.new(schema, [
          Int64Array.from_values([i.to_i64], pool: pool),
          Utf8ViewArray.from_values([txt], pool: pool),
        ] of ColumnArray)
      end
      s2.register_batches("t2", schema, one_row_batches)
      r2 = s2.collect(s2.sql("SELECT id, bm25_score(body, 'crystal streaming') AS sc FROM t2 ORDER BY id"))
      scores_split = [] of Float64
      r2.each do |b|
        arr = b["sc"].as(Float64Array)
        b.row_count.times { |i| scores_split << arr.raw_value(i) }
      end
      r2.each(&.release)
      one_row_batches.each(&.release)

      scores_split.size.should eq(scores_single.size)
      scores_split.each_with_index do |sc, i|
        sc.should be_close(scores_single[i], 1e-12)
      end
    end
  end

  it "serializes and deserializes InvertedIndexSegment deterministically with lookup, phrase, prefix, and CRC32 check" do
    idx = InvertedIndex.new
    idx.add_document(10_i64, "Building a streaming analytics engine in Crystal")
    idx.add_document(20_i64, "Crystal analytics for distributed streaming workloads")
    idx.add_document(30_i64, "Fast streaming analytics with zero-copy buffers")
    idx.add_document(40_i64, "Databases and datasets for columnar storage")

    seg = idx.to_segment
    bytes1 = seg.to_bytes
    bytes2 = seg.to_bytes
    bytes1.should eq(bytes2) # deterministic!

    # Round-trip via write_to / read_from
    io = IO::Memory.new
    seg.write_to(io)
    io.rewind
    restored = InvertedIndexSegment.read_from(io)

    restored.doc_count.should eq(4_i64)
    restored.term_count.should eq(idx.term_count)
    restored.has_positions?.should be_true

    # Exact term lookup & sorted doc-id lists
    restored.doc_ids_for("crystal").should eq([10_i64, 20_i64])
    restored.match_doc_ids("streaming analytics", match_all: true).should eq([10_i64, 20_i64, 30_i64])
    restored.match_doc_ids("crystal buffers", match_all: false).should eq([10_i64, 20_i64, 30_i64])
    restored.might_match_query?("streaming crystal", match_all: true).should be_true
    restored.might_match_query?("crystal databases", match_all: true).should be_false

    # BM25 search parity with in-memory InvertedIndex
    mem_hits = idx.search("streaming crystal", limit: 10)
    seg_hits = restored.search("streaming crystal", limit: 10)
    seg_hits.map(&.[0]).should eq(mem_hits.map(&.[0]))
    seg_hits.each_with_index { |(_, sc), i| sc.should be_close(mem_hits[i][1], 1e-12) }

    # Exact positional phrase search (including stop-word gap)
    restored.search_phrase("streaming analytics", limit: 10).map(&.[0]).sort.should eq([10_i64, 30_i64])
    restored.search_phrase("engine in crystal", limit: 10).map(&.[0]).should eq([10_i64])
    restored.search_phrase("engine crystal", limit: 10).should be_empty

    # Prefix search over sorted dictionary
    restored.search_prefix("datab", limit: 10).map(&.[0]).should eq([40_i64])
    restored.search_prefix("crys", limit: 10).map(&.[0]).sort.should eq([10_i64, 20_i64])

    # CRC32 tamper detection
    tampered = Bytes.new(bytes1.size)
    bytes1.copy_to(tampered)
    tampered[bytes1.size // 2] ^= 0xFF_u8
    expect_raises(QueryFlow::Search::Error, /CRC32/) do
      InvertedIndexSegment.from_bytes(tampered)
    end
  end

  it "persists custom stopwords in QFTS v2, stays backward-compatible with v1, fixes duplicate doc_id ghosts and Int64 delta overflow, and rejects corrupt lengths" do
    # 1. Custom stopwords round-trip (QFTS v2)
    custom_sw = Set{"foo", "bar", "customstop"}
    analyzer = Analyzer.new(remove_stopwords: true, stem: false, stopwords: custom_sw)
    seg = InvertedIndexSegment.build([
      {1_i64, "the foo crystal engine"},
      {2_i64, "the bar rust engine customstop"},
    ], analyzer: analyzer)

    raw = seg.to_bytes
    restored = InvertedIndexSegment.from_bytes(raw)
    restored.analyzer.stopwords.should eq(custom_sw)
    # "the" is NOT a custom stopword so it MUST match; "foo" IS a custom stopword!
    restored.doc_ids_for("the").should eq([1_i64, 2_i64])
    restored.doc_ids_for("foo").should be_empty
    restored.search("the foo crystal", limit: 10).map(&.[0]).should contain(1_i64)

    # 2. v1 backward compatibility: construct a valid QFTS v1 payload (version=1, flags=FLAG_POSITIONS, default stopwords)
    default_seg = InvertedIndexSegment.build([{1_i64, "crystal streaming"}], analyzer: Analyzer.new)
    v2_bytes = default_seg.to_bytes
    v1_body = Bytes.new(v2_bytes.size - 4)
    v2_bytes[0, v2_bytes.size - 4].copy_to(v1_body)
    # Patch version field at offset 4..5 from 2 -> 1 and recompute CRC32
    v1_body[4] = 1_u8
    v1_body[5] = 0_u8
    v1_crc = Digest::CRC32.checksum(v1_body)
    v1_full = Bytes.new(v1_body.size + 4)
    v1_body.copy_to(v1_full)
    IO::ByteFormat::LittleEndian.encode(v1_crc, v1_full[v1_body.size, 4])
    v1_restored = InvertedIndexSegment.from_bytes(v1_full)
    v1_restored.doc_count.should eq(1_i64)
    v1_restored.doc_ids_for("crystal").should eq([1_i64])

    # 3. Duplicate doc_id in InvertedIndexSegment.build removes old ghost postings
    dedup_seg = InvertedIndexSegment.build([
      {10_i64, "ghostalpha legacyterm common"},
      {20_i64, "otherdoc common"},
      {10_i64, "freshbeta common"},
    ])
    dedup_seg.doc_count.should eq(2_i64)
    dedup_seg.doc_ids_for("ghostalpha").should be_empty
    dedup_seg.doc_ids_for("legacyterm").should be_empty
    dedup_seg.doc_ids_for("freshbeta").should eq([10_i64])
    dedup_seg.doc_ids_for("common").should eq([10_i64, 20_i64])

    # 4. Extreme signed Int64 doc_id range (no signed delta overflow!)
    extreme_ids = [Int64::MIN, -5_000_000_000_000_000_000_i64, 0_i64, 5_000_000_000_000_000_000_i64, Int64::MAX]
    extreme_seg = InvertedIndexSegment.build(extreme_ids.map { |id| {id, "crystal vector"} })
    extreme_restored = InvertedIndexSegment.from_bytes(extreme_seg.to_bytes)
    extreme_restored.doc_count.should eq(5_i64)
    extreme_restored.doc_ids_for("crystal").should eq(extreme_ids)

    # 5. Bounds check rejects forged doc_table_count without OOM
    forged = IO::Memory.new
    forged.write(Bytes[81_u8, 70_u8, 84_u8, 83_u8]) # "QFTS"
    forged.write_bytes(2_u16, IO::ByteFormat::LittleEndian)
    forged.write_bytes(0_u16, IO::ByteFormat::LittleEndian)
    forged.write_bytes(0_u64, IO::ByteFormat::LittleEndian) # doc_count
    forged.write_bytes(0_u64, IO::ByteFormat::LittleEndian) # total_doc_length
    forged.write_bytes(1.2_f64, IO::ByteFormat::LittleEndian)
    forged.write_bytes(0.75_f64, IO::ByteFormat::LittleEndian)
    forged.write_byte(0_u8)                                           # analyzer flags
    forged.write_byte(1_u8)                                           # min_token_length
    forged.write_bytes(0x7FFF_FFFF_u32, IO::ByteFormat::LittleEndian) # bogus huge doc_table_count
    body = forged.to_slice
    crc = Digest::CRC32.checksum(body)
    pkt = Bytes.new(body.size + 4)
    body.copy_to(pkt)
    IO::ByteFormat::LittleEndian.encode(crc, pkt[body.size, 4])
    expect_raises(QueryFlow::Search::Error, /Corrupted segment/) do
      InvertedIndexSegment.from_bytes(pkt)
    end
  end

  it "compacts deleted tombstones via compact! and matches exhaustive BM25 exactly with WAND" do
    idx = InvertedIndex.new
    vocab = ["crystal", "rust", "streaming", "columnar", "parquet", "vortex", "engine", "query", "vector", "search", "index", "cache"]
    rng = Random.new(42)

    400.times do |i|
      words = Array(String).new(4 + rng.rand(12)) { vocab[rng.rand(vocab.size)] }
      idx.add_document(i.to_i64, words.join(' '))
    end

    # Delete 150 documents so tombstones exist before compaction
    150.times { |i| idx.delete_document((i * 2).to_i64) }
    idx.doc_count.should eq(250_i64)

    queries = [
      "crystal streaming engine",
      "rust parquet vector search",
      "columnar query index cache",
      "vortex crystal",
      "streaming search vector query",
    ]

    # Verify WAND == exhaustive BM25 BEFORE compact!
    queries.each do |q|
      [1, 5, 10, 25].each do |lim|
        wand_hits = idx.search(q, limit: lim, match_all: false, wand: true)
        exh_hits = idx.search(q, limit: lim, match_all: false, wand: false)
        wand_hits.map(&.[0]).should eq(exh_hits.map(&.[0]))
        wand_hits.each_with_index do |(_, sc), k|
          sc.should be_close(exh_hits[k][1], 1e-12)
        end
      end
    end

    # Compact tombstones & dead postings
    before_hits = idx.search("crystal streaming engine", limit: 15)
    idx.compact!
    idx.doc_count.should eq(250_i64)

    # Verify identical rankings AFTER compact! (both WAND and exhaustive)
    after_wand = idx.search("crystal streaming engine", limit: 15, wand: true)
    after_exh = idx.search("crystal streaming engine", limit: 15, wand: false)
    after_wand.map(&.[0]).should eq(before_hits.map(&.[0]))
    after_exh.map(&.[0]).should eq(before_hits.map(&.[0]))
    after_wand.each_with_index { |(_, sc), k| sc.should be_close(before_hits[k][1], 1e-12) }

    # Verify subsequent inserts & deletes work cleanly after compact!
    idx.add_document(9999_i64, "unique_post_compact_token crystal")
    idx.search("unique_post_compact_token").map(&.[0]).should eq([9999_i64])
    idx.delete_document(9999_i64).should be_true
    idx.search("unique_post_compact_token").should be_empty
  end

  it "supports sloppy phrase search, Lucene QueryParser & AST (Boolean/Wildcard/Fuzzy/Boost), highlighting, and SQL fts_query" do
    idx = InvertedIndex.new
    idx.add_document(1_i64, "Crystal streaming engine for fast analytics")
    idx.add_document(2_i64, "Crystal fast distributed streaming engine")
    idx.add_document(3_i64, "Engine streaming reversed order in Rust")
    idx.add_document(4_i64, "Python batch processing with pandas")
    idx.add_document(5_i64, "Database indexing and columnar compression")

    # Sloppy phrase matching: "crystal streaming"
    # doc 1: pos 0, 1 (slop 0); doc 2: pos 0, 3 (2 intervening words -> slop 2)
    idx.search_phrase("crystal streaming", slop: 0).map(&.[0]).should eq([1_i64])
    idx.search_phrase("crystal streaming", slop: 1).map(&.[0]).should eq([1_i64])
    idx.search_phrase("crystal streaming", slop: 2).map(&.[0]).sort.should eq([1_i64, 2_i64])

    # Transposed order ("streaming engine" vs "engine streaming" in doc 3) needs slop >= 2
    idx.search_phrase("streaming engine", slop: 0).map(&.[0]).sort.should eq([1_i64, 2_i64])
    idx.search_phrase("streaming engine", slop: 1).map(&.[0]).sort.should eq([1_i64, 2_i64])
    idx.search_phrase("streaming engine", slop: 2).map(&.[0]).sort.should eq([1_i64, 2_i64, 3_i64])

    # Segment sloppy phrase parity
    seg = idx.to_segment
    seg.search_phrase("streaming engine", slop: 2).map(&.[0]).sort.should eq([1_i64, 2_i64, 3_i64])

    # Repeated-term sloppy phrase where a non-colliding slot has the smallest shifted position
    rep_idx = InvertedIndex.new
    rep_idx.add_document(1_i64, "beta alpha alpha")
    rep_idx.add_document(2_i64, "beta alpha alpha alpha")
    rep_idx.search_phrase("alpha alpha beta", slop: 2).should be_empty
    rep_idx.search_phrase("alpha alpha beta", slop: 3).map(&.[0]).sort.should eq([1_i64, 2_i64])
    rep_idx.search_phrase("alpha alpha alpha beta", slop: 4).map(&.[0]).should eq([2_i64])
    rep_idx.to_segment.search_phrase("alpha alpha beta", slop: 3).map(&.[0]).sort.should eq([1_i64, 2_i64])

    # Lucene QueryParser: Boolean AND/OR/NOT/+/-, grouping, phrase+slop, prefix, wildcard, fuzzy, boost
    idx.search_query("crystal AND -distributed").map(&.[0]).should eq([1_i64])
    idx.search_query("(crystal OR rust) AND streaming").map(&.[0]).sort.should eq([1_i64, 2_i64, 3_i64])
    idx.search_query(%("crystal streaming"~2)).map(&.[0]).sort.should eq([1_i64, 2_i64])
    idx.search_query("datab*").map(&.[0]).should eq([5_i64])
    idx.search_query("c?yst*l").map(&.[0]).sort.should eq([1_i64, 2_i64])
    # Fuzzy Damerau-Levenshtein: transposition "crytsal~1" matches "crystal" (1 transposition edit!)
    idx.search_query("crytsal~1").map(&.[0]).sort.should eq([1_i64, 2_i64])
    idx.search_query("pthon~1").map(&.[0]).should eq([4_i64])
    idx.search_query("pythxx~2").map(&.[0]).should eq([4_i64])

    # Clause boost changes ranking order
    boosted = idx.search_query("python^10.0 OR crystal^1.0")
    boosted.first[0].should eq(4_i64)

    # Snippet highlighting
    snippet = idx.highlight(
      "Crystal streaming engine for fast real-time analytics workloads",
      %("streaming engine" OR analytics),
      pre_tag: "<mark>",
      post_tag: "</mark>",
      max_len: 160
    )
    snippet.should contain("<mark>streaming</mark>")
    snippet.should contain("<mark>engine</mark>")
    snippet.should contain("<mark>analytics</mark>")

    long_text = ("prefix filler words " * 20) + "Crystal streaming engine" + (" suffix filler words" * 20)
    short_snip = idx.highlight(long_text, "crystal streaming", max_len: 50)
    short_snip.should contain("<b>Crystal</b>")
    short_snip.should contain("<b>streaming</b>")
    short_snip.starts_with?("...").should be_true
    short_snip.ends_with?("...").should be_true

    # SQL fts_query(text, lucene_query) UDF with zero memory leaks
    with_checked_pool do |pool|
      session = Session.new(runtime_env: RuntimeEnv.new(memory_pool: pool))
      session.register_search_functions

      schema = Schema.new([
        Field.new("id", DataType.int64, nullable: false),
        Field.new("body", DataType.utf8_view, nullable: true),
      ])
      ids = Int64Array.from_values([1_i64, 2_i64, 3_i64, 4_i64], pool: pool)
      bodies = Utf8ViewArray.from_nullable([
        "Crystal streaming engine for analytics",
        "Rust streaming engine with columnar compression",
        "Python batch script",
        nil,
      ], pool: pool)
      batch = RecordBatch.new(schema, [ids.as(ColumnArray), bodies.as(ColumnArray)])
      begin
        session.register_batches("docs_lq", schema, [batch])
        res = session.collect(session.sql(
          %(SELECT id, fts_query(body, '(crytsal~1 OR rust) AND "streaming engine" -python') AS ok FROM docs_lq ORDER BY id)
        ))
        begin
          res[0]["ok"].as(BooleanArray).to_a.should eq([true, true, false, nil])
        ensure
          res.each(&.release)
        end
      ensure
        batch.release
      end
    end
  end
end
