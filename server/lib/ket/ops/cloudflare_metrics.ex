defmodule Ket.Ops.CloudflareMetrics.Schemas do
  @moduledoc false
  # shared schemas and examples of `cloudflare_workers.track | untrack` and `cloudflare_metrics.*` (28 §15, §17)
  import Ket.Ops.Cloudflare.Schemas, except: [account_id: 0, ids: 0]

  alias Ket.Ops.Cloudflare.Schemas
  alias OpenApiSpex.Schema

  def ids, do: Schemas.ids()

  def input(title, props, required \\ []),
    do: %{
      title: title,
      type: :object,
      properties:
        Map.merge(
          %{org_id: org_id(), id: str("the cloudflare connection (`int_...` or its name)")},
          props
        ),
      required: [:org_id, :id | required],
      additionalProperties: false
    }

  def script,
    do: %Schema{
      type: :string,
      minLength: 1,
      maxLength: 255,
      description: "the Worker's name at Cloudflare (case sensitive)"
    }

  def account_id,
    do: %Schema{
      type: :string,
      maxLength: 64,
      description:
        "the Worker's Cloudflare account; needed only when the connection uses several accounts"
    }

  def days(extra),
    do: %Schema{
      type: :integer,
      minimum: 1,
      maximum: 31,
      description: "days of history (default 7; Cloudflare keeps 31)#{extra}"
    }

  defp monitor,
    do: %{
      env_id: str("the Ket env that gets the metrics"),
      monitor_id:
        nstr("its KRM monitor (`krm_...`); null until Cloudflare shows it for the first time"),
      monitor: nstr("the monitor's name"),
      state: nstr("online, degraded, retired or disabled"),
      watermark: nts("metrics are stored up to here")
    }

  def worker,
    do: %Schema{
      type: :object,
      properties:
        Map.merge(monitor(), %{
          account_id: str("Cloudflare account id"),
          script: str("the Worker's name"),
          present: %Schema{
            type: :boolean,
            nullable: true,
            description: "in the account's script list at the last look; null before the first"
          },
          last_seen_at: nts("last in the script list or with requests"),
          modified_on: nstr("when the Worker was last deployed, as Cloudflare says"),
          version: nstr("the deployed version's id; null before the first look"),
          crons: %Schema{
            type: :array,
            description:
              "its Cron Triggers, with the runs of the last 24 hours that did not arrive",
            items: %Schema{type: :object, properties: cron()}
          },
          error_ratio: %Schema{
            type: :number,
            nullable: true,
            description:
              "failed requests over requests of the last 15 minutes; null without requests"
          },
          error_ratio_limit: %Schema{
            type: :number,
            description: "above this ratio the monitor is degraded"
          },
          backfill: %Schema{
            type: :object,
            nullable: true,
            description: "the history still being read; null when none is",
            properties: %{
              days: int("days asked for"),
              from: nts("oldest hour"),
              done_until: nts("read up to here"),
              progress: %Schema{type: :number, description: "0..1"}
            }
          }
        })
    }

  def cron,
    do: %{
      cron: str("the expression at Cloudflare (UTC)"),
      status: %Schema{
        type: :string,
        enum: ["ok", "missed", "waiting", "sampled", "unsupported"],
        description:
          "missed: the last expected run did not arrive within `KET_CLOUDFLARE_CRON_GRACE_S`; waiting: no run of it " <>
            "has reached Ket yet, so none is missed; sampled: a missing run may just not be sampled; unsupported: an " <>
            "expression Ket does not check"
      },
      last_run_at: nts("the last run Ket received"),
      missed: %Schema{
        type: :array,
        items: str("an expected run that did not arrive"),
        description:
          "the missed runs of the last 24 hours, and an older one while no run came after it"
      }
    }

  def cron_example,
    do: %{
      cron: "*/30 * * * *",
      status: "ok",
      last_run_at: "2026-12-20T10:00:00Z",
      missed: []
    }

  def zone,
    do: %Schema{
      type: :object,
      properties:
        Map.merge(monitor(), %{zone_id: str("Cloudflare zone id"), zone: nstr("the zone's name")})
    }

  def worker_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          account_id: ids().account,
          script: "shop-api",
          env_id: ids().env_id,
          monitor_id: "krm_01h455vb4pex5vsknk084sn02q",
          monitor: "cf.shop-api",
          state: "online",
          watermark: "2026-12-20T10:03:00Z",
          present: true,
          last_seen_at: "2026-12-20T10:03:00Z",
          modified_on: "2026-12-18T09:12:44.120Z",
          version: "3f2a1b9c-6b0e-4a4d-9d0a-1f5b7f0c2d11",
          crons: [cron_example()],
          error_ratio: 0.004,
          error_ratio_limit: 0.05,
          backfill: nil
        },
        extra
      )
