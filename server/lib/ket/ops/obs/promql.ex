defmodule Ket.Ops.Obs.PromQL do
  @moduledoc """
  Op `obs.promql` (21 §5.3.4, 26 §15.4): PromQL over the environment's OpenTelemetry and KRM metrics. The Prometheus API under
  `/obs/v1/` (`KetWeb.Obs`) makes one call per request, remote read included; REST, MCP and scripts call it
  directly.
  """

  alias Ket.Error
  alias Ket.Obs.{Access, PromQL, Settings}
  alias Ket.Obs.PromQL.Num
  alias OpenApiSpex.Schema

  @kinds ~w(query query_range series labels label_values metadata read exemplars format_query)

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    @matcher %Schema{
      type: :object,
      properties: %{
        name: %Schema{type: :string, maxLength: 512},
        op: %Schema{type: :string, enum: ["=", "!=", "=~", "!~"]},
        value: %Schema{type: :string, maxLength: 4096}
      },
      required: [:name, :op, :value]
    }

    OpenApiSpex.schema(%{
      title: "ObsPromqlInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        kind: %Schema{
          type: :string,
          enum: [
            "query",
            "query_range",
            "series",
            "labels",
            "label_values",
            "metadata",
            "read",
            "exemplars",
            "format_query"
          ],
          description: "default query"
        },
        query: %Schema{
          type: :string,
          maxLength: 16_384,
          description: "PromQL (query, query_range, exemplars, format_query)"
        },
        time: %Schema{type: :string, format: :"date-time", description: "query: default now"},
        start: %Schema{type: :string, format: :"date-time", description: "default end - 1 h"},
        end: %Schema{type: :string, format: :"date-time", description: "default now"},
        step_s: %Schema{
          type: :number,
          minimum: 0.001,
          description: "query_range: default ~ 1/100 of the range"
        },
        lookback_s: %Schema{
          type: :number,
          minimum: 1,
          maximum: 86_400,
          description: "instant selectors' lookback, default 300"
        },
        match: %Schema{
          type: :array,
          maxItems: 100,
          items: %Schema{type: :string, maxLength: 4096},
          description: "series selectors (series, labels, label_values)"
        },
        label: %Schema{type: :string, maxLength: 512, description: "label_values: the label"},
        metric: %Schema{type: :string, maxLength: 512, description: "metadata: one metric"},
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 10_000,
          description: "metadata: families"
        },
        queries: %Schema{
          type: :array,
          maxItems: 100,
          description: "read: remote read queries",
          items: %Schema{
            type: :object,
            properties: %{
              start_ms: %Schema{type: :integer},
              end_ms: %Schema{type: :integer},
              matchers: %Schema{type: :array, maxItems: 64, items: @matcher}
            },
            required: [:start_ms, :end_ms, :matchers]
          }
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
      title: "ObsPromqlOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        result_type: %Schema{
          type: :string,
          nullable: true,
          description: "query, query_range: vector, matrix, scalar or string"
        },
        result: %Schema{
          nullable: true,
          description:
            "query, query_range: as the Prometheus API's data.result (values are strings: \"NaN\", \"+Inf\")"
        },
        warnings: %Schema{type: :array, nullable: true, items: %Schema{type: :string}},
        data: %Schema{
          type: :array,
          nullable: true,
          items: %Schema{type: :string},
          description: "labels, label_values"
        },
        series: %Schema{
          type: :array,
          nullable: true,
          items: %Schema{type: :object},
          description: "series: label sets"
        },
        metadata: %Schema{
          type: :object,
          nullable: true,
          description: "metadata: family => [{type, help, unit}]"
        },
        exemplars: %Schema{
          type: :array,
          nullable: true,
          items: %Schema{type: :object},
          description: "exemplars: always empty (Ket stores none)"
        },
        formatted: %Schema{type: :string, nullable: true, description: "format_query: the query"},
        results: %Schema{
          type: :array,
          nullable: true,
          description: "read: per query, its series",
          items: %Schema{
            type: :object,
            properties: %{
              series: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  properties: %{
                    labels: %Schema{type: :object},
                    samples: %Schema{
                      type: :array,
                      items: %Schema{type: :array, items: %Schema{}},
                      description: "[unix ms, value string]"
                    }
                  }
                }
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "obs.promql",
    summary: "Query metrics with PromQL",
    description: """
    Runs PromQL over the environment's OpenTelemetry and KRM node metrics. Names follow the OTel to Prometheus
    rules (. as _, unit suffix, _total on counters; histograms as _bucket with le, _sum, _count); job is the service,
    point attributes are labels. KRM series have job="krm", monitor and instance (the monitor name) and their
    labels; they are read at the rollup resolution matching step. kind query (instant, at time) or query_range (start, end, step_s) answer like the
    Prometheus API's data. Supported: selectors with = != =~ !~, offset, @; rate irate increase delta idelta resets
    changes deriv, *_over_time; sum avg min max count stddev stdvar group topk bottomk quantile count_values with
    by/without; arithmetic and comparisons (bool), on/ignoring one-to-one matching, and or unless;
    histogram_quantile, abs ceil floor round clamp* sqrt exp ln, time vector scalar label_join label_replace sort*
    absent. Subqueries, predict_linear, holt_winters, group_left/right and native histogram functions are
    invalid_input naming them. kind series, labels, label_values (match selectors), metadata, read (remote read),
    exemplars (empty), format_query.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/obs/promql"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query: "sum by (http_route) (rate(http_server_requests_total[5m]))",
          time: "2026-11-20T10:00:00Z"
        },
        output: %{
          kind: "query",
          result_type: "vector",
          warnings: [],
          result: [%{metric: %{"http_route" => "/cart"}, value: [1_795_168_800, "1.25"]}]
        },
        note: "requests per second by route"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          kind: "query_range",
          query:
            "histogram_quantile(0.95, sum by (le) (rate(http_server_duration_milliseconds_bucket[5m])))",
          start: "2026-11-20T10:00:00Z",
          end: "2026-11-20T10:02:00Z",
          step_s: 60
        },
        output: %{
          kind: "query_range",
          result_type: "matrix",
          warnings: [],
          result: [
            %{
              metric: %{},
              values: [[1_795_168_800, "48.5"], [1_795_168_860, "47"], [1_795_168_920, "51.25"]]
            }
          ]
        },
        note: "p95 request duration every minute"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env
    settings = Settings.of(env)
    kind = input.kind || "query"
    mask? = not Ket.Authz.can?(actor, "pii:read", opts[:target])

    q_opts =
      Keyword.take(opts, [:conn, :database]) ++
        [
          mask_pii: mask?,
          masked_keys: if(mask?, do: opts[:mask_pii] || MapSet.new(), else: MapSet.new()),
          timeout: settings["timeout_s"] * 1000
        ]

    to = input.end || DateTime.utc_now()
    from = input.start || DateTime.add(to, -3600, :second)

    with true <- kind in @kinds || {:error, Error.new(:invalid_input, "unknown kind")},
         :ok <- Access.range(settings, from, to, "max_metrics_range_days") do
      ctx = %{
        window: %{from: ms(from), to: ms(to)},
        settings: settings,
        lookback: lookback(input)
      }

      run(kind, env.id, input, ctx, q_opts)
    end
  end

  defp lookback(%{lookback_s: s}) when is_number(s), do: round(s * 1000)
  defp lookback(_input), do: PromQL.lookback()

  defp run("query", env_id, input, ctx, q_opts) do
    params = %{
      time: ms(input.time || DateTime.utc_now()),
      lookback: ctx.lookback,
      max_series: ctx.settings["max_series"],
      max_range_ms: ctx.settings["max_metrics_range_days"] * 86_400_000
    }

    with {:ok, q} <- need(input.query, "query"),
         {:ok, res} <- PromQL.query(env_id, q, params, q_opts),
         do: {:ok, Map.put(res, :kind, "query")}
  end

  defp run("query_range", env_id, input, ctx, q_opts) do
    %{from: from, to: to} = ctx.window

    params = %{
      start: from,
      end: to,
      step: step(input.step_s, to - from),
      lookback: ctx.lookback,
      max_series: ctx.settings["max_series"],
      max_range_ms: ctx.settings["max_metrics_range_days"] * 86_400_000,
      max_points: ctx.settings["max_points"]
    }

    with {:ok, q} <- need(input.query, "query"),
         {:ok, res} <- PromQL.query_range(env_id, q, params, q_opts),
         do: {:ok, Map.put(res, :kind, "query_range")}
  end

  defp run("series", env_id, input, ctx, q_opts) do
    with {:ok, matches} <- matches(input.match),
         {:ok, series} <- PromQL.series(env_id, matches, ctx.window, q_opts),
         do: {:ok, %{kind: "series", series: series}}
  end

  defp run("labels", env_id, input, ctx, q_opts) do
    with {:ok, names} <- PromQL.labels(env_id, input.match || [], ctx.window, q_opts),
         do: {:ok, %{kind: "labels", data: names}}
  end

  defp run("label_values", env_id, input, ctx, q_opts) do
    with {:ok, label} <- need(input.label, "label"),
         {:ok, values} <-
           PromQL.label_values(env_id, label, input.match || [], ctx.window, q_opts),
         do: {:ok, %{kind: "label_values", data: values}}
  end

  defp run("metadata", env_id, input, _ctx, q_opts) do
    to = ms(input.end || DateTime.utc_now())
    from = if input.start, do: ms(input.start), else: to - 7 * 86_400_000

    with {:ok, meta} <-
           PromQL.metadata(
             env_id,
             input.metric,
             %{from: from, to: to},
             [limit: input.limit] ++ q_opts
           ),
         do: {:ok, %{kind: "metadata", metadata: meta}}
  end

  defp run("read", env_id, input, ctx, q_opts) do
    with {:ok, queries} <- read_queries(input.queries, ctx.settings),
         {:ok, results} <-
           PromQL.read(env_id, queries, [max_series: ctx.settings["max_series"]] ++ q_opts) do
      {:ok,
       %{
         kind: "read",
         results:
           Enum.map(results, fn series ->
             %{
               series:
                 Enum.map(series, fn s ->
                   %{
                     labels: Map.new(s.labels),
                     samples: Enum.map(s.samples, fn {t, v} -> [t, Num.format(v)] end)
                   }
                 end)
             }
           end)
       }}
    end
  end

  defp run("exemplars", _env_id, input, _ctx, _q_opts) do
    with {:ok, q} <- need(input.query, "query"),
         {:ok, _ast} <- PromQL.Parser.parse(q),
         do: {:ok, %{kind: "exemplars", exemplars: []}}
  end

  # shortcut: echoes the trimmed query once it parses; print the AST when a formatter is needed
  defp run("format_query", _env_id, input, _ctx, _q_opts) do
    with {:ok, q} <- need(input.query, "query"),
         {:ok, _ast} <- PromQL.Parser.parse(q),
         do: {:ok, %{kind: "format_query", formatted: String.trim(q)}}
  end

  defp read_queries(nil, _settings),
    do: {:error, Error.new(:invalid_input, "queries is required")}

  defp read_queries(queries, settings) do
    max_ms = settings["max_metrics_range_days"] * 86_400_000

    queries
    |> Enum.map(fn q ->
      {q.start_ms, q.end_ms, Enum.map(q.matchers, &{&1.name, &1.op, &1.value})}
    end)
    |> Enum.reduce_while({:ok, []}, fn {s, e, ms}, {:ok, acc} ->
      cond do
        e < s ->
          {:halt, {:error, Error.new(:invalid_input, "end_ms must not be before start_ms")}}

        e - s > max_ms ->
          {:halt,
           {:error,
            Error.new(
              :invalid_input,
              "the range is longer than #{settings["max_metrics_range_days"]} days"
            )}}

        true ->
          {:cont, {:ok, [%{start_ms: s, end_ms: e, matchers: ms} | acc]}}
      end
    end)
    |> case do
      {:ok, qs} -> {:ok, Enum.reverse(qs)}
      error -> error
    end
  end

  defp matches(list) when is_list(list) and list != [], do: {:ok, list}
  defp matches(_), do: {:error, Error.new(:invalid_input, "no match[] parameter provided")}

  # ~ 100 points by default, never under 1 s
  defp step(nil, span), do: max(div(span, 100), 1000)
  defp step(s, _span), do: max(round(s * 1000), 1)

  defp need(v, _name) when is_binary(v) and v != "", do: {:ok, v}
  defp need(_v, name), do: {:error, Error.new(:invalid_input, "#{name} is required")}

  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)
end
