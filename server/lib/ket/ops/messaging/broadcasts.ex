defmodule Ket.Ops.Messaging.BroadcastView do
  @moduledoc false
  # a broadcast: its journey fields plus the schedule and the latest run (05 §11.1–§11.2, roadmap #118)
  require OpenApiSpex
  alias Ket.Messaging.Broadcasts
  alias Ket.Ops.Messaging.JourneyView
  alias OpenApiSpex.Schema

  @run %Schema{
    type: :object,
    nullable: true,
    additionalProperties: true,
    properties: %{
      run: %Schema{type: :integer, nullable: true, description: "1 for the first run"},
      state: %Schema{
        type: :string,
        enum:
          Enum.uniq(~w(planning planned empty cancelled) ++ Ket.Messaging.BroadcastRun.statuses()),
        description: "a send_broadcast run (run_id set) has the run's status"
      },
      run_id: %Schema{
        type: :string,
        nullable: true,
        description: "`bcr_` id of a send_broadcast run (broadcasts.runs)"
      },
      winner: %Schema{type: :string, nullable: true, description: "the run's A/B winner"},
      version: %Schema{
        type: :integer,
        nullable: true,
        description: "the published version it sends"
      },
      started_at: %Schema{type: :string, format: :"date-time"},
      planned: %Schema{type: :integer, description: "recipients enrolled or queued so far"},
      chunks: %Schema{type: :integer, description: "pages of up to 1000 recipients"},
      planned_at: %Schema{type: :string, format: :"date-time", nullable: true},
      cancelled_at: %Schema{type: :string, format: :"date-time", nullable: true}
    },
    description: "the latest run"
  }

  OpenApiSpex.schema(%{
    title: "Broadcast",
    type: :object,
    properties:
      Map.merge(JourneyView.schema().properties, %{
        cohort: %Schema{
          type: :string,
          nullable: true,
          description: "the audience: coh_ id or key"
        },
        audience: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "the broadcast block's audience (include, match, exclude, where, limit, sample_seed)"
        },
        at: %Schema{type: :string, format: :"date-time", nullable: true, description: "first run"},
        recurrence: %Schema{
          type: :string,
          nullable: true,
          description: "rrule:FREQ=DAILY|WEEKLY|MONTHLY;INTERVAL;BYDAY;BYMONTHDAY;COUNT;UNTIL"
        },
        next_run_at: %Schema{type: :string, format: :"date-time", nullable: true},
        runs: %Schema{type: :integer, description: "runs started"},
        run: @run,
        eta_seconds: %Schema{
          type: :integer,
          nullable: true,
          description: "estimated seconds to enroll the planned recipients"
        }
      })
  })

  def render(j), do: Map.merge(JourneyView.render(j), Broadcasts.view(j))

  def example(over \\ %{}),
    do:
      JourneyView.example(%{
        key: "december-newsletter",
        name: "December newsletter",
        kind: "broadcast",
        draft: draft_example(),
        cohort: "coh_01h455vb4pex5vsknk084sn02q",
        audience: nil,
        at: "2026-12-10T09:00:00Z",
        recurrence: nil,
        next_run_at: "2026-12-10T09:00:00.000000Z",
        runs: 0,
        run: nil,
        eta_seconds: nil
      })
      |> Map.merge(over)

  def draft_example,
    do:
      Broadcasts.shortcut(%{
        cohort: "coh_01h455vb4pex5vsknk084sn02q",
        template: "newsletter",
        topic: "product_updates"
      })
end

