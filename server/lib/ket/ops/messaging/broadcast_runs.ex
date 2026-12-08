defmodule Ket.Ops.Messaging.BroadcastRunView do
  @moduledoc false
  # one broadcast run (22 §3, §5, §7, roadmap #418)
  require OpenApiSpex
  alias Ket.Messaging.{BroadcastRun, Broadcasts.Runs}
  alias OpenApiSpex.Schema

  @at "2026-12-10T09:00:00.000000Z"

  OpenApiSpex.schema(%{
    title: "BroadcastRun",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`bcr_` id"},
      run: %Schema{type: :integer, description: "1 for the first run"},
      version: %Schema{type: :integer, description: "the published version it sends"},
      status: %Schema{type: :string, enum: BroadcastRun.statuses()},
      paused_from: %Schema{
        type: :string,
        nullable: true,
        description: "the status a paused run resumes"
      },
      at: %Schema{type: :string, format: :"date-time", description: "when the run sends"},
      mode: %Schema{type: :string, enum: ~w(off split test_then_winner), nullable: true},
      counts: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "planned recipients, per phase (holdout, test, remainder, all) and per variant"
      },
      phase: %Schema{type: :string, nullable: true, description: "the phase being sent"},
      winner: %Schema{type: :string, nullable: true, description: "the A/B winner's variant key"},
      winner_reason: %Schema{
        type: :string,
        nullable: true,
        description: "auto, fallback, manual or reused (a recurring run sending the last winner)"
      },
      decision: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "metric, per-variant rates and probability to be best, guardrail exclusions, reason"
      },
      error: %Schema{type: :string, nullable: true},
      planned_at: %Schema{type: :string, format: :"date-time", nullable: true},
      test_sent_at: %Schema{type: :string, format: :"date-time", nullable: true},
      decide_at: %Schema{type: :string, format: :"date-time", nullable: true},
      completed_at: %Schema{type: :string, format: :"date-time", nullable: true},
      cancelled_at: %Schema{type: :string, format: :"date-time", nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def render(r), do: Runs.view(r)

  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "bcr_01h455vb4pex5vsknk084sn02q",
          run: 1,
          version: 1,
          status: "deciding",
          paused_from: nil,
          at: @at,
          mode: "test_then_winner",
          counts: %{
            "recipients" => 12_000,
            "phases" => %{"test" => 2400, "remainder" => 9600},
            "variants" => %{"a" => 1200, "b" => 1200}
          },
          phase: nil,
          winner: nil,
          winner_reason: nil,
          decision: nil,
          error: nil,
          planned_at: @at,
          test_sent_at: "2026-12-10T09:04:00.000000Z",
          decide_at: "2026-12-10T13:04:00.000000Z",
          completed_at: nil,
          cancelled_at: nil,
          created_at: "2026-12-10T08:55:00.000000Z"
        },
        over
      )
end

