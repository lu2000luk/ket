defmodule Ket.Ops.Obs.EsSearch do
  @moduledoc """
  Op `obs.es_search` (21 §5.3.5): the Elasticsearch `_search` subset over the indices `ket-spans`, `ket-logs`,
  `ket-metrics`, `ket-events` and `ket-requests`. The Elasticsearch API under `/obs/v1/es` (`KetWeb.Obs.Elastic`)
  makes one call per search, mapping and field caps request; REST, MCP and scripts call it directly.
  """

  alias Ket.Error
  alias Ket.Obs.{ES, Settings}
  alias OpenApiSpex.Schema

  @kinds ~w(search mapping field_caps)

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsEsSearchInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        kind: %Schema{
          type: :string,
          enum: ["search", "mapping", "field_caps"],
          description: "default search"
        },
        index: %Schema{
          type: :string,
          maxLength: 512,
          description:
            "ket-logs, ket-spans, ket-metrics, ket-events, ket-requests; patterns and comma lists"
        },
        body: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "search: the request body (query, aggs, size, from, sort, search_after, _source, …)"
        },
        fields: %Schema{
          type: :string,
          maxLength: 2048,
          description: "field_caps: field patterns, comma separated"
        }
      },
      required: [:env_id, :index],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsEsSearchOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        result: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "the Elasticsearch response: hits and aggregations, the mappings or the field caps"
        }
      }
    })
  end

  use Ket.Op,
    name: "obs.es_search",
    summary: "Search Ket's data with the Elasticsearch query DSL",
    description: """
    Runs an Elasticsearch search on one index: ket-logs (OpenTelemetry logs: @timestamp, message, log.level,
    service.name, trace.id, attributes.*), ket-spans (name, kind, status.code, duration_ms, attributes.*),
    ket-metrics (metric.name, value, attributes.*), ket-events (product events: event, properties.*) or
    ket-requests (request traces: route, status, duration_ms). Queries: bool, term, terms, match, match_phrase,
    range (date math), exists, prefix, wildcard, ids, query_string (Lucene subset). Aggregations two bucket levels
    deep: date_histogram, histogram, terms, filters, range, avg, sum, min, max, value_count, cardinality,
    percentiles, stats, top_hits. size ≤ 10000, from, sort, search_after, _source, track_total_hits. kind mapping
    and field_caps list the fields. result is the Elasticsearch response.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/obs/es_search"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          index: "ket-logs",
          body: %{
            "size" => 0,
            "query" => %{"query_string" => %{"query" => "log.level:error"}},
            "aggs" => %{"by_service" => %{"terms" => %{"field" => "service.name"}}}
          }
        },
        output: %{
          kind: "search",
          result: %{
            "took" => 4,
            "timed_out" => false,
            "hits" => %{
              "total" => %{"value" => 12, "relation" => "eq"},
              "max_score" => nil,
              "hits" => []
            },
            "aggregations" => %{
              "by_service" => %{
                "doc_count_error_upper_bound" => 0,
                "sum_other_doc_count" => 0,
                "buckets" => [%{"key" => "checkout", "doc_count" => 12}]
              }
            }
          }
        },
        note: "error logs per service"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env
    settings = Settings.of(env)
    mask? = not Ket.Authz.can?(actor, "pii:read", opts[:target])

    q_opts =
      Keyword.take(opts, [:conn, :database]) ++
        [
          mask_pii: mask?,
          masked_keys: if(mask?, do: opts[:mask_pii] || MapSet.new(), else: MapSet.new()),
          timeout: settings["timeout_s"] * 1000,
          max_range_days: settings["max_range_days"]
        ]

    kind = input.kind || "search"

    with true <- kind in @kinds || {:error, Error.new(:invalid_input, "unknown kind")},
         {:ok, result} <- run(kind, env.id, input, q_opts) do
      {:ok, %{kind: kind, result: result}}
    end
  end

  defp run("search", env_id, input, q_opts),
    do: ES.search(env_id, input.index, input.body || %{}, q_opts)

  defp run("mapping", env_id, input, q_opts), do: ES.mapping(env_id, input.index, q_opts)

  defp run("field_caps", env_id, input, q_opts),
    do: ES.field_caps(env_id, input.index, input.fields, q_opts)
end
