defmodule Ket.Ops.Krm.MetricsCommon do
  @moduledoc false
  # shared fields, examples and helpers of the krm_metrics.* Ops (26 §13, §15, #554)
  alias Ket.Krm.Metrics
  alias Ket.Ops.Krm.Schemas
  alias OpenApiSpex.Schema

  def ids, do: Schemas.ids()

  def monitors,
    do: %Schema{
      type: :array,
      maxItems: 100,
      items: %Schema{type: :string},
      description: "monitors by `krm_` id, name or glob (`web-*`); default every monitor"
    }

  def labels,
    do: %Schema{
      type: :object,
      additionalProperties: %Schema{type: :string},
      description: "series labels that must equal these values (≤ 20)"
    }

  def ts(desc), do: %Schema{type: :string, format: :"date-time", description: desc}

  def lookback,
    do: %Schema{
      type: :integer,
      minimum: 1,
      maximum: 3600,
      description: "how far back the newest point may be, seconds (default 300)"
    }

  @doc false
  # `krm_` ids of monitor refs, nil for none; unknown refs are not_found
  def monitor_ids(_target, nil), do: {:ok, nil}

  def monitor_ids(target, refs) do
    with {:ok, ms} <- Metrics.resolve(target.env_id, refs),
         do: {:ok, Enum.map(ms, & &1.id)}
  end

  def read_opts(opts), do: Keyword.take(opts, [:conn, :database])

  def ms(nil), do: nil
  def ms(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond)

  def iso(nil), do: nil

  def iso(ms) when is_integer(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  def string_map(nil), do: nil
  def string_map(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  def table_row,
    do: %Schema{
      type: :object,
      properties: %{
        monitor_id: %Schema{type: :string},
        monitor: %Schema{type: :string, nullable: true},
        key: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string, nullable: true},
          description: "the labels the row is keyed by"
        },
        labels: %Schema{type: :object, description: "every label of its series"},
        ts: %Schema{type: :string, format: :"date-time", description: "its newest point"},
        metrics: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :number, nullable: true},
          description: "metric => newest value"
        }
      }
    }

  def table_rows(rows),
    do: Enum.map(rows, &Map.update!(&1, :ts, fn ts -> iso(ts) end))
end