end

defmodule Ket.Ops.CloudflareWorkers.Track do
  @moduledoc "Op `cloudflare_workers.track` (28 §15.1)."
  alias Ket.Cloudflare.{Poller, Workers}
  alias Ket.Ops.CloudflareMetrics.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.CloudflareMetrics.Schemas, as: S
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      S.input(
        "CloudflareWorkersTrackInput",
        %{
          script: S.script(),
          account_id: S.account_id(),
          env_id: %Schema{
            type: :string,
            description:
              "the Ket env (`env_...`) that gets the metrics; default the connection's env_id"
          },
          error_ratio: %Schema{
            type: :number,
            minimum: 0,
            maximum: 1,
            description:
              "the share of failed requests in 15 minutes above which the monitor is degraded (default 0.05)"
          },
          backfill_days: %Schema{
            type: :integer,
            minimum: 0,
            maximum: 31,
            description:
              "days of history to read when the Worker is newly tracked (default 7, 0 = none)"
          }
        },
        [:script]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.CloudflareMetrics.Schemas, as: S
    OpenApiSpex.schema(Map.put(S.worker(), :title, "CloudflareWorkersTrackOutput"))
  end

  use Ket.Op,
    name: "cloudflare_workers.track",
    summary: "Track a Cloudflare Worker's metrics",
    description: """
    Reads a Worker's requests by status, errors, subrequests, CPU and wall time from Cloudflare's analytics every 5
    minutes into KRM metrics (cloudflare.worker.*) on a monitor named cf.<script>, and its last days of history in the
    background. The monitor is degraded while more than error_ratio of the requests of the last 15 minutes failed, and
    retired when the Worker is gone for a day. The connection needs Account Analytics (Read); with Workers Scripts
    (Read) a mistyped name is refused. Tracking a tracked Worker again changes env_id or error_ratio. Progress and
    errors: cloudflare_metrics.streams. Traffic of whole zones is a setting of the connection (traffic_zones).
    """,
    permission: "monitors:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/workers"},
    risk: :write,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare", script: "shop-api"},
        output:
          S.worker_example(%{
            monitor_id: nil,
            monitor: nil,
            state: nil,
            watermark: nil,
            present: nil,
            last_seen_at: nil,
            modified_on: nil,
            version: nil,
            crons: [],
            error_ratio: nil,
            backfill: %{
              days: 7,
              from: "2026-12-13T10:00:00Z",
              done_until: "2026-12-13T10:00:00Z",
              progress: 0.0
            }
          }),
        note: "a new Worker: the monitor appears with the first read, within a minute"
      }
    ]

  # Cloudflare is asked for the Worker's name before (outside) the Op's transaction
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, i} <- Ket.Cloudflare.install(opts[:target], input.id),
         {:ok, account} <- Workers.account(i, input.account_id),
         do: {:ok, Keyword.put(opts, :cloudflare_scripts, Workers.scripts(i, account))}
  end

  @impl true
  def run(_actor, input, opts) do
    attrs =
      Map.take(input, [:script, :account_id, :env_id, :error_ratio, :backfill_days])

    now = System.system_time(:millisecond)

    with {:ok, i} <- Ket.Cloudflare.install(opts[:target], input.id),
         {:ok, i, id, changes} <- Workers.track(i, attrs, opts[:cloudflare_scripts], now),
         do: {:ok, Poller.worker_view(i, id), changes}
  end
end