defmodule Ket.Ops.Messaging.BroadcastRunRef do
  @moduledoc false
  # shared input of broadcasts.pause / resume: a broadcast and one of its runs
  require OpenApiSpex
  alias Ket.Messaging.Broadcasts.{Block, Runs}
  alias Ket.Messaging.{Journeys, Templates}
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias Ket.Ops.Messaging.{Schemas, TemplatePreview}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "BroadcastRunRefInput",
    type: :object,
    properties: %{
      env_id: Schemas.env_id(),
      id: V.id(),
      run: %Schema{type: :string, description: "`bcr_` id (default: the latest run)"}
    },
    required: [:env_id, :id],
    additionalProperties: false
  })

  def run_of(env, input) do
    with {:ok, j} <- Journeys.get(env.id, input.id),
         :ok <- broadcast(j),
         {:ok, r} <- Runs.get(j, Map.get(input, :run)),
         do: {:ok, j, r}
  end

  def broadcast(%{kind: "broadcast"}), do: :ok
  def broadcast(_), do: {:error, Ket.Error.new(:conflict, "not a broadcast")}

  # the broadcast block of the draft, checked and compiled
  def block(env, j) do
    with :ok <- broadcast(j), do: check_block(env, j.draft["broadcast"])
  end

  defp check_block(env, %{} = b) do
    case Block.check(env, b) do
      {:ok, c} -> {:ok, c}
      {:error, [{f, m} | _]} -> {:error, Ket.Error.new(:invalid_input, "#{f}: #{m}", %{field: f})}
    end
  end

  defp check_block(_env, _),
    do: {:error, Ket.Error.new(:invalid_input, "the broadcast has no broadcast block (variants)")}

  # the variant `key` (default the first) and its content on `channel` (default the first channel)
  def content(b, key, channel) do
    v = if key, do: Enum.find(b["variants"], &(&1["key"] == key)), else: hd(b["variants"])
    ch = channel || hd(b["channels"])["channel"]

    cond do
      is_nil(v) ->
        {:error, Ket.Error.new(:invalid_input, "no variant #{inspect(key)}", %{field: "variant"})}

      not is_map(v["content"][ch]) ->
        {:error, Ket.Error.new(:invalid_input, "no #{ch} content", %{field: "channel"})}

      ch == "in_app" ->
        {:error,
         Ket.Error.new(
           :invalid_input,
           "in-app content is an in-app message or survey; preview it there",
           %{
             field: "channel"
           }
         )}

      true ->
        {:ok, v["key"], ch, v["content"][ch]}
    end
  end

  def preview_fields,
    do: %{
      env_id: Schemas.env_id(),
      id: V.id(),
      variant: %Schema{type: :string, description: "variant key (default: the first)"},
      channel: Schemas.channel(),
      user_id: %Schema{
        type: :string,
        description: "`usr_` id to render for (default: a sample user)"
      },
      app_id: %Schema{type: :string, description: "or the user's app id"},
      locale: %Schema{type: :string, maxLength: 35},
      vars: %Schema{type: :object, additionalProperties: true, description: "extra sample vars"}
    }

  # the template, its preview input and options for `content` of a variant
  def template(env, input, content) do
    with :ok <- TemplatePreview.check_user(input),
         {:ok, t} <- Templates.get(env.project_id, content["template_id"]) do
      vars = Map.merge(content["vars"] || %{}, Schemas.plain(input.vars || %{}))

      pinput =
        TemplatePreview.input(env, %{
          app_id: input.app_id,
          user_id: input.user_id,
          vars: vars,
          event: nil,
          locale: input.locale || content["locale"]
        })

      opts = if v = content["template_version"], do: [version: v], else: []
      {:ok, t, pinput, opts}
    end
  end
end

defmodule Ket.Ops.Messaging.BroadcastsGet do
  @moduledoc "Op `broadcasts.get` (22 §8)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{BroadcastRunRef, BroadcastView, JourneysStatus, Schemas}

  use Ket.Op,
    name: "broadcasts.get",
    summary: "Read a broadcast",
    description:
      "Reads one broadcast (by jrn_ id or key): its draft (with the broadcast block: audience, channels, " <>
        "variants, A/B test, holdout, schedule, goal), status, schedule and latest run (status, planned " <>
        "recipients, winner). broadcasts.runs lists every run.",
    permission: "messaging:read",
    scope: :environment,
    input: JourneysStatus,
    output: BroadcastView,
    http: {:get, "/api/v1/environments/:env_id/broadcasts/:id"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter"},
        output: BroadcastView.example(),
        note: "a scheduled broadcast"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, j} <- Journeys.get(opts[:target].env_id, input.id),
         :ok <- BroadcastRunRef.broadcast(j),
         do: {:ok, BroadcastView.render(j)}
  end
end