defmodule Ket.Ops.Krm.MetricsCatalog do
  @moduledoc "Op `krm_metrics.catalog` (26 §4.3, §13): the KRM agent's metric catalog."
  alias Ket.Krm.Metrics
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input("KrmMetricsCatalogInput", %{
        collector: %Schema{
          type: :string,
          maxLength: 64,
          description: "only this collector's metrics"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmMetricsCatalogOutput",
      type: :object,
      properties: %{
        version: %Schema{type: :integer},
        collectors: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "name, description, default_enabled, platforms, filters, max_items"
        },
        metrics: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description:
            "name, collector, kind, unit, labels, default_interval_ms, platforms, prometheus, stability, description"
        },
        common_labels: %Schema{type: :array, items: %Schema{type: :string}}
      }
    })
  end

  use Ket.Op,
    name: "krm_metrics.catalog",
    summary: "List the metrics KRM agents collect",
    description: """
    The KetResourceMonitor metric catalog bundled with this Ket: its collectors (cpu, memory, disk, network, uptime,
    temperature, fds, self, …) with their default state, platforms and filter dimensions, and every metric with
    kind (gauge, counter, histogram), unit, labels, default interval, platforms, its Prometheus name and the
    semconv stability. Labels every series carries: common_labels (monitor, host.name) plus the monitor's static
    labels. collector narrows to one collector. The metrics an environment actually received: krm_metrics.names.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-metrics/catalog"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: C.ids().env_id, collector: "memory"},
        output: %{
          version: 1,
          collectors: [
            %{
              "name" => "memory",
              "default_enabled" => true,
              "platforms" => ["linux", "macos", "windows", "freebsd"]
            }
          ],
          metrics: [
            %{
              "name" => "system.memory.usage",
              "collector" => "memory",
              "kind" => "gauge",
              "unit" => "By",
              "labels" => ["state"],
              "prometheus" => "system_memory_usage_bytes"
            }
          ],
          common_labels: ["monitor", "host.name"]
        },
        note: "one collector"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    c = Metrics.catalog()

    keep = fn l, key ->
      if input.collector, do: Enum.filter(l, &(&1[key] == input.collector)), else: l
    end

    {:ok,
     %{
       version: c["version"],
       collectors: keep.(c["collectors"], "name"),
       metrics: keep.(c["metrics"], "collector"),
       common_labels: c["common_labels"]
     }}
  end
end

defmodule Ket.Ops.Krm.MetricsNames do
  @moduledoc "Op `krm_metrics.names` (26 §12.1, §13): the KRM metrics an environment received."
  alias Ket.Krm.Metrics
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.{MetricsCommon, Schemas}

    OpenApiSpex.schema(
      Schemas.input("KrmMetricsNamesInput", %{
        q: %Schema{
          type: :string,
          maxLength: 255,
          description: "case-insensitive text in the name"
        },
        monitors: MetricsCommon.monitors(),
        since: MetricsCommon.ts("seen since (default 7 days ago)")
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmMetricsNamesOutput",
      type: :object,
      properties: %{
        metrics: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              metric: %Schema{type: :string},
              kind: %Schema{type: :string},
              unit: %Schema{type: :string},
              series: %Schema{type: :integer},
              monitors: %Schema{type: :integer},
              last_seen: %Schema{type: :string, format: :"date-time"},
              catalog: %Schema{
                type: :object,
                nullable: true,
                description:
                  "the catalog entry (nil: exec, scrape, runtimes and other custom metrics)"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "krm_metrics.names",
    summary: "List the KRM metrics an environment received",
    description: """
    The metric names KRM agents of this environment sent since `since` (default 7 days ago), read from the series
    catalog: kind, unit, how many series and monitors, last seen, and the catalog entry when the metric is a
    built-in one. q filters by name, monitors (ids, names or globs) narrows to their series. At most 1000, by name.
    Labels of a metric: krm_metrics.labels; its series: krm_metrics.series; values: krm_metrics.query.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-metrics/names"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: C.ids().env_id, q: "filesystem"},
        output: %{
          metrics: [
            %{
              metric: "system.filesystem.utilization",
              kind: "gauge",
              unit: "1",
              series: 6,
              monitors: 3,
              last_seen: "2026-12-09T10:04:50Z",
              catalog: %{"collector" => "disk", "labels" => ["device", "mountpoint", "type"]}
            }
          ]
        },
        note: "disk usage on three hosts"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, ids} <- C.monitor_ids(target, input.monitors),
         {:ok, rows} <-
           Metrics.names(
             target.env_id,
             %{q: input.q, monitor_ids: ids, since: C.ms(input.since)},
             C.read_opts(opts)
           ) do
      {:ok, %{metrics: Enum.map(rows, &Map.update!(&1, :last_seen, fn t -> C.iso(t) end))}}
    end
  end
end

