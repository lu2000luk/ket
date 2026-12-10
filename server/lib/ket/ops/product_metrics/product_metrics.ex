defmodule Ket.Ops.ProductMetrics.View do
  @moduledoc false
  # the product metric shapes shared by the product_metrics.* Ops (21 §5.4)
  require OpenApiSpex
  alias Ket.Obs.ProductMetrics
  alias Ket.Obs.ProductMetrics.Sources
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @obj %Schema{type: :object, additionalProperties: true}

  @input_fields %{
    name: %Schema{
      type: :string,
      pattern: "^[a-z][a-z0-9_]*$",
      maxLength: 100,
      description:
        "exported as ket_<name> plus the unit suffix; not ending in _total, _created, _bucket, _count, _sum"
    },
    source: %Schema{
      type: :string,
      enum: ~w(events insight ai flags crashes feedback revenue scripts requests users),
      description: "see product_metrics.sources"
    },
    measure: %Schema{
      type: :string,
      description: "a measure of the source (product_metrics.sources)"
    },
    kind: %Schema{
      type: :string,
      enum: ~w(counter gauge histogram),
      description: "fixed by the measure; optional"
    },
    params: %Schema{
      type: :object,
      additionalProperties: true,
      description:
        "filters {label: value or * glob}, event (events), property (events sum/histogram), window_s (gauges, 60..2592000), buckets (histograms, increasing bounds), insight_id (insight)"
    },
    labels: %Schema{
      type: :array,
      items: %Schema{type: :string},
      maxItems: 10,
      description: "label keys to export (events and users also prop.<key>); others never leave"
    },
    interval_s: %Schema{type: :integer, minimum: 15, maximum: 3600, description: "default 60"},
    max_series: %Schema{
      type: :integer,
      minimum: 1,
      maximum: 50_000,
      description: "label sets kept; the rest fold into __other__ (default 1000)"
    },
    store: %Schema{
      type: :boolean,
      description: "also write points to otel_metrics (service ket.product); default true"
    },
    enabled: %Schema{type: :boolean},
    description: %Schema{type: :string, nullable: true, maxLength: 1000}
  }

  @doc false
  def input_fields, do: @input_fields

  @doc false
  def series_schema,
    do: %Schema{
      type: :object,
      properties: %{
        labels: @obj,
        value: %Schema{type: :number, description: "counters (cumulative) and gauges"},
        count: %Schema{type: :number, description: "histograms"},
        sum: %Schema{type: :number},
        buckets: %Schema{
          type: :array,
          items: %Schema{type: :number},
          description: "cumulative counts per bound"
        }
      }
    }

  OpenApiSpex.schema(%{
    title: "ProductMetric",
    type: :object,
    properties:
      Map.merge(@input_fields, %{
        id: %Schema{type: :string, description: "`pdm_` id"},
        env_id: %Schema{type: :string},
        family: %Schema{type: :string, description: "the exported metric family"},
        unit: %Schema{type: :string, nullable: true},
        series_count: %Schema{type: :integer},
        dropped_total: %Schema{type: :integer, description: "label sets the guard folded"},
        estimate: %Schema{type: :integer, description: "label sets it may export at most"},
        computed_at: %Schema{type: :string, format: :"date-time", nullable: true},
        reset_at: %Schema{type: :string, format: :"date-time", description: "_created"},
        last_error: %Schema{type: :string, nullable: true},
        created_by: %Schema{type: :string, nullable: true},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      })
  })

  @doc false
  def render(m) do
    d = Sources.measure(m.source, m.measure)

    %{
      id: m.id,
      env_id: m.env_id,
      name: m.name,
      family: ProductMetrics.family(m.name, d.unit),
      source: m.source,
      measure: m.measure,
      kind: m.kind,
      unit: d.unit,
      params: m.params,
      labels: m.labels,
      interval_s: m.interval_s,
      max_series: m.max_series,
      store: m.store,
      enabled: m.enabled,
      description: m.description,
      series_count: m.series_count,
      dropped_total: m.dropped_total,
      estimate: ProductMetrics.estimate(m),
      computed_at: m.computed_at,
      reset_at: m.reset_at,
      last_error: m.last_error,
      created_by: m.created_by,
      inserted_at: m.inserted_at,
      updated_at: m.updated_at
    }
  end

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: "pdm_01h455vb4pex5vsknk084sn02q",
          env_id: @env,
          name: "signups",
          family: "ket_signups",
          source: "events",
          measure: "count",
          kind: "counter",
          unit: nil,
          params: %{"event" => "signup"},
          labels: ["platform"],
          interval_s: 60,
          max_series: 100,
          store: true,
          enabled: true,
          description: "Sign-ups",
          series_count: 3,
          dropped_total: 0,
          estimate: 101,
          computed_at: "2026-12-09T10:00:00Z",
          reset_at: "2026-12-01T10:00:00Z",
          last_error: nil,
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          inserted_at: "2026-12-01T10:00:00Z",
          updated_at: "2026-12-01T10:00:00Z"
        },
        overrides
      )

  @doc false
  def created_by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"

  @doc false
  # string-keyed definition fields of an input struct (nested params stay as sent)
  def params(input, drop),
    do:
      input
      |> Ket.Op.params()
      |> Map.drop(drop)
      |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)

  @doc false
  def mask(series, labels, masked) do
    keys = for "prop." <> k = l <- labels, MapSet.member?(masked, k), do: l

    for s <- series do
      %{s | labels: Enum.reduce(keys, s.labels, &Map.put(&2, &1, "[masked]"))}
    end
  end
