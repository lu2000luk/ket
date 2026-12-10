defmodule Ket.Ops.Obs.LogQL do
  @moduledoc """
  Op `obs.logql` (21 §5.3.3): LogQL over the environment's OpenTelemetry logs and the product event and request
  streams. The Loki API under `/obs/v1/` (`KetWeb.Obs.Loki`) makes one call per request; REST, MCP and scripts
  call it directly.
  """

  alias Ket.Error
  alias Ket.Obs.{LogQL, Settings}
  alias OpenApiSpex.Schema

  @kinds ~w(query_range query labels label_values series stats)

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsLogqlInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        kind: %Schema{
          type: :string,
          enum: ["query_range", "query", "labels", "label_values", "series", "stats"],
          description: "default query_range"
        },
        query: %Schema{
          type: :string,
          maxLength: 8192,
          description:
            "LogQL (query_range, query); a selector narrowing labels, label_values and stats"
        },
        start: %Schema{type: :string, format: :"date-time", description: "default end - 1 h"},
        end: %Schema{type: :string, format: :"date-time", description: "default now"},
        time: %Schema{
          type: :string,
          format: :"date-time",
          description: "query: the instant, default now"
        },
        step_s: %Schema{
          type: :number,
          minimum: 0.001,
          description: "metric query_range: default range / 250"
        },
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 5000,
          description: "log lines, default 100"
        },
        direction: %Schema{
          type: :string,
          enum: ["backward", "forward"],
          description: "default backward"
        },
        label: %Schema{type: :string, maxLength: 256, description: "label_values: the label"},
        match: %Schema{
          type: :array,
          maxItems: 20,
          items: %Schema{type: :string, maxLength: 8192},
          description: "series: stream selectors"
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
      title: "ObsLogqlOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        result_type: %Schema{
          type: :string,
          nullable: true,
          description: "streams, matrix or vector"
        },
        streams: %Schema{
          type: :array,
          nullable: true,
          items: %Schema{
            type: :object,
            properties: %{
              labels: %Schema{type: :object},
              values: %Schema{
                type: :array,
                items: %Schema{type: :array, items: %Schema{type: :string}},
                description: "[unix ns as a string, line]"
              }
            }
          }
        },
        series: %Schema{
          type: :array,
          nullable: true,
          description: "metric queries",
          items: %Schema{
            type: :object,
            properties: %{
              labels: %Schema{type: :object},
              points: %Schema{
                type: :array,
                items: %Schema{type: :array, items: %Schema{type: :number}},
                description: "[unix ms, value]"
              }
            }
          }
        },
        labels: %Schema{type: :array, nullable: true, items: %Schema{type: :string}},
        values: %Schema{type: :array, nullable: true, items: %Schema{type: :string}},
        label_sets: %Schema{type: :array, nullable: true, items: %Schema{type: :object}},
        stats: %Schema{
          type: :object,
          nullable: true,
          properties: %{
            streams: %Schema{type: :integer},
            chunks: %Schema{type: :integer},
            entries: %Schema{type: :integer},
            bytes: %Schema{type: :integer}
          }
        },
        warnings: %Schema{type: :array, nullable: true, items: %Schema{type: :string}}
      }
    })
  end

  use Ket.Op,
    name: "obs.logql",
    summary: "Query logs with LogQL",
    description: """
    Runs LogQL over the environment's OpenTelemetry logs; {__ket__="events"} reads product events and
    {__ket__="requests"} kept request traces as log lines. kind query_range (default): log lines (newest first,
    limit) or metric series (step_s); query: a metric at one instant. Labels: service_name, severity_text, level,
    trace_id, event_name and every attribute with . as _. Supported: selectors = != =~ !~; line filters |= != |~ !~
    with or; | json, | logfmt (with parameters), label filters (strings, numbers, durations, bytes, and/or), |
    line_format {{.label}}, | label_format, | drop, | keep, | unwrap; count_over_time, rate, bytes_over_time,
    bytes_rate, sum/avg/min/max/first/last/stddev/stdvar/quantile_over_time; sum avg min max count stddev stdvar
    topk bottomk by/without; arithmetic and comparisons with numbers and vector(n). kind labels, label_values (label), series
    (match), stats. Anything else is invalid_input naming it.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/obs/logql"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query: ~s({service_name="checkout"} |= "declined" | json),
          limit: 100
        },
        output: %{
          kind: "query_range",
          result_type: "streams",
          warnings: [],
          streams: [
            %{
              labels: %{"service_name" => "checkout", "level" => "error", "reason" => "declined"},
              values: [["1793491200300000000", ~s({"reason":"declined","attempt":3})]]
            }
          ]
        },
        note: "checkout's declined payments, parsed"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query: ~s|sum by (level) (count_over_time({service_name="checkout"}[5m]))|,
          start: "2026-11-20T10:00:00Z",
          end: "2026-11-20T11:00:00Z",
          step_s: 300
        },
        output: %{
          kind: "query_range",
          result_type: "matrix",
          warnings: [],
          series: [%{labels: %{"level" => "error"}, points: [[1_795_168_800_000, 4]]}]
        },
        note: "log lines per level every 5 minutes"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env
    settings = Settings.of(env)
    kind = input.kind || "query_range"
    to = input.end || DateTime.utc_now()
    from = input.start || DateTime.add(to, -3600, :second)
    mask? = not Ket.Authz.can?(actor, "pii:read", opts[:target])

    q_opts =
      Keyword.take(opts, [:conn, :database]) ++
        [
          mask_pii: mask?,
          masked_keys: if(mask?, do: opts[:mask_pii] || MapSet.new(), else: MapSet.new()),
          timeout: settings["timeout_s"] * 1000
        ]

    with true <- kind in @kinds || {:error, Error.new(:invalid_input, "unknown kind")},
         :ok <- Ket.Obs.Access.range(settings, from, to) do
      run(kind, env.id, input, %{window: %{from: from, to: to}, settings: settings}, q_opts)
    end
  end

  defp run(kind, env_id, input, ctx, q_opts) when kind in ["query_range", "query"] do
    params = %{
      mode: if(kind == "query", do: :instant, else: :range),
      window: ctx.window,
      time: input.time,
      step_ms: input.step_s && max(round(input.step_s * 1000), 1),
      limit: min(input.limit || 100, ctx.settings["max_lines"]),
      direction: if(input.direction == "forward", do: :forward, else: :backward),
      max_series: ctx.settings["max_series"],
      max_points: ctx.settings["max_points"],
      max_range_days: ctx.settings["max_range_days"]
    }

    with {:ok, query} <- need(input.query, "query"),
         {:ok, res} <- LogQL.query(env_id, query, params, q_opts) do
      {:ok, Map.put(out(res), :kind, kind)}
    end
  end

  defp run("labels", env_id, input, ctx, q_opts) do
    with {:ok, labels} <- LogQL.labels(env_id, %{window: ctx.window, query: input.query}, q_opts),
         do: {:ok, %{kind: "labels", labels: labels}}
  end

  defp run("label_values", env_id, input, ctx, q_opts) do
    with {:ok, label} <- need(input.label, "label"),
         {:ok, values} <-
           LogQL.label_values(env_id, label, %{window: ctx.window, query: input.query}, q_opts),
         do: {:ok, %{kind: "label_values", values: values}}
  end

  defp run("series", env_id, input, ctx, q_opts) do
    with {:ok, match} <- need_list(input.match),
         {:ok, sets} <- LogQL.series(env_id, match, ctx.window, q_opts),
         do: {:ok, %{kind: "series", label_sets: sets}}
  end

  defp run("stats", env_id, input, ctx, q_opts) do
    with {:ok, query} <- need(input.query, "query"),
         {:ok, stats} <- LogQL.stats(env_id, query, ctx.window, q_opts),
         do: {:ok, %{kind: "stats", stats: stats}}
  end

  defp need(v, _name) when is_binary(v) and v != "", do: {:ok, v}
  defp need(_v, name), do: {:error, Error.new(:invalid_input, "#{name} is required")}

  defp need_list([_ | _] = l), do: {:ok, l}
  defp need_list(_), do: {:error, Error.new(:invalid_input, "match is required")}

  defp out(%{result_type: "streams"} = r) do
    %{
      result_type: "streams",
      warnings: r.warnings,
      streams:
        Enum.map(r.streams, fn s ->
          %{
            labels: s.labels,
            values: Enum.map(s.values, fn {ns, line} -> [Integer.to_string(ns), line] end)
          }
        end)
    }
  end

  defp out(r) do
    %{
      result_type: r.result_type,
      warnings: r.warnings,
      series:
        Enum.map(r.series, fn s ->
          %{labels: s.labels, points: Enum.map(s.points, &Tuple.to_list/1)}
        end)
    }
  end
end
