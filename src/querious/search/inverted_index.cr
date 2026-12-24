require "querious-engine"

module Querious
  module Search
    # Query mode executed by `FullTextSearchTable`.
    enum QueryMode : UInt8
      Standard
      MatchAll
      Phrase
      Prefix
      Lucene
    end

    # `TableProvider` exposing an `InvertedIndex` search result (`doc_id : Int64`,
    # `score : Float64`) directly as a SQL table so FTS rankings can be joined
    # with analytical tables.
    #
    # ```
    # table = Querious::Search::FullTextSearchTable.new(
    #   index,
    #   "streaming query",
    #   limit: 20,
    #   mode: Querious::Search::QueryMode::Lucene,
    # )
    # session.register_table("search_hits", table)
    # ```
    class FullTextSearchTable
      include TableProvider

      SCHEMA = Arrow::Schema.new([
        Arrow::Field.new("doc_id", Arrow::DataType.int64, nullable: false),
        Arrow::Field.new("score", Arrow::DataType.float64, nullable: false),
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

      def schema : Arrow::Schema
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
      getter full_schema : Arrow::Schema
      getter schema : Arrow::Schema
      getter projection : Array(Int32)?
      getter fetch : Int64?

      def initialize(
        @index : InvertedIndex,
        @query : String,
        @limit : Int32,
        @mode : QueryMode,
        @full_schema : Arrow::Schema,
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
        getter schema : Arrow::Schema

        @index : InvertedIndex
        @query : String
        @limit : Int32
        @mode : QueryMode
        @projection : Array(Int32)?
        @fetch : Int64?
        @pool : Arrow::MemoryPool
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
          when .lucene?
            @index.search_query(@query, limit: effective_limit)
          else
            [] of {Int64, Float64}
          end
        end

        private def build_batch(hits : Array({Int64, Float64})) : Arrow::RecordBatch
          indices = @projection || [0, 1]
          cols = Array(Arrow::ColumnArray).new(indices.size)
          begin
            indices.each do |col_idx|
              case col_idx
              when 0
                builder = Arrow::PrimitiveArrayBuilder(Int64).new(hits.size, pool: @pool)
                begin
                  hits.each { |doc_id, _| builder.append(doc_id) }
                  cols << builder.finish
                rescue ex
                  builder.release
                  raise ex
                end
              when 1
                builder = Arrow::PrimitiveArrayBuilder(Float64).new(hits.size, pool: @pool)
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
            Arrow::RecordBatch.new(@schema, cols, physical_row_count: hits.size)
          rescue ex
            cols.each(&.release)
            raise ex
          end
        end
      end
    end
  end
end