end

defmodule Ket.Ops.ProductMetrics.List do
  @moduledoc "Op `product_metrics.list` (21 §5.4): an environment's product metrics."

  alias Ket.Obs.ProductMetrics
  alias Ket.Ops.Page
  alias Ket.Ops.ProductMetrics.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProductMetricsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProductMetricsListOutput",
      type: :object,
      properties: %{metrics: %Schema{type: :array, items: View}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "product_metrics.list",
    summary: "List product metrics",
    description: """
    Lists the environment's product metrics by name, paged with limit/after: product data (events, a saved
    insight, AI gateway, flags, crashes, feedback, revenue, scripts, kept requests, active users) exported as
    Prometheus/OTLP metrics, with source, measure, kind, chosen labels, interval, the series cap (max_series), the
    guard's folded series (dropped_total), the last computation and its error.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/product_metrics"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{metrics: [View.example()], next: nil},
        note: "one metric"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- ProductMetrics.list(opts[:target].env_id, Page.opts(input)) do
      {:ok, %{metrics: Enum.map(rows, &View.render/1), next: next}}
    end
  end
end

defmodule Ket.Ops.ProductMetrics.Get do
  @moduledoc "Op `product_metrics.get` (21 §5.4): one product metric."

  alias Ket.Obs.ProductMetrics
  alias Ket.Ops.ProductMetrics.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProductMetricsGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`pdm_` id or the metric's name"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "product_metrics.get",
    summary: "Read a product metric",
    description:
      "Reads one product metric of the environment by id or name: its definition, exported family, guard numbers and last computation.",
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: View,
    http: {:get, "/api/v1/environments/:env_id/product_metrics/:id"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "signups"},
        output: View.example(),
        note: "by name"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- ProductMetrics.fetch(opts[:target].env_id, input.id),
         do: {:ok, View.render(m)}
  end
end

defmodule Ket.Ops.ProductMetrics.Create do
  @moduledoc "Op `product_metrics.create` (21 §5.4): define a product metric."

  alias Ket.Obs.ProductMetrics
  alias Ket.Ops.ProductMetrics.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ProductMetrics.View

    OpenApiSpex.schema(%{
      title: "ProductMetricsCreateInput",
      type: :object,
      properties:
        Map.merge(View.input_fields(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}
        }),
      required: [:env_id, :name, :source, :measure],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "product_metrics.create",
    summary: "Create a product metric",
    description: """
    Defines a product metric (at most 200 per environment) that Ket computes every interval_s on the analytics data
    and exports at GET /obs/v1/metrics (Prometheus or OpenMetrics), by OTLP push to installs with the
    ket_product_metrics signal and, with store, as otel_metrics points. source + measure fix the kind (see
    product_metrics.sources); labels are the only label keys exported; past max_series label sets the rest fold
    into __other__ and are counted. Refused when its estimate would cross the environment's product_series cap
    (obs_api settings, 20000): check product_metrics.preview first.
    """,
    permission: "analytics:write",
    scope: :environment,
    input: Input,
    output: View,
    http: {:post, "/api/v1/environments/:env_id/product_metrics"},
    risk: :write,
    toolset: :events,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "signups",
          source: "events",
          measure: "count",
          params: %{"event" => "signup"},
          labels: ["platform"],
          max_series: 100,
          description: "Sign-ups"
        },
        output: View.example(),
        note: "sign-ups per platform as a counter"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, m} <-
           ProductMetrics.create(
             opts[:target],
             View.params(input, [:env_id]),
             View.created_by(actor)
           ) do
      {:ok, View.render(m), %{metric: [nil, m.id]}}
    end
  end
end

defmodule Ket.Ops.ProductMetrics.Update do
  @moduledoc "Op `product_metrics.update` (21 §5.4): change a product metric."

  alias Ket.Obs.ProductMetrics
  alias Ket.Ops.ProductMetrics.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ProductMetrics.View

    OpenApiSpex.schema(%{
      title: "ProductMetricsUpdateInput",
      type: :object,
      properties:
        Map.merge(View.input_fields(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          id: %Schema{type: :string, description: "`pdm_` id or the metric's name"}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "product_metrics.update",
    summary: "Change a product metric",
    description: """
    Changes the given fields of a product metric; the result is validated like a new one (and against the
    product_series cap when enabled). Changing source, measure, kind, params or labels resets it: cumulative
    counters start again from now (_created). enabled: false stops computing and exporting it.
    """,
    permission: "analytics:write",
    scope: :environment,
    input: Input,
    output: View,
    http: {:patch, "/api/v1/environments/:env_id/product_metrics/:id"},
    risk: :write,
    toolset: :events,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "signups", enabled: false},
        output: View.example(%{enabled: false}),
        note: "pause a metric"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    params =
      input
      |> View.params([:env_id, :id])
      |> Map.merge(
        Map.new(Ket.Op.nulls(opts, [:description]), fn {k, v} -> {Atom.to_string(k), v} end)
      )

    with {:ok, m, changes} <- ProductMetrics.update(opts[:target], input.id, params) do
      {:ok, View.render(m), Map.new(changes, fn {k, v} -> {k, [nil, v]} end)}
    end
  end
end

defmodule Ket.Ops.ProductMetrics.Delete do
  @moduledoc "Op `product_metrics.delete` (21 §5.4): remove a product metric."

  alias Ket.Obs.ProductMetrics
  alias Ket.Ops.ProductMetrics.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProductMetricsDeleteInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`pdm_` id or the metric's name"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "product_metrics.delete",
    summary: "Delete a product metric",
    description: """
    Deletes a product metric: it leaves the scrape and the OTLP push at once; points already stored in
    otel_metrics stay until their retention. Returns the deleted metric. There is no undo, so agents need a human
    confirmation.
    """,
    permission: "analytics:write",
    scope: :environment,
    input: Input,
    output: View,
    http: {:delete, "/api/v1/environments/:env_id/product_metrics/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "signups"},
        output: View.example(),
        note: "delete a metric"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- ProductMetrics.delete(opts[:target].env_id, input.id) do
      {:ok, View.render(m), %{metric: [m.id, nil]}}
    end
  end
end

defmodule Ket.Ops.ProductMetrics.Preview do
  @moduledoc "Op `product_metrics.preview` (21 §5.4): a definition's guard estimate and current values."

  alias Ket.Obs.ProductMetrics
  alias Ket.Ops.ProductMetrics.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ProductMetrics.View

    OpenApiSpex.schema(%{
      title: "ProductMetricsPreviewInput",
      type: :object,
      properties:
        Map.merge(View.input_fields(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          id: %Schema{
            type: :string,
            description: "the `pdm_` id being edited (left out of env_series)"
          }
        }),
      required: [:env_id, :source, :measure],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ProductMetrics.View

    OpenApiSpex.schema(%{
      title: "ProductMetricsPreviewOutput",
      type: :object,
      properties: %{
        estimate: %Schema{type: :integer, description: "label sets the metric may export at most"},
        env_series: %Schema{
          type: :integer,
          description: "the estimate of the other enabled metrics"
        },
        env_cap: %Schema{type: :integer, description: "obs_api product_series"},
        series: %Schema{type: :integer, description: "label sets now, after the guard"},
        dropped: %Schema{type: :integer, description: "label sets the guard would fold now"},
        values: %Schema{type: :array, items: View.series_schema()}
      }
    })
  end

  use Ket.Op,
    name: "product_metrics.preview",
    summary: "Preview a product metric",
    description: """
    Computes a product metric definition once without saving it: the current guarded values (over the last
    interval_s; gauges over their window), how many label sets it has now and would fold into __other__, its
    worst-case estimate (1 without labels, else max_series + 1) and the environment's product_series cap with the
    other enabled metrics' estimates. Use it before product_metrics.create or update.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/product_metrics/preview"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          source: "ai",
          measure: "cost",
          labels: ["model"]
        },
        output: %{
          estimate: 1001,
          env_series: 101,
          env_cap: 20_000,
          series: 2,
          dropped: 0,
          values: [
            %{labels: %{"model" => "gpt-4.1"}, value: 1.84},
            %{labels: %{"model" => "claude-sonnet-4"}, value: 0.62}
          ]
        },
        note: "AI cost per model"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    params = View.params(input, [:env_id, :id])
    masked = opts[:mask_pii] || MapSet.new()

    with {:ok, p} <-
           ProductMetrics.preview(
             opts[:target],
             params,
             Keyword.take(opts, [:conn, :database, :canon_fn, :executor]) ++ [except: input.id]
           ) do
      {:ok, %{p | values: View.mask(p.values, params["labels"] || [], masked)}}
    end
  end
