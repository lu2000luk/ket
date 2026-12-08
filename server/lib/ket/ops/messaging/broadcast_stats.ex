defmodule Ket.Ops.Messaging.BroadcastStatsView do
  @moduledoc false
  # broadcasts.stats output (22 §6, roadmap #420)
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @ci %Schema{
    type: :array,
    items: %Schema{type: :number},
    nullable: true,
    description: "95 % interval [low, high]"
  }

  @measures %Schema{
    type: :object,
    additionalProperties: true,
    description:
      "recipients (planned, groups by variant), sent, delivered, failed, opens (unique), opens_total, " <>
        "machine_opens, machine_opens_total, clicks (unique), clicks_total, bounces_hard, bounces_soft, " <>
        "complaints, unsubscribes; open_rate, click_rate (with _ci intervals), click_to_open_rate, bounce_rate, " <>
        "complaint_rate, unsubscribe_rate; with a goal: goals, goal_rate, goal_rate_ci, revenue, " <>
        "revenue_per_recipient; per variant: key, name, metric, prob_best",
    properties: %{
      key: %Schema{type: :string, nullable: true},
      sent: %Schema{type: :integer},
      delivered: %Schema{type: :integer},
      opens: %Schema{type: :integer},
      clicks: %Schema{type: :integer},
      open_rate: %Schema{type: :number},
      open_rate_ci: @ci,
      click_rate: %Schema{type: :number},
      click_rate_ci: @ci,
      prob_best: %Schema{type: :number}
    }
  }

  OpenApiSpex.schema(%{
    title: "BroadcastStats",
    type: :object,
    properties: %{
      run_id: %Schema{type: :string, description: "`bcr_` id"},
      status: %Schema{type: :string},
      winner: %Schema{type: :string, nullable: true},
      group_by: %Schema{type: :string, enum: ~w(variant channel)},
      machine_opens_included: %Schema{type: :boolean},
      recipients: %Schema{type: :integer, description: "planned recipients, holdout included"},
      holdout: %Schema{type: :integer},
      totals: @measures,
      groups: %Schema{type: :array, items: @measures},
      links: %Schema{
        type: :array,
        description: "clicks per tracked link and variant (the click map)",
        items: %Schema{
          type: :object,
          properties: %{
            variant: %Schema{type: :string},
            index: %Schema{type: :integer, description: "1-based, in the template's link order"},
            url: %Schema{type: :string, nullable: true},
            clicks: %Schema{type: :integer},
            unique_clicks: %Schema{type: :integer},
            share: %Schema{type: :number, description: "of the variant's link clicks"}
          }
        }
      },
      suppressed: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :integer},
        description: "suppressed deliveries by reason"
      },
      unsubscribes_by: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            topic: %Schema{type: :string, nullable: true},
            source: %Schema{
              type: :string,
              description: "one_click, preference_center or provider"
            },
            count: %Schema{type: :integer}
          }
        }
      },
      goal: %Schema{
        type: :object,
        nullable: true,
        properties: %{
          event: %Schema{type: :string},
          within_ms: %Schema{type: :integer},
          revenue: %Schema{type: :string},
          where: %Schema{type: :string, nullable: true},
          where_applied: %Schema{type: :boolean}
        }
      },
      lift: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "with a holdout: holdout_/sent_ recipients, goals and goal_rate, lift, lift_ci, prob_positive, " <>
            "incremental_conversions, incremental_revenue"
      },
      prob_series: %Schema{
        type: :array,
        description:
          "per series bucket, each variant's probability to be best on an open or click rate metric so far " <>
            "(empty for other metrics, one variant or group_by channel)",
        items: %Schema{
          type: :object,
          properties: %{
            at: %Schema{type: :string, format: :"date-time"},
            probs: %Schema{type: :object, additionalProperties: %Schema{type: :number}}
          }
        }
      },
      series: %Schema{
        type: :array,
        description: "hourly for the first 72 h after the run's time, then daily",
        items: %Schema{
          type: :object,
          properties: %{
            at: %Schema{type: :string, format: :"date-time"},
            interval: %Schema{type: :string, enum: ~w(hour day)},
            sent: %Schema{type: :integer},
            delivered: %Schema{type: :integer},
            opens: %Schema{type: :integer},
            clicks: %Schema{type: :integer},
            unsubscribes: %Schema{type: :integer},
            bounces: %Schema{type: :integer}
          }
        }
      }
    }
  })

  defp m(over) do
    Map.merge(
      %{
        sent: 1140,
        delivered: 1120,
        failed: 0,
        opens: 412,
        opens_total: 530,
        machine_opens: 96,
        machine_opens_total: 101,
        clicks: 50,
        clicks_total: 61,
        bounces_hard: 12,
        bounces_soft: 8,
        complaints: 1,
        unsubscribes: 4,
        open_rate: 0.367857,
        open_rate_ci: [0.339926, 0.396748],
        click_rate: 0.044643,
        click_rate_ci: [0.034041, 0.058357],
        click_to_open_rate: 0.121359,
        bounce_rate: 0.017544,
        complaint_rate: 0.000893,
        unsubscribe_rate: 0.003571,
        goals: 23,
        goal_rate: 0.020175,
        goal_rate_ci: [0.013443, 0.030159],
        revenue: 1150.0,
        revenue_per_recipient: 1.008772
      },
      over
    )
  end

  def example,
    do: %{
      run_id: "bcr_01h455vb4pex5vsknk084sn02q",
      status: "completed",
      winner: "b",
      group_by: "variant",
      machine_opens_included: false,
      recipients: 12_000,
      holdout: 600,
      totals: m(%{sent: 11_380, delivered: 11_180, opens: 4300, clicks: 498, goals: 230}),
      groups: [
        m(%{
          key: "a",
          name: "Short subject",
          recipients: 1140,
          metric: "click_rate",
          prob_best: 0.021
        }),
        m(%{
          key: "b",
          name: "Long subject",
          recipients: 10_260,
          sent: 10_240,
          delivered: 10_060,
          clicks: 448,
          metric: "click_rate",
          prob_best: 0.979
        })
      ],
      links: [
        %{
          variant: "b",
          index: 1,
          url: "https://example.com/pricing",
          clicks: 390,
          unique_clicks: 352,
          share: 0.8
        },
        %{
          variant: "b",
          index: 2,
          url: "https://example.com/blog",
          clicks: 98,
          unique_clicks: 96,
          share: 0.2
        }
      ],
      suppressed: %{"consent" => 41, "topic" => 12},
      unsubscribes_by: [%{topic: "news", source: "one_click", count: 31}],
      goal: %{
        event: "subscription_started",
        within_ms: 604_800_000,
        revenue: "revenue_table",
        where: nil,
        where_applied: true
      },
      lift: %{
        holdout_recipients: 600,
        holdout_goals: 6,
        holdout_goal_rate: 0.01,
        sent_recipients: 11_400,
        sent_goals: 230,
        sent_goal_rate: 0.020175,
        lift: 1.0175,
        lift_ci: [-0.105, 3.552],
        prob_positive: 0.981,
        incremental_conversions: 116.0,
        incremental_revenue: 5790.0
      },
      series: [
        %{
          at: "2026-12-10T09:00:00.000000Z",
          interval: "hour",
          sent: 11_380,
          delivered: 11_100,
          opens: 2900,
          clicks: 310,
          unsubscribes: 20,
          bounces: 160
        }
      ],
      prob_series: [
        %{at: "2026-12-10T09:00:00.000000Z", probs: %{"a" => 0.021, "b" => 0.979}}
      ]
    }
