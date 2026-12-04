defmodule Ket.Ops.Otel.MetricsQuery do
  @moduledoc """
  Op `otel_metrics.query` (12 §6.4): one OpenTelemetry metric as time series in the trends shape, also what the
  `otel_metric` insights and their dashboard tiles run.
  """

  alias Ket.Ops.Insights.Query
  alias Ket.Ops.Otel.{AttributeFilter, Common}
  alias Ket.Otel.Metrics
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelMetricsQueryInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        name: %Schema{type: :string, minLength: 1, maxLength: 255, description: "the metric name"},
        aggregation: %Schema{
          type: :string,
          enum: ~w(avg sum min max count last p50 p90 p99 increase),
          description: "default avg"
        },
        group_by: %Schema{
          type: :string,
          maxLength: 255,
          description: "a point attribute key, or service.name: one series per value (at most 10)"
        },
        filters: %Schema{
          type: :array,
          maxItems: 20,
          items: AttributeFilter.schema(),
          description: "point attributes (or service.name) that must equal these values"
        },
        from: %Schema{type: :string, format: :"date-time", description: "default 24 h ago"},
        to: %Schema{type: :string, format: :"date-time", description: "default now"},
        interval: %Schema{
          type: :string,
          enum: ~w(minute hour day),
          description:
            "bucket size (default by the window; one too fine for the window is coarsened)"
        }
      },
      required: [:env_id, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "otel_metrics.query",
    summary: "Query an OpenTelemetry metric as time series",
    description: """
    Aggregates one OTLP metric (names from otel_metrics.names) per time bucket in from/to (default the last 24
    hours; interval minute, hour or day, picked from the window when left out). aggregation: avg (default), sum, min,
    max, count, last, p50, p90, p99 or increase (a cumulative counter's rise per bucket, summed over series). For a
    histogram or summary the value is the mean (sum / count) and sum, count, min and max read its own fields.
    group_by an attribute key (or service.name) for one series per value, the 10 largest; filters keep points whose
    attributes equal the values. The result has the trends shape of insights.query: series with data buckets
    (value null where no point fell) and a total.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Query.Output,
    http: {:post, "/api/v1/environments/:env_id/otel/metrics/query"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "http.server.requests",
          aggregation: "increase",
          group_by: "http.route",
          from: "2026-11-20T10:00:00Z",
          to: "2026-11-20T12:00:00Z",
          interval: "hour"
        },
        output: %{
          kind: "trends",
          interval: "hour",
          timezone: "UTC",
          series: [
            %{
              series: 0,
              label: "/cart",
              event: "http.server.requests",
              math: "increase",
              breakdown: "/cart",
              total: 420,
              data: [
                %{bucket: "2026-11-20T10:00:00Z", ts: 1_763_632_800, value: 200},
                %{bucket: "2026-11-20T11:00:00Z", ts: 1_763_636_400, value: 220}
              ]
            }
          ],
          formula: nil,
          compare: nil,
          meta: %{query_ms: 12, cached: false}
        },
        note: "requests per hour by route"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    {from, to} = Common.window(input, 86_400)

    spec =
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id])
      |> Map.merge(%{from: from, to: to, filters: Enum.map(input.filters || [], &to_map/1)})

    Metrics.query(opts[:target].env_id, spec, Keyword.take(opts, [:conn, :database]))
  end

  defp to_map(%_{} = s), do: Map.from_struct(s)
  defp to_map(m), do: m
end