defmodule Ket.Ops.Krm.MetricsLabels do
  @moduledoc "Op `krm_metrics.labels` (26 §13, §14): label keys and values of KRM series."
  alias Ket.Krm.Metrics
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.{MetricsCommon, Schemas}

    OpenApiSpex.schema(
      Schemas.input("KrmMetricsLabelsInput", %{
        metric: %Schema{type: :string, maxLength: 255, description: "only this metric's series"},
        label: %Schema{
          type: :string,
          maxLength: 255,
          description: "list this label's values instead of keys"
        },
        q: %Schema{
          type: :string,
          maxLength: 255,
          description: "values: case-insensitive text in the value"
        },
        monitors: MetricsCommon.monitors(),
        since: MetricsCommon.ts("seen since (default 7 days ago)")
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmMetricsLabelsOutput",
      type: :object,
      properties: %{
        label: %Schema{
          type: :string,
          nullable: true,
          description: "the label whose values these are"
        },
        values: %Schema{type: :array, items: %Schema{type: :string}}
      }
    })
  end

  use Ket.Op,
    name: "krm_metrics.labels",
    summary: "List KRM label keys or values",
    description: """
    Label keys of the environment's KRM series (of one metric with `metric`), or with `label` that label's values,
    read from the series catalog (no scan of samples), for filters, group_by and alert rule autocomplete. monitor
    is always a key (the monitor's name; filter by monitors). At most 1000, sorted; q filters values.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-metrics/labels"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{
          env_id: C.ids().env_id,
          metric: "system.filesystem.utilization",
          label: "mountpoint"
        },
        output: %{label: "mountpoint", values: ["/", "/data"]},
        note: "mounts with a disk usage series"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, ids} <- C.monitor_ids(target, input.monitors),
         {:ok, values} <-
           Metrics.labels(
             target.env_id,
             %{
               metric: input.metric,
               label: input.label,
               q: input.q,
               monitor_ids: ids,
               since: C.ms(input.since)
             },
             C.read_opts(opts)
           ),
         do: {:ok, %{label: input.label, values: values}}
  end
end

defmodule Ket.Ops.Krm.MetricsSeries do
  @moduledoc "Op `krm_metrics.series` (26 §12.1, §13): the series of the KRM series catalog."
  alias Ket.Krm.Metrics
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.{MetricsCommon, Schemas}
    alias Ket.Ops.Page

    OpenApiSpex.schema(
      Schemas.input(
        "KrmMetricsSeriesInput",
        Map.merge(Page.input(), %{
          metric: %Schema{type: :string, maxLength: 255, description: "only this metric"},
          monitors: MetricsCommon.monitors(),
          labels: MetricsCommon.labels(),
          since: MetricsCommon.ts("seen since (default 7 days ago)")
        })
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "KrmMetricsSeriesOutput",
      type: :object,
      properties: %{
        series: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              monitor_id: %Schema{type: :string},
              monitor: %Schema{type: :string, nullable: true},
              metric: %Schema{type: :string},
              series_hash: %Schema{
                type: :string,
                description: "SipHash-1-3 of the name and labels, decimal"
              },
              labels: %Schema{type: :object, additionalProperties: %Schema{type: :string}},
              kind: %Schema{type: :string},
              unit: %Schema{type: :string},
              first_seen: %Schema{type: :string, format: :"date-time"},
              last_seen: %Schema{type: :string, format: :"date-time"}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "krm_metrics.series",
    summary: "List KRM series",
    description: """
    Series (a metric plus a label set, one monitor each) of the environment's KRM catalog seen since `since`
    (default 7 days ago), by monitor and series hash, paged with limit/after: monitor, metric, labels (without
    monitor), kind, unit, first and last seen. Narrow with metric, monitors (ids, names or globs) and labels
    (equal values). Points of a series: krm_metrics.query.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-metrics/series"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{
          env_id: C.ids().env_id,
          metric: "system.filesystem.utilization",
          monitors: ["web-1"]
        },
        output: %{
          series: [
            %{
              monitor_id: C.ids().monitor_id,
              monitor: "web-1",
              metric: "system.filesystem.utilization",
              series_hash: "9113271400871206441",
              labels: %{"mountpoint" => "/", "device" => "sda1", "host.name" => "web-1"},
              kind: "gauge",
              unit: "1",
              first_seen: "2026-12-01T09:00:00Z",
              last_seen: "2026-12-09T10:00:00Z"
            }
          ],
          next: nil
        },
        note: "one host's disks"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, ids} <- C.monitor_ids(target, input.monitors),
         {:ok, page} <-
           Metrics.series(
             target.env_id,
             %{
               metric: input.metric,
               monitor_ids: ids,
               labels: C.string_map(input.labels),
               since: C.ms(input.since),
               limit: input.limit,
               after: input.after
             },
             C.read_opts(opts)
           ) do
      series =
        Enum.map(page.series, fn s ->
          %{s | first_seen: C.iso(s.first_seen), last_seen: C.iso(s.last_seen)}
        end)

      {:ok, %{page | series: series}}
    end
  end
end