end

defmodule Ket.Ops.Messaging.BroadcastsStats do
  @moduledoc "Op `broadcasts.stats` (22 §6, §8)."

  alias Ket.Messaging.Broadcasts.Stats
  alias Ket.Ops.Messaging.{BroadcastRunRef, BroadcastStatsView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "BroadcastsStatsInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        run: %Schema{type: :string, description: "`bcr_` id (default: the latest run)"},
        group_by: %Schema{type: :string, enum: ~w(variant channel), default: "variant"},
        machine_opens: %Schema{
          type: :boolean,
          default: false,
          description: "count machine opens (privacy and image proxies) as opens"
        },
        series: %Schema{type: :boolean, default: true}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "broadcasts.stats",
    summary: "Read a broadcast run's stats",
    description: """
    Stats of a broadcast run (default the latest), per variant (or group_by channel): recipients, sent,
    delivered, failed, unique and total opens (machine opens from privacy and image proxies apart and left out of
    open_rate unless machine_opens is true), unique and total clicks, hard and soft bounces, complaints,
    unsubscribes, rates with 95 % intervals and, per variant, the probability to be best on the A/B metric; the
    goal's conversions, goal_rate and revenue per recipient within its window; holdout lift with its interval and
    incremental conversions and revenue; clicks per tracked link (the click map); suppressions by reason,
    unsubscribes by topic and source; an hourly (first 72 h) then daily series; and, for an open or click rate
    A/B metric, each variant's probability to be best per series bucket (prob_series).
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: BroadcastStatsView,
    http: {:get, "/api/v1/environments/:env_id/broadcasts/:id/stats"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter"},
        output: BroadcastStatsView.example(),
        note: "an A/B test whose winner went to the remainder, with a holdout"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, _j, r} <- BroadcastRunRef.run_of(opts[:target].env, input),
         do: Stats.run(r, stats_opts(input))
  end

  @doc false
  def stats_opts(input),
    do: [
      group_by: Map.get(input, :group_by) || "variant",
      machine_opens: Map.get(input, :machine_opens) == true,
      series: Map.get(input, :series) != false
    ]
end

defmodule Ket.Ops.Messaging.BroadcastsExportStats do
  @moduledoc """
  Op `broadcasts.export_stats` (22 §8): a run's stats as a CSV (per variant with a total row) or XLSX file (Variants,
  Channels, Links and Series sheets) through the export engine (15 §6: `Ket.Exports.Csv`/`Xlsx`, an ad-hoc export
  row `exr_` of kind `broadcast_file`, kept 7 days, with a 24 h download link).
  """

  alias Ket.Exports.{Csv, Xlsx}
  alias Ket.Messaging.Broadcasts.Stats
  alias Ket.Ops.Messaging.{BroadcastRunRef, BroadcastsStats, Schemas}
  alias Ket.Pipelines

  @types %{
    "csv" => "text/csv",
    "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
  }

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "BroadcastsExportStatsInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        run: %Schema{type: :string, description: "`bcr_` id (default: the latest run)"},
        format: %Schema{type: :string, enum: ~w(csv xlsx), default: "xlsx"},
        machine_opens: %Schema{type: :boolean, default: false}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "BroadcastsExportStatsOutput",
      type: :object,
      properties: %{
        export_id: %Schema{
          type: :string,
          description: "`exr_` id (exports.get_adhoc, exports.download)"
        },
        name: %Schema{type: :string},
        content_type: %Schema{type: :string},
        bytes: %Schema{type: :integer},
        rows: %Schema{type: :integer},
        url: %Schema{type: :string, description: "signed download link, 24 h"},
        expires_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  use Ket.Op,
    name: "broadcasts.export_stats",
    summary: "Export a broadcast run's stats",
    description: """
    Writes a broadcast run's stats (default the latest run) to a file: csv (one row per variant plus a total row:
    recipients, sends, deliveries, opens, clicks, bounces, complaints, unsubscribes, goals, revenue, their rates and
    the probability to be best) or xlsx (default; sheets Variants, Channels, Links and Series). Machine opens count as
    opens only with machine_opens. The file is an ad-hoc export kept 7 days; the answer has its signed 24 h link.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/broadcasts/:id/stats/export"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter", format: "xlsx"},
        output: %{
          export_id: "exr_01h455vb4pex5vsknk084sn02q",
          name: "december-newsletter-run-1.xlsx",
          content_type: @types["xlsx"],
          bytes: 18_204,
          rows: 9,
          url: "https://ket.example.com/api/v1/exports/download/eyJ…",
          expires_at: "2026-12-11T09:00:00.000000Z"
        },
        note: "the latest run as a workbook"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    format = Map.get(input, :format) || "xlsx"
    sopts = BroadcastsStats.stats_opts(%{machine_opens: Map.get(input, :machine_opens)})

    with {:ok, j, r} <- BroadcastRunRef.run_of(t.env, input),
         {:ok, stats} <- Stats.run(r, sopts),
         {:ok, channels} <- Stats.run(r, Keyword.merge(sopts, group_by: "channel", series: false)),
         tables = Stats.tables(stats, channels),
         {:ok, body} <- file(format, tables),
         {:ok, x} <-
           Pipelines.record_adhoc(t, actor, %{
             source: %{"kind" => "broadcast_file", "broadcast_id" => j.id, "run_id" => r.id},
             format: String.to_existing_atom(format),
             filename: "#{j.key}-run-#{r.run}",
             body: body,
             rows: tables |> Enum.map(fn {_, _, rows} -> length(rows) end) |> Enum.sum()
           }),
         {:ok, link} <- Pipelines.adhoc_download(t, x.id) do
      {:ok,
       %{
         export_id: x.id,
         name: x.filename,
         content_type: @types[format],
         bytes: x.bytes,
         rows: x.rows,
         url: link.url,
         expires_at: link.expires_at
       }}
    end
  end

  # the CSV is the Variants table; XLSX every table
  defp file("csv", [{_, cols, rows} | _]), do: {:ok, Csv.encode(cols, rows)}

  defp file("xlsx", tables) do
    workbook(for {name, cols, rows} <- tables, do: {:table, name, cols, rows})
  end

  # `path` is a random name under System.tmp_dir!/0 made here, never input
  # sobelow_skip ["Traversal.FileModule"]
  defp workbook(sheets) do
    path =
      Path.join(System.tmp_dir!(), "ket-bcs-#{Base.encode16(:crypto.strong_rand_bytes(8))}.xlsx")

    try do
      with {:ok, _} <- Xlsx.write(path, sheets, title: "Broadcast stats"), do: File.read(path)
    after
      File.rm(path)
    end
  end
end