defmodule Ket.Ops.CloudflareWorkers.Untrack do
  @moduledoc "Op `cloudflare_workers.untrack` (28 §15.1)."
  alias Ket.Cloudflare.Workers
  alias Ket.Ops.CloudflareMetrics.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.CloudflareMetrics.Schemas, as: S

    OpenApiSpex.schema(
      S.input(
        "CloudflareWorkersUntrackInput",
        %{script: S.script(), account_id: S.account_id()},
        [:script]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    import Ket.Ops.Cloudflare.Schemas

    OpenApiSpex.schema(%{
      title: "CloudflareWorkersUntrackOutput",
      type: :object,
      properties: %{
        script: str("the Worker's name"),
        tracked: bool("false: Ket no longer reads it")
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_workers.untrack",
    summary: "Stop tracking a Cloudflare Worker",
    description: """
    Stops reading a Worker's metrics. Its monitor is retired (hidden on the nodes page, deleted after
    KET_CLOUDFLARE_RETIRED_KEEP_DAYS, 30 by default) and a running backfill stops. Stored metrics stay until their
    retention. Nothing changes at Cloudflare, and traces and logs the Worker sends to Ket keep arriving.
    """,
    permission: "monitors:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/workers/:script"},
    risk: :destructive,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare", script: "shop-api"},
        output: %{script: "shop-api", tracked: false},
        note: "stop reading shop-api"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- Ket.Cloudflare.install(opts[:target], input.id),
         {:ok, _i, _id, changes} <-
           Workers.untrack(i, Map.take(input, [:script, :account_id])),
         do: {:ok, %{script: input.script, tracked: false}, changes}
  end
end

defmodule Ket.Ops.CloudflareMetrics.Streams do
  @moduledoc "Op `cloudflare_metrics.streams` (28 §15.2, §15.3)."
  alias Ket.Cloudflare.Poller
  alias Ket.Ops.CloudflareMetrics.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.CloudflareMetrics.Schemas, as: S
    OpenApiSpex.schema(S.input("CloudflareMetricsStreamsInput", %{}))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    import Ket.Ops.Cloudflare.Schemas
    alias Ket.Ops.CloudflareMetrics.Schemas, as: S
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "CloudflareMetricsStreamsOutput",
      type: :object,
      properties: %{
        throttled: bool("a stream runs less often than every_s to stay within the budget"),
        paused_until: nts("Cloudflare's limit was reached: nothing is read before this time"),
        budget: %Schema{
          type: :object,
          properties: %{
            limit: int("GraphQL queries Cloudflare allows a user per 5 minutes"),
            share: %Schema{
              type: :number,
              description: "the part of it Ket may use (the connection's budget_share)"
            },
            planned: %Schema{
              type: :number,
              description: "queries per 5 minutes the streams use now, without a backfill"
            }
          }
        },
        streams: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{
                type: :string,
                enum: ["workers", "scripts", "zones", "security", "crons", "queues", "usage"],
                description:
                  "workers: metrics; scripts: which Workers exist and their deploys; zones: traffic; security: " <>
                    "firewall events stored from Logpush; crons: missed runs, from stored data; queues: backlog of " <>
                    "the queues they consume; usage: the month's usage and cost per account"
              },
              every_s: int("seconds between runs"),
              stretch: int("x1 to x16: how much the budget slows it down"),
              queries: int("GraphQL queries per run"),
              last_run_at: nts("the last run"),
              error: nstr("why the last run failed")
            }
          }
        },
        backfill_error: nstr("why the last backfill step failed; it is tried again each minute"),
        queues_error:
          nstr("why the accounts' queues could not be listed, e.g. the token lacks Queues Read"),
        workers: %Schema{type: :array, items: S.worker()},
        zones: %Schema{type: :array, items: S.zone()}
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_metrics.streams",
    summary: "Cloudflare metrics polling: streams, budget, tracked Workers",
    description: """
    How a cloudflare connection reads analytics: each stream with its interval, the stretch the query budget gives it,
    the queries per run, the last run and its error; whether Cloudflare's limit paused it; and every tracked Worker
    and traffic zone with its monitor and state, the time up to which metrics are stored, the error ratio of the last
    15 minutes and a backfill in progress. Calls nothing at Cloudflare. Empty workers: nothing is tracked yet
    (cloudflare_workers.track). The numbers themselves are KRM metrics: krm_metrics.query.
    """,
    permission: "monitors:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/streams"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare"},
        output: %{
          throttled: false,
          paused_until: nil,
          budget: %{limit: 300, share: 0.3, planned: 2.0},
          streams: [
            %{
              name: "workers",
              every_s: 300,
              stretch: 1,
              queries: 2,
              last_run_at: "2026-12-20T10:05:00Z",
              error: nil
            },
            %{
              name: "scripts",
              every_s: 900,
              stretch: 1,
              queries: 0,
              last_run_at: "2026-12-20T10:00:00Z",
              error: nil
            }
          ],
          backfill_error: nil,
          queues_error: nil,
          workers: [
            S.worker_example(%{
              backfill: %{
                days: 7,
                from: "2026-12-13T10:00:00Z",
                done_until: "2026-12-15T10:00:00Z",
                progress: 0.286
              }
            })
          ],
          zones: []
        },
        note: "one Worker, its first week still being read"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- Ket.Cloudflare.install(opts[:target], input.id), do: {:ok, Poller.view(i)}
  end
end

defmodule Ket.Ops.CloudflareMetrics.Backfill do
  @moduledoc "Op `cloudflare_metrics.backfill` (28 §15.3)."
  alias Ket.Cloudflare.{Poller, Workers}
  alias Ket.Ops.CloudflareMetrics.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.CloudflareMetrics.Schemas, as: S

    OpenApiSpex.schema(
      S.input("CloudflareMetricsBackfillInput", %{
        script: S.script(),
        account_id: S.account_id(),
        days: S.days("")
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    import Ket.Ops.Cloudflare.Schemas
    alias Ket.Ops.CloudflareMetrics.Schemas, as: S
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "CloudflareMetricsBackfillOutput",
      type: :object,
      properties: %{
        days: int("days asked for"),
        workers: %Schema{type: :array, items: S.worker(), description: "the queued Workers"}
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_metrics.backfill",
    summary: "Read a Worker's metric history from Cloudflare",
    description: """
    Reads up to 31 days (default 7) of the history of one tracked Worker (script), or of every tracked Worker without
    script, in the background: hourly values, one day per step, within the query budget, from the oldest day up to
    where the live metrics of the Worker begin. The 1 h and 1 d charts fill as it goes. Starting again replaces a
    running backfill. Gaps after a pause of Ket fill on their own (KET_CLOUDFLARE_METRICS_CATCHUP_H, 24 hours).
    Progress: cloudflare_metrics.streams.
    """,
    permission: "monitors:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/backfill"},
    risk: :write,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare", script: "shop-api", days: 31},
        output: %{
          days: 31,
          workers: [
            S.worker_example(%{
              backfill: %{
                days: 31,
                from: "2026-11-19T10:00:00Z",
                done_until: "2026-11-19T10:00:00Z",
                progress: 0.0
              }
            })
          ]
        },
        note: "everything Cloudflare still keeps"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    days = input.days || 7

    with {:ok, i} <- Ket.Cloudflare.install(opts[:target], input.id),
         {:ok, ids} <- ids(i, input) do
      i = Poller.backfill(i, ids, days, System.system_time(:millisecond))
      Poller.enqueue(i.id)

      {:ok, %{days: days, workers: Enum.map(ids, &Poller.worker_view(i, &1))},
       %{backfill: [nil, %{workers: ids, days: days}]}}
    end
  end

  defp ids(i, %{script: nil}) do
    case for %{kind: "worker", id: id} <- Workers.tracked(i), do: id do
      [] ->
        {:error,
         Ket.Error.new(
           :not_found,
           "This connection tracks no Worker yet, so there is no history to read. Track one with " <>
             "cloudflare_workers.track."
         )}

      ids ->
        {:ok, ids}
    end
  end

  defp ids(i, input) do
    with {:ok, account} <- Workers.account(i, input.account_id),
         {:ok, id} <- Workers.worker(i, account <> "/" <> input.script),
         do: {:ok, [id]}
  end
end
