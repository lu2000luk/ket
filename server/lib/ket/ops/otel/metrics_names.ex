defmodule Ket.Ops.Otel.MetricsNames do
  @moduledoc "Op `otel_metrics.names` (12 §6.4): the OpenTelemetry metrics an environment received."

  alias Ket.Otel.Metrics
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelMetricsNamesInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        q: %Schema{
          type: :string,
          maxLength: 255,
          description: "case-insensitive text in the name"
        },
        since: %Schema{
          type: :string,
          format: :"date-time",
          description: "seen since (default 7 days ago)"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelMetricsNamesOutput",
      type: :object,
      properties: %{
        metrics: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              kind: %Schema{type: :string, enum: ~w(gauge sum histogram exp_histogram summary)},
              unit: %Schema{type: :string},
              temporality: %Schema{
                type: :string,
                nullable: true,
                enum: ["delta", "cumulative", nil]
              },
              monotonic: %Schema{type: :boolean},
              services: %Schema{type: :array, items: %Schema{type: :string}},
              series: %Schema{type: :integer, description: "distinct attribute sets"},
              last_seen: %Schema{type: :string, format: :"date-time"},
              attribute_keys: %Schema{type: :array, items: %Schema{type: :string}}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "otel_metrics.names",
    summary: "List OpenTelemetry metric names",
    description: """
    Lists the metrics the environment received over OTLP (POST /otlp/v1/metrics) since `since` (default the last 7
    days), by name (at most 1000; q filters by name): kind (gauge, sum, histogram, exp_histogram, summary), unit,
    temporality, monotonic, the services that sent it, its series count, when it was last seen and its point
    attribute keys (for group_by and filters of otel_metrics.query).
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/otel/metrics"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", q: "http"},
        output: %{
          metrics: [
            %{
              name: "http.server.request.duration",
              kind: "histogram",
              unit: "s",
              temporality: "cumulative",
              monotonic: false,
              services: ["checkout"],
              series: 12,
              last_seen: "2026-11-20T10:00:00.000Z",
              attribute_keys: ["http.request.method", "http.response.status_code", "http.route"]
            }
          ]
        },
        note: "the HTTP metrics"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, metrics} <-
           Metrics.names(
             opts[:target].env_id,
             %{q: input.q, since: input.since},
             Keyword.take(opts, [:conn, :database])
           ),
         do: {:ok, %{metrics: metrics}}
  end
end