defmodule Ket.Ops.Krm.MetricsQuery do
  @moduledoc """
  Op `krm_metrics.query` (26 §12.3, §15): KRM series over a window, routed by step to raw samples or rollups; also
  what the `krm_metric` insights, their tiles and reports and `utils.metrics.query` run.
  """
  alias Ket.Krm.Metrics
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.{MetricsCommon, Schemas}

    OpenApiSpex.schema(
      Schemas.input(
        "KrmMetricsQueryInput",
        %{
          metric: %Schema{type: :string, minLength: 1, maxLength: 255},
          monitors: MetricsCommon.monitors(),
          labels: MetricsCommon.labels(),
          aggregation: %Schema{
            type: :string,
            enum: ~w(avg min max sum count last p95 increase rate),
            description: "per bucket (default avg)"
          },
          group_by: %Schema{
            type: :array,
            maxItems: 10,
            items: %Schema{type: :string, maxLength: 255},
            description:
              "label keys (monitor = the monitor): one series per value set; [] merges every series"
          },
          group_agg: %Schema{
            type: :string,
            enum: ~w(sum avg min max),
            description: "how a group's series combine per bucket (default by aggregation)"
          },
          from: MetricsCommon.ts("default an hour ago"),
          to: MetricsCommon.ts("default now"),
          step_s: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 86_400,
            description: "bucket size in seconds (default ~1/120 of the window, at least 60)"
          },
          interval: %Schema{
            type: :string,
            enum: ~w(minute hour day),
            description: "trends: the bucket size instead of step_s"
          },
          format: %Schema{
            type: :string,
            enum: ~w(series trends),
            description: "series (default) or the insights trends shape"
          }
        },
        [:metric]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmMetricsQueryOutput",
      type: :object,
      properties: %{
        metric: %Schema{type: :string},
        aggregation: %Schema{type: :string},
        step_s: %Schema{type: :integer},
        segments: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              res: %Schema{type: :integer, description: "0 raw, else the rollup's seconds"},
              from: %Schema{type: :string, format: :"date-time"},
              to: %Schema{type: :string, format: :"date-time"}
            }
          }
        },
        series: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description:
            "series: {monitor_id, monitor, series_hash, labels, count?, points: [[ts ms, value|null]]}; " <>
              "trends: {series, label, event, math, breakdown, total, data}"
        },
        truncated: %Schema{type: :boolean, description: "more than 500 series"},
        kind: %Schema{type: :string, description: "trends"},
        interval: %Schema{type: :string},
        timezone: %Schema{type: :string},
        formula: %Schema{nullable: true},
        compare: %Schema{nullable: true},
        meta: %Schema{type: :object}
      }
    })
  end

  use Ket.Op,
    name: "krm_metrics.query",
    summary: "Query KRM metric series",
    description: """
    Values of one KRM metric (names from krm_metrics.names) per bucket in from/to (default the last hour; step_s
    default ~1/120 of the window, ≥ 60). Reads raw samples below a 60 s step, else the coarsest rollup (1 m, 1 h,
    1 d) whose bucket fits the step, stitched by retention; segments says what was read. aggregation: avg (default),
    min, max, sum, count, last, p95, increase and rate (counters, reset-aware, rate per second). monitors (ids,
    names, globs) and labels narrow; group_by label keys (monitor for the monitor) merges series per value set by
    group_agg (sum for sums, max for max and p95, min, else avg); null points are gaps the agent reported. Up to 500
    series. format trends returns the insights trends shape (krm_metric insights and tiles draw it).
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm-metrics/query"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{
          env_id: C.ids().env_id,
          metric: "system.cpu.utilization",
          monitors: ["web-*"],
          labels: %{"state" => "user"},
          aggregation: "avg",
          group_by: ["monitor"],
          from: "2026-12-09T10:00:00Z",
          to: "2026-12-09T10:02:00Z",
          step_s: 60
        },
        output: %{
          metric: "system.cpu.utilization",
          aggregation: "avg",
          step_s: 60,
          segments: [%{res: 60, from: "2026-12-09T10:00:00Z", to: "2026-12-09T10:02:00Z"}],
          series: [
            %{
              monitor_id: C.ids().monitor_id,
              monitor: "web-1",
              series_hash: nil,
              labels: %{},
              count: 1,
              points: [[1_796_810_400_000, 0.31], [1_796_810_460_000, nil]]
            }
          ],
          truncated: false
        },
        note: "user CPU per web host, the second minute a gap"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    to = C.ms(input.to) || System.os_time(:millisecond)
    from = C.ms(input.from) || to - 3_600_000
    trends? = input.format == "trends"
    step = step(input, from, to, trends?)

    spec = %{
      metric: input.metric,
      monitors: input.monitors,
      labels: C.string_map(input.labels),
      group_by: input.group_by,
      group_agg: input.group_agg,
      agg: input.aggregation || "avg",
      step: step,
      from: from,
      to: to
    }

    started = System.monotonic_time(:millisecond)

    with {:ok, res} <- Metrics.query(opts[:target].env_id, spec, C.read_opts(opts)) do
      if trends?,
        do:
          {:ok,
           Metrics.trends(
             res,
             Map.merge(spec, %{interval: interval(input.interval, step), started: started})
           )},
        else:
          {:ok,
           %{
             metric: input.metric,
             aggregation: spec.agg,
             step_s: step,
             segments:
               Enum.map(res.segments, &%{res: &1.res, from: C.iso(&1.from), to: C.iso(&1.to)}),
             series:
               Enum.map(
                 res.series,
                 &Map.take(&1, [:monitor_id, :monitor, :series_hash, :labels, :count, :points])
               ),
             truncated: res.truncated
           }}
    end
  end

  @steps %{"minute" => 60, "hour" => 3600, "day" => 86_400}

  defp step(%{step_s: s}, _from, _to, false) when is_integer(s), do: s

  defp step(input, from, to, true) do
    span = max(div(to - from, 1000), 1)
    i = input.interval

    cond do
      i && span / @steps[i] <= 1500 -> @steps[i]
      span <= 6 * 3600 -> 60
      span <= 7 * 86_400 -> 3600
      true -> 86_400
    end
  end

  defp step(_input, from, to, false), do: max(60, div(div(to - from, 1000), 120))

  defp interval(_i, 60), do: "minute"
  defp interval(_i, 3600), do: "hour"
  defp interval(_i, 86_400), do: "day"
  defp interval(i, _step), do: i || "minute"
end

defmodule Ket.Ops.Krm.MetricsLatest do
  @moduledoc "Op `krm_metrics.latest` (26 §13, §15.2): the newest point of each KRM series."
  alias Ket.Krm.Metrics
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.{MetricsCommon, Schemas}

    OpenApiSpex.schema(
      Schemas.input(
        "KrmMetricsLatestInput",
        %{
          metric: %Schema{type: :string, minLength: 1, maxLength: 255},
          monitors: MetricsCommon.monitors(),
          labels: MetricsCommon.labels(),
          lookback_s: MetricsCommon.lookback()
        },
        [:metric]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmMetricsLatestOutput",
      type: :object,
      properties: %{
        points: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              metric: %Schema{type: :string},
              monitor_id: %Schema{type: :string},
              monitor: %Schema{type: :string, nullable: true},
              labels: %Schema{type: :object, additionalProperties: %Schema{type: :string}},
              ts: %Schema{type: :integer, description: "unix ms"},
              value: %Schema{type: :number}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "krm_metrics.latest",
    summary: "Get the newest value of KRM series",
    description: """
    The newest raw point of every series of one KRM metric whose last point is at most lookback_s old (default
    300): monitor, labels, timestamp (unix ms) and value; a counter's value is its cumulative total. monitors (ids,
    names, globs) and labels narrow. A series silent for longer is left out (its monitor may be offline:
    krm_monitors.status).
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm-metrics/latest"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: C.ids().env_id, metric: "system.memory.utilization", monitors: ["web-1"]},
        output: %{
          points: [
            %{
              metric: "system.memory.utilization",
              monitor_id: C.ids().monitor_id,
              monitor: "web-1",
              labels: %{"state" => "used"},
              ts: 1_796_810_460_000,
              value: 0.62
            }
          ]
        },
        note: "memory in use on one host"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    q = %{
      metric: input.metric,
      monitors: input.monitors,
      labels: C.string_map(input.labels),
      lookback_ms: (input.lookback_s || 300) * 1000
    }

    with {:ok, points} <- Metrics.latest(opts[:target].env_id, q, C.read_opts(opts)),
         do: {:ok, %{points: points}}
  end