defmodule Ket.Ops.Messaging.BroadcastsUpdate do
  @moduledoc "Op `broadcasts.update` (22 §8)."

  alias Ket.Messaging.{Broadcasts, Journeys}
  alias Ket.Ops.Messaging.{BroadcastRunRef, BroadcastView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "BroadcastsUpdateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 2000, nullable: true},
        broadcast: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "the broadcast block, replaced whole: audience, channels, delivery, variants, ab, holdout, schedule, goal"
        },
        expected_rev: %Schema{
          type: :integer,
          description: "the draft_rev you edited; a newer saved draft is a conflict"
        }
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "broadcasts.update",
    summary: "Edit a broadcast",
    description: """
    Saves a broadcast's draft block (broadcast, replaced whole: audience, channels and delivery, variants with
    content per channel, ab mode/metric/decision settings, holdout, schedule time mode and throttle, goal) and/or its
    name and description. A broadcast still on the one-send shortcut becomes a send_broadcast broadcast. Runs keep
    sending the published version until broadcasts.schedule publishes the draft; journeys.validate checks it. Pass
    expected_rev to fail with conflict instead of overwriting someone else's save.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: BroadcastView,
    http: {:patch, "/api/v1/environments/:env_id/broadcasts/:id"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          id: "december-newsletter",
          broadcast: %{
            "audience" => %{"include" => [%{"cohort" => "vip"}]},
            "channels" => [%{"channel" => "email"}],
            "variants" => [
              %{
                "key" => "a",
                "weight" => 50_000,
                "content" => %{"email" => %{"template" => "news-a"}}
              },
              %{
                "key" => "b",
                "weight" => 50_000,
                "content" => %{"email" => %{"template" => "news-b"}}
              }
            ],
            "ab" => %{"mode" => "test_then_winner", "test_fraction" => 20_000}
          },
          expected_rev: 3
        },
        output: BroadcastView.example(%{draft_rev: 4}),
        note: "an A/B test of two subject lines"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, j} <- Journeys.get(target.env_id, input.id),
         :ok <- BroadcastRunRef.broadcast(j) do
      attrs =
        input
        |> Ket.Op.params()
        |> Map.take([:name, :description, :expected_rev])
        |> then(
          &if(input.broadcast,
            do: Map.put(&1, :draft, draft(j, Schemas.plain(input.broadcast))),
            else: &1
          )
        )

      with {:ok, j} <- Journeys.update_draft(target, j.id, attrs),
           do: {:ok, BroadcastView.render(j), %{draft_rev: [nil, j.draft_rev]}}
    end
  end

  # the block replaces the draft's; a one-send shortcut becomes a send_broadcast graph with the same trigger
  defp draft(j, block) do
    nodes = j.draft["nodes"] || %{}

    if Enum.any?(nodes, fn {_, n} -> n["type"] == "send_broadcast" end) do
      Map.put(j.draft, "broadcast", block)
    else
      %{broadcast: block} |> Broadcasts.shortcut() |> Map.put("trigger", j.draft["trigger"])
    end
  end
end

defmodule Ket.Ops.Messaging.BroadcastsDuplicate do
  @moduledoc "Op `broadcasts.duplicate` (22 §8)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{BroadcastRunRef, BroadcastView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "BroadcastsDuplicateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        key: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9_.-]{0,63}$"},
        name: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 200,
          description: "default: the name + (copy)"
        }
      },
      required: [:env_id, :id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "broadcasts.duplicate",
    summary: "Duplicate a broadcast",
    description:
      "Copies a broadcast's draft (audience, channels, variants, A/B test, holdout, schedule settings, goal) into a " <>
        "new draft broadcast with key (and name, default the name + (copy)). The schedule time and recurrence are " <>
        "not copied; nothing is sent before broadcasts.schedule.",
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: BroadcastView,
    http: {:post, "/api/v1/environments/:env_id/broadcasts/:id/duplicate"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "journeys.archive"},
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          id: "december-newsletter",
          key: "january-newsletter"
        },
        output:
          BroadcastView.example(%{
            key: "january-newsletter",
            name: "December newsletter (copy)",
            status: "draft",
            live_version: nil,
            draft_rev: 1,
            at: nil,
            next_run_at: nil
          }),
        note: "start next month's newsletter from this one"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, j} <- Journeys.get(target.env_id, input.id),
         :ok <- BroadcastRunRef.broadcast(j) do
      trigger = Map.drop(j.draft["trigger"] || %{}, ["at", "recurrence"])

      with {:ok, copy} <-
             Journeys.create(target, %{
               key: input.key,
               name: input.name || j.name <> " (copy)",
               description: j.description,
               draft: Map.put(j.draft, "trigger", trigger)
             }),
           do: {:ok, BroadcastView.render(copy)}
    end
  end
end

defmodule Ket.Ops.Messaging.BroadcastsPreview do
  @moduledoc "Op `broadcasts.preview` (22 §8)."

  alias Ket.Messaging.{Journeys, Templates}
  alias Ket.Ops.Messaging.{BroadcastRunRef, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BroadcastsPreviewInput",
      type: :object,
      properties: BroadcastRunRef.preview_fields(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BroadcastsPreviewOutput",
      type: :object,
      properties: %{
        variant: %Schema{type: :string},
        channel: %Schema{type: :string},
        template: %Schema{type: :string, description: "the template key"},
        version: %Schema{type: :integer, description: "the template version sent"},
        locale: %Schema{type: :string},
        subject: %Schema{type: :string, nullable: true},
        preheader: %Schema{type: :string, nullable: true},
        html: %Schema{type: :string, nullable: true},
        text: %Schema{type: :string, nullable: true},
        data: %Schema{nullable: true, description: "json bodies (webhook): the rendered value"},
        errors: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description: "unknown variables and render errors"
        }
      }
    })
  end

  use Ket.Op,
    name: "broadcasts.preview",
    summary: "Preview a broadcast variant",
    description: """
    Renders one variant (default the first) of a broadcast's draft on one channel (default the first) as a user of
    the environment would get it (user_id or app_id; else a sample user), with the variant's vars plus sample vars,
    in a locale. Stored templates render the version the draft pins, repo templates the env's deploy. Unknown
    variables are errors here. Nothing is sent or recorded.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/broadcasts/:id/preview"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          id: "december-newsletter",
          variant: "b",
          app_id: "user-42"
        },
        output: %{
          variant: "b",
          channel: "email",
          template: "news-b",
          version: 2,
          locale: "en",
          subject: "Ada, your December picks",
          preheader: nil,
          html: "<p>Hi Ada</p>",
          text: "Hi Ada",
          data: nil,
          errors: []
        },
        note: "variant b for one user"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env

    with {:ok, j} <- Journeys.get(env.id, input.id),
         {:ok, b} <- BroadcastRunRef.block(env, j),
         {:ok, key, ch, content} <- BroadcastRunRef.content(b, input.variant, input.channel),
         {:ok, t, pinput, popts} <- BroadcastRunRef.template(env, input, content),
         {:ok, p} <- Templates.preview(t, env, pinput, popts) do
      m = p.message

      {:ok,
       %{
         variant: key,
         channel: ch,
         template: t.key,
         version: p.version,
         locale: m["locale"],
         subject: m["subject"],
         preheader: m["preheader"],
         html: m["html"],
         text: m["text"],
         data: m["data"],
         errors: p.errors
       }, :unchanged}
    end
  end
