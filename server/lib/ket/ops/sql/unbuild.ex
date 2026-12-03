defmodule Ket.Ops.SQL.Unbuild do
  @moduledoc "Op `sql.unbuild` (15 §7.4): a KetQL query as a visual query builder state, or why it does not fit."

  alias Ket.Query.Builder
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlUnbuildInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        query: %Schema{type: :string, minLength: 1, maxLength: 65_536},
        dialect: %Schema{
          type: :string,
          enum: ["ketql", "clickhouse", "duckdb", "doris"],
          description: "raw backend dialects never fit the builder"
        }
      },
      required: [:env_id, :query],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlUnbuildOutput",
      type: :object,
      properties: %{
        fits: %Schema{type: :boolean},
        state: %Schema{
          type: :object,
          nullable: true,
          description: "the builder state when it fits"
        },
        reasons: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              message: %Schema{type: :string},
              line: %Schema{type: :integer},
              column: %Schema{type: :integer},
              position: %Schema{type: :integer, description: "byte offset"}
            }
          },
          description: "why it does not fit, first part first"
        }
      },
      required: [:fits, :reasons]
    })
  end

  use Ket.Op,
    name: "sql.unbuild",
    summary: "Read a KetQL query back as a query builder state",
    description: """
    Maps a KetQL query onto the visual query builder's state (the SQL tab switching back to the Builder tab),
    without running it. It fits when it reads one ket_sql view, joins only the builder's relations, and its
    filters, measures (count, countIf, uniqExact, sum, avg, min, max, quantile), group keys, time bucket, HAVING,
    ORDER BY and LIMIT have builder forms; computed columns must use the formula functions. Otherwise `fits` is
    false and `reasons` holds the first part that does not fit with its line and column ("Uses a window
    function"). Raw backend dialects never fit. `sql.build` of the returned state prints the same query for any
    query `sql.build` printed.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/sql/unbuild"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query: "SELECT event, count() AS count FROM events GROUP BY event"
        },
        output: %{
          fits: true,
          state: %{
            source: "events",
            summarize: %{group_by: [%{ref: "events.event"}], measures: [%{fn: "count"}]}
          },
          reasons: []
        },
        note: "fits"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query: "SELECT event, row_number() OVER () FROM events"
        },
        output: %{
          fits: false,
          state: nil,
          reasons: [%{message: "Uses a window function", line: 1, column: 28, position: 27}]
        },
        note: "does not fit"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    p = Ket.Op.params(input)

    case p[:dialect] || "ketql" do
      "ketql" ->
        case Builder.unbuild(p.query) do
          {:ok, state} -> {:ok, %{fits: true, state: state, reasons: []}}
          {:error, reasons} -> {:ok, %{fits: false, state: nil, reasons: reasons}}
        end

      d ->
        {:ok,
         %{
           fits: false,
           state: nil,
           reasons: [
             %{
               message: "a raw #{d} query never fits the builder",
               line: 1,
               column: 1,
               position: 0
             }
           ]
         }}
    end
  end
end