end

defmodule Ket.Ops.Krm.MetricsTable do
  @moduledoc false
  # the shaped Nodes page tables (26 §13, §26): krm_metrics.processes / containers / runtimes / checks
  alias Ket.Krm.Metrics
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias Ket.Ops.Krm.Schemas
  alias OpenApiSpex.Schema

  def input(title),
    do:
      Schemas.input(title, %{
        monitors: C.monitors(),
        lookback_s: C.lookback(),
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 2000,
          description: "rows (default 200)"
        }
      })

  def output(title),
    do: %{
      title: title,
      type: :object,
      properties: %{
        rows: %Schema{type: :array, items: C.table_row()},
        truncated: %Schema{type: :boolean}
      }
    }

  def run(kind, input, opts) do
    target = opts[:target]

    with {:ok, ids} <- C.monitor_ids(target, input.monitors),
         {:ok, res} <-
           Metrics.table(
             target.env_id,
             kind,
             %{
               monitor_ids: ids,
               lookback_ms: (input.lookback_s || 300) * 1000,
               limit: input.limit
             },
             C.read_opts(opts)
           ),
         do: {:ok, %{res | rows: C.table_rows(res.rows)}}
  end

  def example(key, metrics, labels \\ %{}),
    do: %{
      rows: [
        %{
          monitor_id: C.ids().monitor_id,
          monitor: "web-1",
          key: key,
          labels: Map.merge(key, labels),
          ts: "2026-12-09T10:04:50Z",
          metrics: metrics
        }
      ],
      truncated: false
    }