end

defmodule Ket.Ops.Messaging.BroadcastsSendTest do
  @moduledoc "Op `broadcasts.send_test` (22 §8)."

  alias Ket.Messaging.{Journeys, Templates}
  alias Ket.Ops.Messaging.{BroadcastRunRef, Schemas, TemplatesSendTest}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BroadcastsSendTestInput",
      type: :object,
      properties: BroadcastRunRef.preview_fields(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BroadcastsSendTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        variant: %Schema{type: :string},
        channel: %Schema{type: :string},
        to: %Schema{type: :string, nullable: true, description: "email: the member's own address"},
        provider_message_id: %Schema{type: :string, nullable: true},
        error: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "broadcasts.send_test",
    summary: "Send a broadcast variant test to yourself",
    description: """
    Renders one variant of a broadcast's draft like broadcasts.preview (unknown variables refuse the send) and sends
    it once, subject prefixed [Test]: email only to the calling member's own address, webhook/Slack/Discord to the
    channel's connection. Outside the send pipeline, the run and the delivery log. Needs a member (or an agent
    acting for one).
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/broadcasts/:id/test"},
    risk: :egress,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter", variant: "a"},
        output: %{
          ok: true,
          variant: "a",
          channel: "email",
          to: "me@example.com",
          provider_message_id: "b7bc2f4a-e38e-4336-af7d-e6c392c2f817",
          error: nil
        },
        note: "variant a to my inbox"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env

    with {:ok, j} <- Journeys.get(env.id, input.id),
         {:ok, b} <- BroadcastRunRef.block(env, j),
         {:ok, key, ch, content} <- BroadcastRunRef.content(b, input.variant, input.channel),
         {:ok, t, pinput, popts} <- BroadcastRunRef.template(env, input, content),
         {:ok, to} <- TemplatesSendTest.recipient(actor, t),
         connection = Enum.find(b["channels"], &(&1["channel"] == ch))["connection"],
         {:ok, out} <-
           Templates.send_test(t, env, to, pinput, popts ++ [connection_id: connection]) do
      {:ok, Map.merge(out, %{to: to, variant: key, channel: ch}), :unchanged}
    end
  end
end

defmodule Ket.Ops.Messaging.BroadcastsPause do
  @moduledoc "Op `broadcasts.pause` (22 §7.2, §8)."

  alias Ket.Messaging.Broadcasts.Runs
  alias Ket.Ops.Messaging.{BroadcastRunRef, BroadcastRunView, Schemas}

  use Ket.Op,
    name: "broadcasts.pause",
    summary: "Pause a broadcast run",
    description: """
    Pauses a broadcast run (default the latest): no new pages of recipients are sent and queued chunks wait; a
    pending A/B decision waits too. Messages already handed to the send pipeline still go out. broadcasts.resume
    continues where it stopped. Pausing the broadcast's future runs is broadcasts.cancel.
    """,
    permission: "messaging:send",
    scope: :environment,
    input: BroadcastRunRef,
    output: BroadcastRunView,
    http: {:post, "/api/v1/environments/:env_id/broadcasts/:id/pause"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "broadcasts.resume"},
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter"},
        output:
          BroadcastRunView.example(%{status: "paused", paused_from: "sending", phase: "test"}),
        note: "hold a run mid-send"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, _j, r} <- BroadcastRunRef.run_of(opts[:target].env, input),
         {:ok, r2} <- Runs.pause(r),
         do: {:ok, BroadcastRunView.render(r2), %{status: [r.status, r2.status]}}
  end
end

defmodule Ket.Ops.Messaging.BroadcastsResume do
  @moduledoc "Op `broadcasts.resume` (22 §7.2, §8)."

  alias Ket.Messaging.Broadcasts.Runs
  alias Ket.Ops.Messaging.{BroadcastRunRef, BroadcastRunView, Schemas}

  use Ket.Op,
    name: "broadcasts.resume",
    summary: "Resume a broadcast run",
    description: """
    Resumes a paused broadcast run (default the latest) from where it stopped: the remaining recipients of the
    phase being sent are messaged (nobody twice), or a pending A/B decision is taken. Always asks for confirmation
    from agents and MCP clients: it sends messages to real users.
    """,
    permission: "messaging:send",
    scope: :environment,
    input: BroadcastRunRef,
    output: BroadcastRunView,
    http: {:post, "/api/v1/environments/:env_id/broadcasts/:id/resume"},
    risk: :write,
    confirm: :always,
    toolset: :messaging,
    undo: {:inverse, "broadcasts.pause"},
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter"},
        output: BroadcastRunView.example(%{status: "sending", phase: "test"}),
        note: "continue a paused run"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, _j, r} <- BroadcastRunRef.run_of(opts[:target].env, input),
         {:ok, r2} <- Runs.resume(r),
         do: {:ok, BroadcastRunView.render(r2), %{status: [r.status, r2.status]}}
  end
end

defmodule Ket.Ops.Messaging.BroadcastsSelectWinner do
  @moduledoc "Op `broadcasts.select_winner` (22 §5.2, §8)."

  alias Ket.Messaging.Broadcasts.Runs
  alias Ket.Ops.Messaging.{BroadcastRunRef, BroadcastRunView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "BroadcastsSelectWinnerInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        run: %Schema{type: :string, description: "`bcr_` id (default: the latest run)"},
        variant: %Schema{type: :string, description: "the winning variant's key"}
      },
      required: [:env_id, :id, :variant],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "broadcasts.select_winner",
    summary: "Pick a broadcast A/B winner",
    description: """
    Picks the winner of a test_then_winner broadcast run (default the latest) by hand while it is deciding or
    waiting for a manual pick (fallback manual): the winner is recorded (winner_reason manual) and the remainder
    of the audience is sent the winner's content at once. Fails once a winner is chosen. Always asks for
    confirmation from agents and MCP clients.
    """,
    permission: "messaging:send",
    scope: :environment,
    input: Input,
    output: BroadcastRunView,
    http: {:post, "/api/v1/environments/:env_id/broadcasts/:id/winner"},
    risk: :write,
    confirm: :always,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter", variant: "b"},
        output:
          BroadcastRunView.example(%{
            status: "sending",
            phase: "remainder",
            winner: "b",
            winner_reason: "manual",
            decision: %{"metric" => "click_rate", "reason" => "picked by hand"}
          }),
        note: "send variant b to the rest"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, _j, r} <- BroadcastRunRef.run_of(opts[:target].env, input),
         {:ok, r2} <- Runs.select_winner(r, input.variant, actor.id || to_string(actor.kind)),
         do: {:ok, BroadcastRunView.render(r2), %{winner: [r.winner, r2.winner]}}
  end
end

defmodule Ket.Ops.Messaging.BroadcastsRuns do
  @moduledoc "Op `broadcasts.runs` (22 §8)."

  alias Ket.Messaging.Broadcasts.Runs
  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{BroadcastRunRef, BroadcastRunView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "BroadcastsRunsInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: Schemas.env_id(),
          id: V.id(),
          run: %OpenApiSpex.Schema{type: :string, description: "`bcr_` id: only this run"}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "BroadcastsRunsOutput",
      type: :object,
      properties: %{
        runs: %Schema{type: :array, items: Ket.Ops.Messaging.BroadcastRunView},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "broadcasts.runs",
    summary: "List a broadcast's runs",
    description:
      "Lists a broadcast's runs, newest first: status (planning, scheduled, sending, deciding, waiting_for_winner, " <>
        "paused, completed, cancelled, failed, empty), planned recipients per phase and variant, the A/B winner " <>
        "with its reason and decision data, and times; limit per page (default 50; pass next as after), or one " <>
        "run by its id (run).",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/broadcasts/:id/runs"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter"},
        output: %{runs: [BroadcastRunView.example()], next: nil},
        note: "a run deciding its A/B test"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, j} <- Journeys.get(opts[:target].env_id, input.id),
         :ok <- BroadcastRunRef.broadcast(j),
         {:ok, {runs, next}} <- page(j, input),
         do: {:ok, %{runs: Enum.map(runs, &BroadcastRunView.render/1), next: next}}
  end

  # one run (the run page, #421) or a page of them
  defp page(j, %{run: id}) when is_binary(id) do
    with {:ok, r} <- Runs.get(j, id), do: {:ok, {[r], nil}}
  end

  defp page(j, input), do: Runs.page(j, Page.opts(input))
end

defmodule Ket.Ops.Messaging.BroadcastsRecipients do
  @moduledoc "Op `broadcasts.recipients` (22 §8)."

  alias Ket.Messaging.Broadcasts.Runs
  alias Ket.Ops.Messaging.{BroadcastRunRef, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "BroadcastsRecipientsInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: Schemas.env_id(),
          id: V.id(),
          run: %Schema{type: :string, description: "`bcr_` id (default: the latest run)"},
          phase: %Schema{type: :string, enum: ~w(holdout test remainder all)},
          variant: %Schema{type: :string}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "BroadcastsRecipientsOutput",
      type: :object,
      properties: %{
        recipients: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              user_id: %Schema{type: :string},
              phase: %Schema{type: :string, enum: ~w(holdout test remainder all)},
              variant: %Schema{
                type: :string,
                nullable: true,
                description: "the remainder's is the winner"
              },
              slot_at: %Schema{type: :string, format: :"date-time"},
              deliveries: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  properties: %{
                    delivery_id: %Schema{type: :string},
                    channel: %Schema{type: :string},
                    status: %Schema{type: :string},
                    reason: %Schema{type: :string, nullable: true}
                  }
                }
              }
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "broadcasts.recipients",
    summary: "List a broadcast run's recipients",
    description: """
    Lists the recipients of a broadcast run (default the latest) by user id: their phase (holdout: never sent;
    test; remainder; all), variant (the remainder's is the winner once chosen), send slot and the deliveries the
    run made for them (channel, status, reason; holdout recipients have none). Filter by phase or variant; limit
    per page (default 50, at most 200; pass next as after).
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/broadcasts/:id/recipients"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "december-newsletter", phase: "test"},
        output: %{
          recipients: [
            %{
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              phase: "test",
              variant: "b",
              slot_at: "2026-12-10T09:00:00.000Z",
              deliveries: [
                %{
                  delivery_id: "dlv_01h455vb4pex5vsknk084sn02q",
                  channel: "email",
                  status: "clicked",
                  reason: nil
                }
              ]
            }
          ],
          next: nil
        },
        note: "who got the test"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, _j, r} <- BroadcastRunRef.run_of(opts[:target].env, input),
         do: Runs.recipients(r, %{phase: input.phase, variant: input.variant}, Page.opts(input))
  end
end
