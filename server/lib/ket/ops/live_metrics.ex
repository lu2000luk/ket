defmodule Ket.Ops.LiveMetrics.Stream do
  @moduledoc """
  Op `live_metrics.stream` (26 §16.1, #558): authorizes a live metric stream of an environment and returns its
  checked subscriptions. The stream itself is `GET /api/v1/environments/:env_id/live/metrics` (Server-Sent Events,
  `KetWeb.LiveMetrics`), which runs this Op at connect and on every heartbeat; it is the stream live boards draw.
  """

  alias Ket.Error
  alias Ket.Live.Spec
  alias OpenApiSpex.Schema

  @max_subs 50
  # window_s / step_s: the points a client holds per series (Ket.Insights.Dashboards checks the same)
  @max_buckets 1000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LiveMetricsStreamInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        subs: %Schema{
          type: :array,
          maxItems: 50,
          items: %Schema{
            type: :object,
            additionalProperties: false,
            properties: %{
              id: %Schema{type: :string, description: "the tile id frames carry"},
              source: %Schema{type: :string, enum: ["krm", "otel"]},
              metric: %Schema{type: :string},
              matchers: %Schema{
                type: :array,
                items: %Schema{type: :array, items: %Schema{type: :string}},
                description: "[label, op, value], op = != =~ !~ (=~ takes a|b alternatives)"
              },
              by: %Schema{type: :array, items: %Schema{type: :string}},
              agg: %Schema{
                type: :string,
                enum: ["avg", "min", "max", "sum", "count", "last", "p95"]
              }
            },
            required: [:id, :source, :metric]
          },
          description: "the series to stream, one per tile (as JSON text in the query string)"
        },
        step_s: %Schema{type: :integer, minimum: 1, maximum: 60, default: 5},
        window_s: %Schema{
          type: :integer,
          minimum: 60,
          maximum: 21_600,
          default: 900,
          description:
            "the backfill on join (and after a reconnect), and how long buckets are kept"
        },
        status: %Schema{
          type: :boolean,
          description: "also stream KRM monitor state changes (node status tiles)"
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
      title: "LiveMetricsFrame",
      description: """
      SSE events: `backfill` once per subscription on join ({id, step_s, series [{labels, points [[t_ms, v]]}]}),
      then `points` every step with the buckets that changed ({tiles [{id, series}]}, a client replaces a point
      of the same t_ms), `status` for monitor state changes ({monitor_id, name, from, to, reason}), `error`
      before the stream ends.
      """,
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        step_s: %Schema{type: :integer},
        series: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
        tiles: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}}
      }
    })
  end

  use Ket.Op,
    name: "live_metrics.stream",
    summary: "Stream live metrics of an environment",
    description: """
    Opens a live metric stream (Server-Sent Events), what live boards draw: for each subscription (an id, source
    krm for node metrics or otel for OTLP metrics, a metric name, matchers [label, op, value], by labels and an
    aggregation avg, min, max, sum, count, last or p95) a backfill of the last window_s seconds, then one frame
    every step_s seconds (1..60) with the buckets that changed, merged across Ket's nodes. status adds KRM
    monitor state changes. Grouping OTel metrics by attributes other than service.name needs pii:read. At most
    50 subscriptions per stream and 200 per environment. A stream, so it is not available to models.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/live/metrics"},
    risk: :read,
    toolset: :events,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          subs: [
            %{
              id: "cpu",
              source: "krm",
              metric: "system.cpu.load_average.1m",
              matchers: [["monitor", "=~", "krm_01h455vb4pex5vsknk084sn02q"]],
              by: ["monitor"],
              agg: "avg"
            }
          ],
          step_s: 5,
          window_s: 900
        },
        output: %{
          id: "cpu",
          step_s: 5,
          series: [
            %{
              labels: %{"monitor" => "krm_01h455vb4pex5vsknk084sn02q"},
              points: [[1_795_000_000_000, 0.42], [1_795_000_005_000, 0.47]]
            }
          ]
        },
        note: "the backfill frame of one node's load"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    step = input.step_s || 5
    window = input.window_s || 900

    with :ok <- buckets(window, step),
         {:ok, subs} <- subs(input.subs || [], step),
         :ok <- pii(actor, subs, opts[:target]) do
      {:ok,
       %{
         env_id: opts[:target].env_id,
         subs: subs,
         step_s: step,
         window_s: window,
         status: input.status == true
       }}
    end
  end

  defp buckets(window, step) when div(window, step) > @max_buckets,
    do:
      {:error,
       Error.new(:invalid_input, "window_s / step_s is at most #{@max_buckets} points per series")}

  defp buckets(_window, _step), do: :ok

  defp subs(list, _step) when length(list) > @max_subs,
    do: {:error, Error.new(:invalid_input, "at most #{@max_subs} subscriptions per stream")}

  defp subs(list, step) do
    Enum.reduce_while(list, {:ok, []}, fn s, {:ok, acc} ->
      case Spec.check(stringify(s), step) do
        {:ok, sub} -> {:cont, {:ok, [sub | acc]}}
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, acc} -> unique(Enum.reverse(acc))
      err -> err
    end
  end

  # OTLP attributes may hold personal data: grouping OTel series by them shows their values (21 §5.2)
  defp pii(actor, subs, target) do
    if Enum.any?(subs, &(&1.source == "otel" and &1.spec.by -- ["service.name"] != [])) and
         not Ket.Authz.can?(actor, "pii:read", target),
       do: {:error, Error.new(:forbidden, "grouping OTel metrics by attributes needs pii:read")},
       else: :ok
  end

  defp unique(subs) do
    if length(Enum.uniq_by(subs, & &1.id)) == length(subs),
      do: {:ok, subs},
      else: {:error, Error.new(:invalid_input, "subscription ids are unique")}
  end

  defp stringify(m), do: m |> Jason.encode!() |> Jason.decode!()
end

defmodule Ket.Ops.LiveMetrics.VariableValues do
  @moduledoc "Op `dashboards.variable_values` (26 §16.2, #558): the values of a `$monitor` or `$label` variable."

  alias Ket.Error
  alias Ket.Krm.Read
  alias Ket.Obs.{LogQL, PromQL}
  alias OpenApiSpex.Schema

  @label_window_s 86_400

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DashboardsVariableValuesInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        kind: %Schema{
          type: :string,
          enum: ["krm_monitor", "krm_label", "prom_label", "loki_label"]
        },
        metric: %Schema{type: :string, maxLength: 256, description: "krm_label: the metric"},
        label: %Schema{
          type: :string,
          maxLength: 256,
          description: "krm_label, prom_label, loki_label: the label"
        },
        query: %Schema{
          type: :string,
          maxLength: 4096,
          description:
            "prom_label, loki_label: the series or stream selector whose values are listed (default: all)"
        }
      },
      required: [:env_id, :kind],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DashboardsVariableValuesOutput",
      type: :object,
      properties: %{
        values: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              value: %Schema{type: :string},
              label: %Schema{type: :string},
              state: %Schema{type: :string, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "dashboards.variable_values",
    summary: "List the values of a dashboard variable",
    description: """
    The values a dashboard param with a source can take: krm_monitor lists the environment's KRM monitors (value
    the krm_ id, label the name, with their state), krm_label the values of one label of a KRM metric from the
    series catalog, prom_label and loki_label the values of a label of the metrics (PromQL names) or logs of the
    last 24 hours that `query` selects (at most 1000, sorted). Node boards use them for their $monitor and $target
    variables, imported Grafana dashboards for label_values().
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/dashboards/variable-values"},
    pii_output: true,
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", kind: "krm_monitor"},
        output: %{
          values: [
            %{value: "krm_01h455vb4pex5vsknk084sn02q", label: "web-1", state: "online"}
          ]
        },
        note: "the monitors of an environment"
      }
    ]

  @impl true
  # shortcut: the first 200 monitors by name (the page size); page here when a picker needs more
  def run(_actor, %{kind: "krm_monitor"}, opts) do
    with {:ok, {rows, _next}} <- Ket.Krm.list_monitors([opts[:target].env_id], limit: 200) do
      {:ok, %{values: Enum.map(rows, &%{value: &1.id, label: &1.name, state: &1.state})}}
    end
  end

  def run(_actor, %{kind: "krm_label", metric: m, label: l}, opts)
      when is_binary(m) and m != "" and is_binary(l) and l != "" do
    read = Keyword.take(opts, [:conn, :database])

    with {:ok, values} <- Read.label_values(opts[:target].env_id, m, l, read) do
      {:ok, %{values: Enum.map(values, &%{value: &1, label: &1, state: nil})}}
    end
  end

  def run(actor, %{kind: kind, label: l} = input, opts)
      when kind in ["prom_label", "loki_label"] and is_binary(l) and l != "" do
    q = input.query || ""
    now = DateTime.utc_now()
    window = %{from: DateTime.add(now, -@label_window_s), to: now}

    mask =
      if Ket.Authz.can?(actor, "pii:read", opts[:target]),
        do: [mask_pii: false],
        else: [mask_pii: true, masked_keys: opts[:mask_pii] || MapSet.new()]

    read = Keyword.take(opts, [:conn, :database]) ++ mask
    env = opts[:target].env_id

    with {:ok, values} <- label_values(kind, env, l, q, window, read) do
      {:ok,
       %{values: values |> Enum.take(1000) |> Enum.map(&%{value: &1, label: &1, state: nil})}}
    end
  end

  def run(_actor, %{kind: kind}, _opts) when kind in ["prom_label", "loki_label"],
    do: {:error, Error.new(:invalid_input, "#{kind} needs label")}

  def run(_actor, _input, _opts),
    do: {:error, Error.new(:invalid_input, "krm_label needs metric and label")}

  defp label_values("prom_label", env, l, q, window, read),
    do: PromQL.label_values(env, l, if(q == "", do: [], else: [q]), window, read)

  defp label_values("loki_label", env, l, q, window, read),
    do: LogQL.label_values(env, l, %{query: q, window: window}, read)
end
