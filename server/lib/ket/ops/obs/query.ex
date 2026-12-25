defmodule Ket.Ops.Obs.Query do
  @moduledoc "Op `obs.query` (21 §4.4, #400): a normalized observability query over the federation sources."
  alias Ket.Obs.Federation
  alias Ket.Obs.Query, as: Normalized
  alias Ket.Ops.Obs.Common
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsQueryInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        shape: %Schema{
          type: :string,
          enum: ["trace_get", "trace_search", "log_search", "metric_range", "labels"]
        },
        query: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "the shape's fields: trace_get {trace_id}; trace_search {service, span_name, status, min_duration_ms, " <>
              "max_duration_ms, attributes, limit, order: latest|slowest}; log_search {services, min_severity, " <>
              "max_severity, contains, regex, trace_id, attributes, limit, direction}; metric_range {name, " <>
              "matchers, aggregation, by, step_s}; labels {signal, name}; all take from_ms / to_ms (unix ms, " <>
              "default the last hour)"
        },
        sources: %Schema{
          type: :array,
          maxItems: 32,
          items: %Schema{type: :string, maxLength: 200},
          description:
            "source names from obs.sources (default: all; another environment of a Ket peer only by name)"
        },
        timeout_ms: %Schema{
          type: :integer,
          minimum: 100,
          maximum: 60_000,
          description: "per-source deadline (default 10000)"
        }
      },
      required: [:env_id, :shape],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsQueryOutput",
      type: :object,
      properties: %{
        shape: %Schema{type: :string},
        result: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "spans, traces, logs, series, names or values by shape; every item carries `source`"
        },
        sources: %Schema{type: :array, items: Common.SourceStatus},
        partial: %Schema{
          type: :boolean,
          description: "a source failed, timed out or applied a filter it cannot express"
        },
        cached: %Schema{type: :boolean}
      }
    })
  end

  use Ket.Op,
    name: "obs.query",
    summary: "Query traces, logs and metrics across federated sources",
    description: """
    Runs one normalized query (trace_get, trace_search, log_search, metric_range, labels) on Ket's own telemetry
    (source local) and every federated observability integration (Tempo, Jaeger, Zipkin, Loki, Prometheus, ...)
    of the environment at once, without copying. Each source answers in parallel under timeout_ms; one that fails
    or times out is listed in sources with its status and the others still answer (partial). Results are merged:
    a trace's spans by span id into one tree, searches by time and deduped, metric series kept apart with the
    label ket_source; every item carries source. Without pii:read, span names, attributes and log bodies are
    masked. Answers are cached for the environment's federation_cache_s. obs.sources lists the sources.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/obs/query"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          shape: "trace_get",
          query: %{trace_id: "5b8efff798038103d269b633813fc60c"}
        },
        output: %{
          shape: "trace_get",
          result: %{
            "spans" => [
              %{
                "trace_id" => "5b8efff798038103d269b633813fc60c",
                "span_id" => "eee19b7ec3c1b173",
                "parent_span_id" => nil,
                "name" => "GET /checkout",
                "kind" => "server",
                "status" => "ok",
                "service" => "web",
                "start_ns" => 1_795_000_000_000_000_000,
                "duration_ns" => 300_000_000,
                "attributes" => %{},
                "source" => "tempo"
              },
              %{
                "trace_id" => "5b8efff798038103d269b633813fc60c",
                "span_id" => "eee19b7ec3c1b174",
                "parent_span_id" => "eee19b7ec3c1b173",
                "name" => "POST /cart/checkout",
                "kind" => "server",
                "status" => "ok",
                "service" => "checkout",
                "start_ns" => 1_795_000_000_010_000_000,
                "duration_ns" => 250_000_000,
                "attributes" => %{},
                "source" => "local"
              }
            ]
          },
          sources: [
            Common.status_example("local", "local", "ket", 1),
            Common.status_example("tempo", "integration", "tempo", 1)
          ],
          partial: false,
          cached: false
        },
        note: "a trace split between Ket and Tempo"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, q} <- Normalized.new(input.shape, input.query || %{}) do
      out =
        Federation.query(t, q,
          sources: input.sources || "all",
          timeout_ms: input.timeout_ms,
          mask: Common.mask(actor, t),
          read_opts: Common.read_opts(actor, opts)
        )

      with {:ok, r} <- out, do: {:ok, Common.atomize(r)}
    end
  end
end
