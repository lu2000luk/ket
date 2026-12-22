defmodule Ket.Ops.Obs.Tile do
  @moduledoc "Op `obs.tile` (21 §7, #410): one observability dashboard tile's data."
  alias Ket.Insights.ObsTiles
  alias Ket.Obs.{Access, Settings, Tiles}
  alias Ket.Ops.Obs.Common
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsTileInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        type: %Schema{
          type: :string,
          enum: [
            "trace_stats",
            "trace_list",
            "log_volume",
            "log_stream",
            "metric",
            "web_vitals",
            "node_status",
            "top_processes"
          ]
        },
        config: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "the tile's config: source (all, local or a source name); trace_stats/trace_list: service, " <>
              "span_name, status, min_duration_ms, max_duration_ms, breakdown (none, service, span_name, " <>
              "source), order (latest, slowest), limit, or traceql; log_volume/log_stream: service, " <>
              "min_severity, contains, breakdown (severity, service, source, none), limit, or logql; metric: " <>
              "name, matchers, aggregation, by, or promql, or queries [{lang (promql, logql, traceql), " <>
              "query, legend}], signal (otel, or krm for node metrics); legend names query series from " <>
              "their labels ({{instance}}); web_vitals: " <>
              "page, device, country; node_status: monitor, state, label; top_processes: monitor, by " <>
              "(cpu, memory), limit"
        },
        from_ms: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 253_402_300_799_999,
          description: "unix ms (default: an hour before to_ms)"
        },
        to_ms: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 253_402_300_799_999,
          description: "unix ms (default: now)"
        },
        step_s: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 86_400,
          description: "bucket size (default ~ 120 buckets)"
        },
        params: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "dashboard params filling ${name} (in query text also $name) in the config; query text also " <>
              "takes Grafana's $__interval, $__rate_interval, $__range and $__auto"
        },
        timeout_ms: %Schema{type: :integer, minimum: 100, maximum: 60_000}
      },
      required: [:env_id, :type],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsTileOutput",
      type: :object,
      properties: %{
        type: %Schema{type: :string},
        result: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "trace_stats: groups [{key, source, sampled, points [[t_ms, count, errors, p50, p95, p99]]}] and " <>
              "totals, or series (TraceQL); trace_list: traces; log_volume: groups [{key, source, sampled, " <>
              "points [[t_ms, count]]}], or series (LogQL); log_stream: logs; metric: series [{labels, legend?, " <>
              "points [[t_ms, value]]}]; " <>
              "web_vitals: vitals [{name, p75, count, good, poor, rating}]; node_status: monitors [{id, " <>
              "name, state, last_seen_at, ...}]; top_processes: processes [{monitor, pid, name, cpu, memory}]"
        },
        sources: %Schema{type: :array, items: Common.SourceStatus},
        partial: %Schema{type: :boolean},
        step_s: %Schema{type: :integer}
      }
    })
  end

  use Ket.Op,
    name: "obs.tile",
    summary: "Run an observability dashboard tile",
    description: """
    Answers one trace, log, metric or web vitals tile of a dashboard over a time range: trace_stats (rate,
    errors and p50/p95/p99 latency per bucket, by a breakdown, or a TraceQL metrics query), trace_list (latest
    or slowest traces, or a TraceQL search), log_volume (log counts per bucket by severity, service or source, or
    LogQL), log_stream (latest log lines, or LogQL), metric (an OTel metric by name with matchers, PromQL or
    several queries; signal krm: a node metric), web_vitals (p75 of LCP, INP, CLS, FCP and TTFB with ratings), node_status (KRM
    monitors with state and last seen) and top_processes (the busiest processes of the nodes). source picks
    Ket's own data (local), one federated source or all; aggregates are exact on local data and sampled from
    searches (sampled: true). ${name} is filled from params. Without pii:read names, bodies and attributes are masked.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/obs/tile"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          type: "trace_stats",
          config: %{"service" => "${service}", "breakdown" => "none"},
          from_ms: 1_795_000_000_000,
          to_ms: 1_795_000_120_000,
          step_s: 60,
          params: %{"service" => "checkout"}
        },
        output: %{
          type: "trace_stats",
          result: %{
            "breakdown" => "none",
            "groups" => [
              %{
                "key" => "",
                "source" => "local",
                "sampled" => false,
                "points" => [
                  [1_795_000_000_000, 120, 3, 41.0, 180.0, 420.0],
                  [1_795_000_060_000, 98, 0, 39.0, 160.0, 310.0]
                ]
              }
            ],
            "totals" => %{
              "count" => 218,
              "errors" => 3,
              "p50" => 40.0,
              "p95" => 172.0,
              "p99" => 390.0,
              "sampled" => false
            }
          },
          sources: [Common.status_example("local", "local", "ket", 218)],
          partial: false,
          step_s: 60
        },
        note: "RED of one service over two minutes"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    settings = Settings.of(t.env)
    to = input.to_ms || System.system_time(:millisecond)
    from = input.from_ms || to - 3_600_000
    mask? = not Ket.Authz.can?(actor, "pii:read", t)
    config = stringify(input.config || %{})

    with :ok <- ObsTiles.check(input.type, config),
         :ok <- range(settings, input.type, from, to),
         {:ok, r} <-
           Tiles.run(
             t,
             input.type,
             config,
             %{
               from_ms: from,
               to_ms: to,
               step_s: input.step_s,
               vars: stringify(input.params || %{})
             },
             mask: Common.mask(actor, t),
             read_opts: Common.read_opts(actor, opts) ++ [timeout: settings["timeout_s"] * 1000],
             timeout_ms: input.timeout_ms,
             limits: %{
               max_series: settings["max_series"],
               max_points: settings["max_points"],
               max_range_days: settings["max_range_days"]
             },
             query_opts:
               Keyword.take(opts, [:conn, :database]) ++
                 [
                   mask_pii: mask?,
                   masked_keys:
                     if(mask?, do: opts[:mask_pii] || MapSet.new(), else: MapSet.new()),
                   timeout: settings["timeout_s"] * 1000
                 ]
           ) do
      {:ok, atomize(r)}
    end
  end

  # every tile reads Ket's tables under the query APIs' range limits (metrics: the longer one)
  defp range(settings, type, from, to) do
    limit = if type == "metric", do: "max_metrics_range_days", else: "max_range_days"

    if from >= to,
      do: {:error, Ket.Error.new(:invalid_input, "from_ms must be before to_ms")},
      else: Access.range(settings, ms(from), ms(to), limit)
  end

  defp atomize(r),
    do: %{
      type: r["type"],
      result: r["result"],
      sources: Enum.map(r["sources"], &Common.source/1),
      partial: r["partial"],
      step_s: r["step_s"]
    }

  defp ms(n), do: DateTime.from_unix!(n, :millisecond)

  defp stringify(m), do: m |> Jason.encode!() |> Jason.decode!()
end