end

defmodule Ket.Ops.Krm.MetricsProcesses do
  @moduledoc "Op `krm_metrics.processes` (26 §13): the newest process metrics per process."
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias Ket.Ops.Krm.MetricsTable, as: T

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.MetricsTable
    OpenApiSpex.schema(MetricsTable.input("KrmMetricsProcessesInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.MetricsTable
    OpenApiSpex.schema(MetricsTable.output("KrmMetricsProcessesOutput"))
  end

  use Ket.Op,
    name: "krm_metrics.processes",
    summary: "List the processes KRM agents report",
    description: """
    The Processes tab of a node: one row per monitor and process (process.pid, process.name) with the newest value
    of each process.* metric (CPU, RSS, threads, FDs, IO, uptime) reported within lookback_s (default 300): the top N
    by CPU and memory each agent sends. Named process watches are the krm.watch.* metrics (krm.watch.up by watch):
    read them with krm_metrics.latest or krm_metrics.query. monitors (ids, names, globs) narrows.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-metrics/processes"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: C.ids().env_id, monitors: ["web-1"]},
        output:
          T.example(%{"process.pid" => "811", "process.name" => "beam.smp"}, %{
            "process.cpu.utilization" => 0.42,
            "process.memory.usage" => 734_003_200
          }),
        note: "one process of one host"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: T.run("processes", input, opts)
end

defmodule Ket.Ops.Krm.MetricsContainers do
  @moduledoc "Op `krm_metrics.containers` (26 §13): the newest container metrics per container."
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias Ket.Ops.Krm.MetricsTable, as: T

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.MetricsTable
    OpenApiSpex.schema(MetricsTable.input("KrmMetricsContainersInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.MetricsTable
    OpenApiSpex.schema(MetricsTable.output("KrmMetricsContainersOutput"))
  end

  use Ket.Op,
    name: "krm_metrics.containers",
    summary: "List the containers KRM agents report",
    description: """
    The Containers tab of a node: one row per monitor and container (container.id, container.name) with the newest
    value of each container.* metric (CPU, memory usage and limit, IO, network, restarts, healthy) reported
    within lookback_s (default 300), with the container's labels (image, runtime). The state (running, exited, ...)
    is krm.container.state, 1 for the current state: read it with krm_metrics.latest. monitors narrows.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-metrics/containers"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: C.ids().env_id},
        output:
          T.example(
            %{"container.id" => "4f1c2a", "container.name" => "postgres"},
            %{"container.cpu.usage" => 0.08, "container.memory.usage" => 268_435_456},
            %{"container.image.name" => "postgres:17.12"}
          ),
        note: "a database container"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: T.run("containers", input, opts)
end

defmodule Ket.Ops.Krm.MetricsRuntimes do
  @moduledoc "Op `krm_metrics.runtimes` (26 §6, §13): the newest language runtime metrics per process."
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias Ket.Ops.Krm.MetricsTable, as: T

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.MetricsTable
    OpenApiSpex.schema(MetricsTable.input("KrmMetricsRuntimesInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.MetricsTable
    OpenApiSpex.schema(MetricsTable.output("KrmMetricsRuntimesOutput"))
  end

  use Ket.Op,
    name: "krm_metrics.runtimes",
    summary: "List the language runtimes KRM agents measure",
    description: """
    The Runtimes tab of a node: one row per monitor, runtimes[] target and process (runtime, target,
    process.pid) with the newest value of each of its metrics reported within lookback_s (default 300): for every
    runtime krm.runtime.up, krm.runtime.cpu.utilization, krm.runtime.memory.usage, krm.runtime.memory.heap and
    krm.runtime.thread.count, plus its own (JVM GC, V8 event loop, Go goroutines, .NET GC, BEAM schedulers…). A
    metric with several series (a JVM memory pool each) shows one of them: read it with krm_metrics.query. A target
    KRM cannot read has krm.runtime.up 0. Runtimes detected but not read: krm_runtimes.detected. monitors narrows.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-metrics/runtimes"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: C.ids().env_id},
        output:
          T.example(%{"runtime" => "node", "target" => "api", "process.pid" => "4121"}, %{
            "krm.runtime.up" => 1,
            "krm.runtime.memory.heap" => 58_720_256
          }),
        note: "a Node.js process"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: T.run("runtimes", input, opts)
end

defmodule Ket.Ops.Krm.MetricsChecks do
  @moduledoc "Op `krm_metrics.checks` (26 §7.3, §13): the newest health check results per check."
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias Ket.Ops.Krm.MetricsTable, as: T

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.MetricsTable
    OpenApiSpex.schema(MetricsTable.input("KrmMetricsChecksInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.MetricsTable
    OpenApiSpex.schema(MetricsTable.output("KrmMetricsChecksOutput"))
  end

  use Ket.Op,
    name: "krm_metrics.checks",
    summary: "List the health check results KRM agents report",
    description: """
    The Checks tab of a node: one row per monitor and check (the check label) with the newest value of each
    krm.check.* metric (up 1/0, duration, TLS days left, status code) reported within lookback_s (default 300) and
    the check's labels (kind, target). monitors narrows. Changes between up and down fire the hook
    krm.checkChanged; alert rules use the krm.check metric.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-metrics/checks"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: C.ids().env_id},
        output:
          T.example(
            %{"check" => "api"},
            %{"krm.check.up" => 1.0, "krm.check.duration" => 0.084},
            %{"kind" => "http"}
          ),
        note: "an HTTP check that is up"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: T.run("checks", input, opts)
end

defmodule Ket.Ops.Krm.MetricsPreset do
  @moduledoc "Op `krm_metrics.preset` (26 §15.1): the query builder's \"Node metrics\" source preset."
  alias Ket.Krm.Metrics
  alias Ket.Ops.Krm.MetricsCommon, as: C
  alias Ket.Query.Builder
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.{MetricsCommon, Schemas}

    OpenApiSpex.schema(
      Schemas.input(
        "KrmMetricsPresetInput",
        %{
          metric: %Schema{type: :string, minLength: 1, maxLength: 255},
          resolution: %Schema{
            type: :string,
            enum: ~w(raw 1m 1h 1d),
            description: "raw samples or a rollup (default 1m)"
          },
          monitors: MetricsCommon.monitors(),
          hours: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 8760,
            description: "window (default 24)"
          },
          unit: %Schema{
            type: :string,
            enum: ~w(minute hour day week month),
            description: "bucket (default by the resolution)"
          }
        },
        [:metric]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmMetricsPresetOutput",
      type: :object,
      properties: %{
        builder: %Schema{
          type: :object,
          description: "the query builder state (sql.build takes it)"
        },
        query: %Schema{type: :string, description: "the KetQL it prints (sql.query runs it)"}
      }
    })
  end

  use Ket.Op,
    name: "krm_metrics.preset",
    summary: "Start a query builder query over KRM metrics",
    description: """
    The query builder's "Node metrics" preset: a builder state and its KetQL over the SQL editor views krm_samples
    (resolution raw) or krm_rollups (1m, 1h, 1d: res = 60, 3600, 86400) for one metric over the last `hours`,
    bucketed by `unit` and grouped by monitor_id with avg, min and max; monitors (ids, names, globs) narrow. The
    builder and the SQL editor also read krm_series; series labels are a map (labels['mountpoint'] in KetQL).
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm-metrics/preset"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{
          env_id: C.ids().env_id,
          metric: "system.cpu.utilization",
          resolution: "1h",
          hours: 168
        },
        output: %{
          builder: %{"source" => "krm_rollups"},
          query:
            "SELECT toStartOfHour(krm_rollups.timestamp) AS hour, krm_rollups.monitor_id AS monitor_id, " <>
              "avg(krm_rollups.v_avg) AS avg, …\nFROM krm_rollups\nWHERE krm_rollups.metric = 'system.cpu.utilization' …"
        },
        note: "a week of hourly CPU per host"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, ids} <- C.monitor_ids(opts[:target], input.monitors),
         {:ok, state} <-
           Metrics.preset(%{
             metric: input.metric,
             resolution: input.resolution,
             monitor_ids: ids || [],
             hours: input.hours,
             unit: input.unit
           }),
         {:ok, state} <- Builder.cast(state),
         {:ok, query} <- Builder.build(state),
         do: {:ok, %{builder: state, query: query}}
  end
end