end

defmodule Ket.Ops.ProductMetrics.Sources do
  @moduledoc "Op `product_metrics.sources` (21 §5.4): the source catalog with measures, labels and params."

  alias Ket.Obs.ProductMetrics.Sources
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProductMetricsSourcesInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProductMetricsSourcesOutput",
      type: :object,
      properties: %{
        sources: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{type: :string},
              title: %Schema{type: :string},
              measures: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  properties: %{
                    key: %Schema{type: :string},
                    title: %Schema{type: :string},
                    kind: %Schema{type: :string},
                    unit: %Schema{type: :string, nullable: true},
                    requires: %Schema{type: :array, items: %Schema{type: :string}},
                    default_window_s: %Schema{type: :integer, nullable: true}
                  }
                }
              },
              labels: %Schema{type: :array, items: %Schema{type: :string}},
              property_labels: %Schema{
                type: :boolean,
                description: "prop.<key> labels and filters apply"
              },
              params: %Schema{type: :array, items: %Schema{type: :string}}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "product_metrics.sources",
    summary: "List the product metric sources",
    description: """
    Lists what a product metric can measure: each source (events, insight, ai, flags, crashes, feedback,
    revenue, scripts, requests, users) with its measures (kind counter/gauge/histogram, unit, required params),
    the labels it can export and filter on (events and users also prop.<key>) and the params it takes.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/product_metrics/sources"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{sources: Enum.take(Sources.catalog(), 1)},
        note: "the first source (the real list has ten)"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, %{sources: Sources.catalog()}}
end

defmodule Ket.Ops.ProductMetrics.Values do
  @moduledoc "Op `product_metrics.values` (21 §5.4): the current values of the enabled product metrics."

  alias Ket.Obs.ProductMetrics
  alias Ket.Ops.ProductMetrics.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProductMetricsValuesInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        name: %Schema{type: :string, description: "only this metric"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ProductMetrics.View

    OpenApiSpex.schema(%{
      title: "ProductMetricsValuesOutput",
      type: :object,
      properties: %{
        metrics: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              name: %Schema{type: :string},
              family: %Schema{type: :string},
              kind: %Schema{type: :string},
              unit: %Schema{type: :string, nullable: true},
              title: %Schema{type: :string},
              description: %Schema{type: :string, nullable: true},
              labels: %Schema{type: :array, items: %Schema{type: :string}},
              bounds: %Schema{type: :array, items: %Schema{type: :number}, nullable: true},
              created_at: %Schema{type: :string, format: :"date-time"},
              computed_at: %Schema{type: :string, format: :"date-time", nullable: true},
              dropped_total: %Schema{type: :integer},
              series: %Schema{type: :array, items: View.series_schema()}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "product_metrics.values",
    summary: "Read the current product metric values",
    description: """
    Returns the enabled product metrics of the environment (at most 200; name narrows to one) with their current
    guarded series as the last computation left them: counters cumulative since created_at, gauges over their
    window, histograms as cumulative bucket counts per bound. The same values GET /obs/v1/metrics serves; reading
    them never queries the analytics backend. Without pii:read, values of PII-tagged prop.<key> labels are masked.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/product_metrics/values"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          metrics: [
            %{
              id: "pdm_01h455vb4pex5vsknk084sn02q",
              name: "signups",
              family: "ket_signups",
              kind: "counter",
              unit: nil,
              title: "Events",
              description: "Sign-ups",
              labels: ["platform"],
              bounds: nil,
              created_at: "2026-12-01T10:00:00Z",
              computed_at: "2026-12-09T10:00:00Z",
              dropped_total: 0,
              series: [
                %{labels: %{"platform" => "ios"}, value: 412},
                %{labels: %{"platform" => "android"}, value: 377}
              ]
            }
          ]
        },
        note: "one counter"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    metrics = ProductMetrics.values(opts[:target].env_id, opts[:mask_pii] || MapSet.new())
    metrics = if input.name, do: Enum.filter(metrics, &(&1.name == input.name)), else: metrics
    {:ok, %{metrics: metrics}}
  end
end