defmodule Ket.Ops.Messaging.BroadcastsCreate do
  @moduledoc "Op `broadcasts.create` (05 §11.1, §16)."

  alias Ket.Messaging.Broadcasts
  alias Ket.Ops.Messaging.{BroadcastView, Schemas}
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "BroadcastsCreateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        key: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9_.-]{0,63}$"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 2000},
        cohort: %Schema{type: :string, description: "the audience: coh_ id or cohort key"},
        audience: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "instead of cohort: include parts ({cohort}, {list: aul_}, {filter: [rules]}), match any|all, " <>
              "exclude parts, where (KEX per recipient), limit, sample_seed"
        },
        broadcast: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "a full broadcast block (audience, channels, delivery, variants, ab, holdout, schedule, goal): one " <>
              "send_broadcast node sends it"
        },
        template: %Schema{type: :string, description: "tpl_ id or template key"},
        channel: Schemas.channel(),
        topic: %Schema{
          type: :string,
          description: "subscription topic key (default: the template's)"
        },
        connection: %Schema{
          type: :string,
          description: "chn_ id (default: the channel's connection)"
        },
        locale: %Schema{type: :string, maxLength: 35},
        draft: V.graph()
      },
      required: [:env_id, :key, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "broadcasts.create",
    summary: "Create a broadcast",
    description: """
    Creates a broadcast (a journey of kind broadcast that sends to a cohort's members at a time, once or on a
    recurrence) as a draft. The shortcut takes cohort and template (channel default email, optional topic,
    connection, locale) and builds one send node; audience (cohorts, lists, property filters, exclusions,
    sampling) instead of cohort, or a full broadcast block (channels, variants, A/B, holdout), builds one
    send_broadcast node; draft instead takes a full journey graph whose trigger is {type: broadcast} for
    follow-ups, waits or branches. Nothing is sent before broadcasts.schedule. Edit it
    like any journey (journeys.update_draft, journeys.test).
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: BroadcastView,
    http: {:post, "/api/v1/environments/:env_id/broadcasts"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "journeys.archive"},
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          key: "december-newsletter",
          name: "December newsletter",
          cohort: "coh_01h455vb4pex5vsknk084sn02q",
          template: "newsletter",
          topic: "product_updates"
        },
        output:
          BroadcastView.example(%{
            status: "draft",
            live_version: nil,
            draft_rev: 1,
            at: nil,
            next_run_at: nil
          }),
        note: "a newsletter to a cohort"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.merge(%{
        draft: V.plain(input.draft),
        audience: Schemas.plain(input.audience),
        broadcast: Schemas.plain(input.broadcast)
      })

    with :ok <- shortcut_ok(attrs),
         {:ok, j} <- Broadcasts.create(opts[:target], attrs),
         do: {:ok, BroadcastView.render(j)}
  end

  defp shortcut_ok(%{draft: d}) when is_map(d), do: :ok
  defp shortcut_ok(%{broadcast: b}) when is_map(b), do: :ok
  defp shortcut_ok(%{audience: a, template: t}) when is_map(a) and is_binary(t), do: :ok
  defp shortcut_ok(%{cohort: c, template: t}) when is_binary(c) and is_binary(t), do: :ok

  defp shortcut_ok(_),
    do:
      {:error,
       Ket.Error.new(
         :invalid_input,
         "pass cohort (or audience) and template, broadcast, or draft",
         %{field: "cohort"}
       )}
end

defmodule Ket.Ops.Messaging.BroadcastsSchedule do
  @moduledoc "Op `broadcasts.schedule` (05 §11.2, §16)."

  alias Ket.Messaging.{Broadcasts, Journeys}
  alias Ket.Ops.Messaging.{BroadcastView, JourneyVersionView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "BroadcastsScheduleInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        at: %Schema{
          type: :string,
          format: :"date-time",
          description: "first run (default now; at most a minute in the past)"
        },
        recurrence: %Schema{
          type: :string,
          maxLength: 500,
          description:
            "repeat: rrule:FREQ=DAILY|WEEKLY|MONTHLY with INTERVAL, BYDAY, BYMONTHDAY, COUNT, UNTIL (UTC)"
        },
        dry_run: %Schema{
          type: :boolean,
          description: "true: validate and estimate only; nothing is published or sent"
        }
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BroadcastsScheduleOutput",
      type: :object,
      properties: %{
        dry_run: %Schema{type: :boolean},
        broadcast: Ket.Ops.Messaging.BroadcastView,
        version: %Schema{allOf: [Ket.Ops.Messaging.JourneyVersionView], nullable: true},
        estimate: Ket.Ops.Messaging.JourneyEstimate,
        eta_seconds: %Schema{
          type: :integer,
          nullable: true,
          description: "estimated seconds to enroll the audience"
        }
      }
    })
  end

  use Ket.Op,
    name: "broadcasts.schedule",
    summary: "Schedule a broadcast",
    description: """
    Publishes the broadcast's draft and schedules it: at (default now) is the first run, recurrence (an rrule) repeats
    it at the same UTC time. Each run enrolls the cohort's members as of that moment in chunks of 1000 and messages
    them through the send pipeline (consent, topics, unsubscribes, suppressions, caps and quiet hours apply). The
    draft must pass journeys.validate. Scheduling again replaces the schedule. dry_run: true validates and returns
    the audience estimate (cohort size, a sample, eta_seconds) without publishing or sending.
    """,
    permission: "messaging:send",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/broadcasts/:id/schedule"},
    risk: :write,
    confirm: :always,
    dry_run: true,
    approval: true,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          id: "december-newsletter",
          at: "2026-12-10T09:00:00Z"
        },
        output: %{
          dry_run: false,
          broadcast: BroadcastView.example(),
          version: Map.put(JourneyVersionView.example(), :graph, BroadcastView.draft_example()),
          estimate: %{
            basis: "cohort",
            audience: 12_000,
            entries_per_day: nil,
            sample: ["usr_01h455vb4pex5vsknk084sn02q"]
          },
          eta_seconds: 26
        },
        note: "send on December 10 at 09:00 UTC"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env
    attrs = %{at: at(input.at), recurrence: input.recurrence}

    with {:ok, j} <- Journeys.get(env.id, input.id),
         {:ok, draft, _at} <- Broadcasts.scheduled_draft(j, attrs) do
      estimate = Journeys.estimate(env, %{j | draft: draft})

      if input.dry_run == true,
        do: dry(env, j, draft, estimate),
        else: schedule(actor, opts[:target], j, attrs, estimate)
    end
  end

  defp at(%DateTime{} = at), do: at
  defp at(s) when is_binary(s), do: s
  defp at(_), do: nil

  defp dry(env, j, draft, estimate) do
    case Journeys.validate(env, draft) do
      %{valid: true} ->
        {:ok,
         %{
           dry_run: true,
           broadcast: BroadcastView.render(%{j | draft: draft}),
           version: nil,
           estimate: estimate,
           eta_seconds: Broadcasts.eta_seconds(estimate.audience)
         }, :unchanged}

      %{errors: errors} ->
        {:error,
         Ket.Error.new(:invalid_input, "the broadcast has #{length(errors)} error(s)", %{
           errors: errors
         })}
    end
  end

  defp schedule(actor, target, j, attrs, estimate) do
    with {:ok, j, v} <-
           Broadcasts.schedule(target, j.id, attrs, actor.id || to_string(actor.kind)) do
      {:ok,
       %{
         dry_run: false,
         broadcast: BroadcastView.render(j),
         version: JourneyVersionView.render(v),
         estimate: estimate,
         eta_seconds: Broadcasts.eta_seconds(estimate.audience)
       },
       %{
         live_version: [nil, v.version],
         next_run_at: [nil, j.next_run_at],
         recurrence: [nil, attrs.recurrence]
       }}
    end
  end
end

defmodule Ket.Ops.Messaging.BroadcastsCancel do
  @moduledoc "Op `broadcasts.cancel` (05 §11.2, §16)."

  alias Ket.Messaging.Broadcasts
  alias Ket.Ops.Messaging.{BroadcastView, JourneysStatus, Schemas}
  alias OpenApiSpex.Schema

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BroadcastsCancelOutput",
      type: :object,
      properties: %{
        broadcast: Ket.Ops.Messaging.BroadcastView,
        exited: %Schema{type: :integer, description: "enrollments stopped before their next step"}
      }
    })
  end

  use Ket.Op,
    name: "broadcasts.cancel",
    summary: "Cancel a broadcast",
    description: """
    Cancels a broadcast: no further runs (one-off or recurring), a run being planned stops enrolling, and every
    recipient not yet messaged leaves before their next step (exited counts them). Messages already queued are not
    recalled. Schedule it again with broadcasts.schedule.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: JourneysStatus,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/broadcasts/:id/cancel"},
    risk: :write,
    confirm: :production,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter"},
        output: %{
          broadcast:
            BroadcastView.example(%{
              next_run_at: nil,
              runs: 1,
              run: %{
                "run" => 1,
                "state" => "cancelled",
                "version" => 1,
                "started_at" => "2026-12-10T09:00:00Z",
                "planned" => 4000,
                "chunks" => 4,
                "cancelled_at" => "2026-12-10T09:01:00Z"
              },
              eta_seconds: 9
            }),
          exited: 2400
        },
        note: "stop a run in progress"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, j, n} <- Broadcasts.cancel(opts[:target], input.id) do
      {:ok, %{broadcast: BroadcastView.render(j), exited: n}, %{next_run_at: [nil, nil]}}
    end
  end
end

defmodule Ket.Ops.Messaging.BroadcastsList do
  @moduledoc "Op `broadcasts.list` (05 §16)."

  alias Ket.Messaging.Broadcasts
  alias Ket.Messaging.Broadcasts.Stats
  alias Ket.Ops.Messaging.{BroadcastView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Messaging.Journeys
    alias Ket.Ops.Messaging.Schemas
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "BroadcastsListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("key or name"), %{
          env_id: Schemas.env_id(),
          status: %Schema{type: :string, enum: Journeys.statuses()},
          stats: %Schema{
            type: :boolean,
            default: false,
            description:
              "add run.stats to send_broadcast runs: delivered, clicks, click_rate, goals, goal_rate"
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "BroadcastsListOutput",
      type: :object,
      properties: %{
        broadcasts: %Schema{type: :array, items: Ket.Ops.Messaging.BroadcastView},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "broadcasts.list",
    summary: "List broadcasts",
    description:
      "Lists the environment's broadcasts by key with their schedule (at, recurrence, next_run_at) and latest run " <>
        "(state, planned recipients, ETA); filter status, search q (key or name); stats: true adds the latest " <>
        "run's delivered, click rate and goal rate; limit per page (default 50; pass next as after).",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/broadcasts"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), status: "live"},
        output: %{broadcasts: [BroadcastView.example()], next: nil},
        note: "scheduled broadcasts"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, {js, next}} <- Broadcasts.page(env_id, %{status: input.status}, Page.opts(input)) do
      views = Enum.map(js, &BroadcastView.render/1)
      views = if input.stats, do: with_stats(env_id, views), else: views
      {:ok, %{broadcasts: views, next: next}}
    end
  end

  # the latest send_broadcast run's light stats on each row; a failing analytics backend leaves them out
  defp with_stats(env_id, views) do
    ids = for %{run: %{"run_id" => "bcr_" <> _ = id}} <- views, do: id

    case Stats.summaries(env_id, ids) do
      {:ok, by} ->
        Enum.map(views, fn
          %{run: %{"run_id" => id} = run} = v when is_map_key(by, id) ->
            %{v | run: Map.put(run, "stats", by[id])}

          v ->
            v
        end)

      {:error, _} ->
        views
    end
  end
end
