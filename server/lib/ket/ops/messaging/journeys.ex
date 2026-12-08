defmodule Ket.Ops.Messaging.JourneyViews do
  @moduledoc false
  # shared fields, views and examples of the journeys.* Ops (05 §11.1–§11.2, §16, roadmap #117)
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  @jrn "jrn_01h455vb4pex5vsknk084sn02q"
  @enr "enr_01h455vb4pex5vsknk084sn02q"
  @usr "usr_01h455vb4pex5vsknk084sn02q"
  @at "2026-03-01T10:00:00.000Z"

  def jrn_example, do: @jrn
  def enr_example, do: @enr
  def usr_example, do: @usr

  def id, do: %Schema{type: :string, description: "`jrn_` id or the journey key"}

  def graph,
    do: %Schema{
      type: :object,
      additionalProperties: true,
      description:
        "the journey graph (05 §11.1): schema 1, trigger, entry, exit_on, goal, on_error, start, nodes {id: node}"
    }

  def user,
    do: %Schema{
      oneOf: [
        %Schema{type: :string, description: "`usr_` id"},
        %Schema{
          type: :object,
          properties: %{app_id: %Schema{type: :string, minLength: 1, maxLength: 256}},
          required: [:app_id]
        }
      ],
      description: "a `usr_` id or {app_id}"
    }

  def issue,
    do: %Schema{
      type: :object,
      properties: %{
        node: %Schema{type: :string, nullable: true, description: "node id; null for the journey"},
        field: %Schema{type: :string},
        message: %Schema{type: :string}
      }
    }

  def graph_example,
    do: %{
      "schema" => 1,
      "trigger" => %{"type" => "event", "event" => "signup_completed"},
      "entry" => %{"reentry" => "never"},
      "exit_on" => [%{"event" => "subscription_started"}],
      "start" => "n1",
      "nodes" => %{
        "n1" => %{"type" => "wait", "duration_ms" => 86_400_000, "next" => "n2"},
        "n2" => %{"type" => "send", "channel" => "email", "template" => "welcome", "next" => "n3"},
        "n3" => %{"type" => "exit"}
      }
    }

  def at, do: @at

  # cast nested JSON (structs or atom keys) back to plain string-keyed maps
  def plain(nil), do: nil
  def plain(v), do: Schemas.plain(v)
end

defmodule Ket.Ops.Messaging.JourneyView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Journey",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`jrn_` id"},
      env_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      kind: %Schema{type: :string, enum: ~w(triggered broadcast)},
      status: %Schema{type: :string, enum: ~w(draft live paused archived)},
      live_version: %Schema{
        type: :integer,
        nullable: true,
        description: "the version new enrollments use"
      },
      draft: V.graph(),
      draft_rev: %Schema{
        type: :integer,
        description: "pass as expected_rev to journeys.update_draft"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def render(j),
    do: %{
      id: j.id,
      env_id: j.env_id,
      key: j.key,
      name: j.name,
      description: j.description,
      kind: j.kind,
      status: j.status,
      live_version: j.live_version,
      draft: j.draft,
      draft_rev: j.draft_rev,
      created_at: j.inserted_at,
      updated_at: j.updated_at
    }

  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: V.jrn_example(),
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "onboarding",
          name: "Onboarding",
          description: nil,
          kind: "triggered",
          status: "live",
          live_version: 1,
          draft: V.graph_example(),
          draft_rev: 3,
          created_at: V.at(),
          updated_at: V.at()
        },
        over
      )
end

defmodule Ket.Ops.Messaging.JourneyVersionView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "JourneyVersion",
    type: :object,
    properties: %{
      version: %Schema{type: :integer},
      graph: V.graph(),
      events: %Schema{
        type: :object,
        additionalProperties: true,
        description: "event names it watches: start, wait, exit, goal"
      },
      published_by: %Schema{type: :string},
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def render(v),
    do: %{
      version: v.version,
      graph: v.graph,
      events: v.compiled["events"] || %{},
      published_by: v.published_by,
      created_at: v.inserted_at
    }

  def example,
    do: %{
      version: 1,
      graph: V.graph_example(),
      events: %{
        "start" => ["signup_completed"],
        "wait" => [],
        "exit" => ["subscription_started"],
        "goal" => []
      },
      published_by: "mem_01h455vb4pex5vsknk084sn02q",
      created_at: V.at()
    }
end

defmodule Ket.Ops.Messaging.EnrollmentView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "JourneyEnrollment",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`enr_` id"},
      journey_id: %Schema{type: :string},
      version: %Schema{type: :integer, description: "negative: a test-mode snapshot of the draft"},
      user_id: %Schema{type: :string},
      app_user_id: %Schema{type: :string, nullable: true},
      node: %Schema{type: :string, description: "the current node"},
      step_seq: %Schema{type: :integer},
      state: %Schema{type: :string, enum: ~w(active waiting completed exited failed)},
      waiting_for: %Schema{
        type: :string,
        nullable: true,
        description: "an event name, or $resume while the journey is paused"
      },
      next_at: %Schema{type: :string, format: :"date-time", nullable: true},
      vars: %Schema{type: :object, additionalProperties: true},
      goal_reached_at: %Schema{type: :string, format: :"date-time", nullable: true},
      test: %Schema{type: :boolean},
      trace: %Schema{
        type: :array,
        nullable: true,
        items: %Schema{type: :object, additionalProperties: true},
        description:
          "test mode: one entry per node run (node, type, port, status, at, duration_ms, details)"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc "`mask?`: the caller lacks pii:read, so the uploaded list columns in `vars[\"$list\"]` are masked."
  def render(e, mask? \\ false),
    do: %{
      id: e.id,
      journey_id: e.journey_id,
      version: e.version,
      user_id: e.user_id,
      app_user_id: e.app_user_id,
      node: e.node,
      step_seq: e.step_seq,
      state: e.state,
      waiting_for: e.waiting_for,
      next_at: e.next_at,
      vars: vars(e.vars, mask?),
      goal_reached_at: e.goal_reached_at,
      test: e.test,
      trace: e.trace,
      created_at: e.inserted_at,
      updated_at: e.updated_at
    }

  # list columns are free-form uploaded data (audience_lists.members masks them the same way)
  defp vars(%{"$list" => %{} = l} = v, true),
    do: %{v | "$list" => Map.new(l, fn {k, _} -> {k, "[pii]"} end)}

  defp vars(v, _mask?), do: v

  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: V.enr_example(),
          journey_id: V.jrn_example(),
          version: 1,
          user_id: V.usr_example(),
          app_user_id: "user-42",
          node: "n1",
          step_seq: 1,
          state: "waiting",
          waiting_for: nil,
          next_at: "2026-03-02T10:00:00.000Z",
          vars: %{"plan" => "free"},
          goal_reached_at: nil,
          test: false,
          trace: nil,
          created_at: V.at(),
          updated_at: V.at()
        },
        over
      )
end

defmodule Ket.Ops.Messaging.JourneysCreate do
  @moduledoc "Op `journeys.create` (05 §11.1)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{JourneyView, Schemas}
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "JourneysCreateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        key: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9_.-]{0,63}$"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 2000},
        draft: V.graph()
      },
      required: [:env_id, :key, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "journeys.create",
    summary: "Create a journey",
    description: """
    Creates a journey (a multi-step flow per user: waits, branches, A/B splits, sends, in-app messages, actions,
    offers) in the environment, as a draft. draft is the graph (default: an api trigger and one exit node); edit it
    with journeys.update_draft, check it with journeys.validate, then journeys.publish. Nothing runs before a
    publish. The key is fixed after creation and unique in the environment.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: JourneyView,
    http: {:post, "/api/v1/environments/:env_id/journeys"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "journeys.archive"},
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          key: "onboarding",
          name: "Onboarding",
          draft: V.graph_example()
        },
        output: JourneyView.example(%{status: "draft", live_version: nil, draft_rev: 1}),
        note: "a welcome email a day after signup"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.take([:key, :name, :description])
      |> Map.put(:draft, V.plain(input.draft))

    with {:ok, j} <- Journeys.create(opts[:target], attrs), do: {:ok, JourneyView.render(j)}
  end
end

defmodule Ket.Ops.Messaging.JourneysUpdateDraft do
  @moduledoc "Op `journeys.update_draft` (05 §11.1, §11.9)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{JourneyView, Schemas}
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "JourneysUpdateDraftInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 2000, nullable: true},
        draft: V.graph(),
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
    name: "journeys.update_draft",
    summary: "Save a journey's draft",
    description: """
    Saves a journey's draft graph (replaced whole) and/or its name and description. The live version keeps running
    until the next journeys.publish. Pass expected_rev (the draft_rev you read) to fail with conflict instead of
    overwriting someone else's save. The draft is not validated here (journeys.validate does that); it must be a
    JSON object of at most 256 KB. Node canvas positions ({x, y} under canvas) are kept as given.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: JourneyView,
    http: {:patch, "/api/v1/environments/:env_id/journeys/:id"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          id: "onboarding",
          draft: V.graph_example(),
          expected_rev: 2
        },
        output: JourneyView.example(),
        note: "save the edited graph"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.take([:name, :description, :expected_rev])
      |> then(&if(input.draft, do: Map.put(&1, :draft, V.plain(input.draft)), else: &1))

    with {:ok, j} <- Journeys.update_draft(opts[:target], input.id, attrs),
         do: {:ok, JourneyView.render(j), %{draft_rev: [nil, j.draft_rev]}}
  end
end

defmodule Ket.Ops.Messaging.JourneysValidate do
  @moduledoc "Op `journeys.validate` (05 §11.1)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "JourneysValidateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        graph: %Schema{
          allOf: [V.graph()],
          description: "an unsaved graph to check instead of the saved draft"
        }
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V

    OpenApiSpex.schema(%{
      title: "JourneysValidateOutput",
      type: :object,
      properties: %{
        valid: %Schema{type: :boolean},
        errors: %Schema{type: :array, items: V.issue()},
        warnings: %Schema{type: :array, items: V.issue()},
        events: %Schema{type: :object, additionalProperties: true, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "journeys.validate",
    summary: "Check a journey graph",
    description: """
    Runs the publish checks on the saved draft (or on graph, unsaved): trigger, entry rules, exit_on, goal, every
    node's fields (templates and their channel, flags, connections, KEX conditions), that every next/case/arm/port
    target exists, that loops pass through a wait of at least 1 h, at most 200 nodes. errors carry the node and
    field they concern (node null for journey-level ones); warnings (unreachable nodes) do not block a publish.
    events lists the event names the journey would watch. Changes nothing.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/journeys/:id/validate"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding"},
        output: %{
          valid: false,
          errors: [
            %{node: "n2", field: "template", message: "template \"welcome\" not found"}
          ],
          warnings: [],
          events: %{"start" => ["signup_completed"], "wait" => [], "exit" => [], "goal" => []}
        },
        note: "a send node names a missing template"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env

    with {:ok, j} <- Journeys.get(env.id, input.id) do
      r = Journeys.validate(env, V.plain(input.graph) || j.draft)
      {:ok, %{r | errors: issues(r.errors), warnings: issues(r.warnings)}}
    end
  end

  defp issues(list),
    do: Enum.map(list, &%{node: &1["node"], field: &1["field"], message: &1["message"]})
end

defmodule Ket.Ops.Messaging.JourneyEstimate do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "JourneyAudienceEstimate",
    type: :object,
    properties: %{
      basis: %Schema{type: :string, enum: ~w(cohort event api)},
      audience: %Schema{type: :integer, nullable: true, description: "cohort members now"},
      entries_per_day: %Schema{
        type: :number,
        nullable: true,
        description: "trigger events per day (30-day average)"
      },
      sample: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "up to 10 usr_ ids"
      }
    }
  })

  def example, do: %{basis: "event", audience: nil, entries_per_day: 42.5, sample: []}
end

defmodule Ket.Ops.Messaging.JourneysEstimateAudience do
  @moduledoc "Op `journeys.estimate_audience` (05 §16)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{JourneyEstimate, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "JourneysEstimateAudienceInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id()
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "journeys.estimate_audience",
    summary: "Estimate a journey's audience",
    description: """
    Estimates who the draft's trigger would reach: for a cohort trigger the cohort's latest size and up to 10
    sample members (usr_ ids); for an event trigger the event's 30-day volume per day (an upper bound on entries
    per day, before entry rules); for an api trigger nothing (callers decide). Use it before journeys.publish.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: JourneyEstimate,
    http: {:get, "/api/v1/environments/:env_id/journeys/:id/estimate"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding"},
        output: JourneyEstimate.example(),
        note: "an event-triggered journey"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env
    with {:ok, j} <- Journeys.get(env.id, input.id), do: {:ok, Journeys.estimate(env, j)}
  end
end

defmodule Ket.Ops.Messaging.JourneysPublish do
  @moduledoc "Op `journeys.publish` (05 §11.1, §16)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{JourneyEstimate, JourneyVersionView, JourneyView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "JourneysPublishInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        dry_run: %Schema{
          type: :boolean,
          description: "true: validate and estimate the audience only; nothing is published"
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
      title: "JourneysPublishOutput",
      type: :object,
      properties: %{
        dry_run: %Schema{type: :boolean},
        journey: Ket.Ops.Messaging.JourneyView,
        version: %Schema{allOf: [Ket.Ops.Messaging.JourneyVersionView], nullable: true},
        estimate: Ket.Ops.Messaging.JourneyEstimate
      }
    })
  end

  use Ket.Op,
    name: "journeys.publish",
    summary: "Publish a journey",
    description: """
    Publishes the draft as the journey's next version and makes the journey live: its trigger starts enrolling
    real users and its nodes message them. The draft must pass journeys.validate (else invalid_input with
    details.errors). Users already enrolled stay on their version; a paused journey stays paused. Stored templates
    are pinned to their current version; repo templates follow the environment's deployed commit. dry_run: true
    validates and returns the audience estimate (size and a sample of up to 10 users) without publishing.
    """,
    permission: "messaging:send",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/journeys/:id/publish"},
    risk: :write,
    confirm: :always,
    dry_run: true,
    approval: true,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding"},
        output: %{
          dry_run: false,
          journey: JourneyView.example(),
          version: JourneyVersionView.example(),
          estimate: JourneyEstimate.example()
        },
        note: "go live"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env

    with {:ok, j} <- Journeys.get(env.id, input.id) do
      estimate = Journeys.estimate(env, j)

      if input.dry_run == true,
        do: dry(env, j, estimate),
        else: publish(actor, opts[:target], j, estimate)
    end
  end

  defp dry(env, j, estimate) do
    case Journeys.validate(env, j.draft) do
      %{valid: true} ->
        {:ok, %{dry_run: true, journey: JourneyView.render(j), version: nil, estimate: estimate},
         :unchanged}

      %{errors: errors} ->
        {:error,
         Ket.Error.new(:invalid_input, "the journey has #{length(errors)} error(s)", %{
           errors: errors
         })}
    end
  end

  defp publish(actor, target, j, estimate) do
    with {:ok, j, v} <- Journeys.publish(target, j.id, actor.id || to_string(actor.kind)) do
      {:ok,
       %{
         dry_run: false,
         journey: JourneyView.render(j),
         version: JourneyVersionView.render(v),
         estimate: estimate
       }, %{live_version: [nil, v.version], status: [nil, j.status]}}
    end
  end
end

defmodule Ket.Ops.Messaging.JourneysStatus do
  @moduledoc false
  # shared input of journeys.pause / resume / archive
  require OpenApiSpex
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias Ket.Ops.Messaging.Schemas

  OpenApiSpex.schema(%{
    title: "JourneysStatusInput",
    type: :object,
    properties: %{
      env_id: Schemas.env_id(),
      id: V.id()
    },
    required: [:env_id, :id],
    additionalProperties: false
  })
end

defmodule Ket.Ops.Messaging.JourneysPause do
  @moduledoc "Op `journeys.pause` (05 §11.2)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{JourneysStatus, JourneyView, Schemas}

  use Ket.Op,
    name: "journeys.pause",
    summary: "Pause a journey",
    description: """
    Pauses a live journey: no new enrollments, and every enrolled user stops at their next step (nothing is sent)
    until journeys.resume. Waits keep counting; a user whose wait ended while paused continues on resume.
    """,
    permission: "messaging:send",
    scope: :environment,
    input: JourneysStatus,
    output: JourneyView,
    http: {:post, "/api/v1/environments/:env_id/journeys/:id/pause"},
    risk: :write,
    confirm: :production,
    toolset: :messaging,
    undo: {:inverse, "journeys.resume"},
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding"},
        output: JourneyView.example(%{status: "paused"}),
        note: "stop sending for now"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, j} <- Journeys.pause(opts[:target], input.id),
         do: {:ok, JourneyView.render(j), %{status: ["live", "paused"]}}
  end
end

defmodule Ket.Ops.Messaging.JourneysResume do
  @moduledoc "Op `journeys.resume` (05 §11.2)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{JourneysStatus, JourneyView, Schemas}

  use Ket.Op,
    name: "journeys.resume",
    summary: "Resume a paused journey",
    description: """
    Resumes a paused journey: new enrollments start again and every user held at a step continues from there
    (their messages go out now).
    """,
    permission: "messaging:send",
    scope: :environment,
    input: JourneysStatus,
    output: JourneyView,
    http: {:post, "/api/v1/environments/:env_id/journeys/:id/resume"},
    risk: :write,
    confirm: :production,
    toolset: :messaging,
    undo: {:inverse, "journeys.pause"},
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding"},
        output: JourneyView.example(),
        note: "continue"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, j} <- Journeys.resume(opts[:target], input.id),
         do: {:ok, JourneyView.render(j), %{status: ["paused", "live"]}}
  end
end

defmodule Ket.Ops.Messaging.JourneysArchive do
  @moduledoc "Op `journeys.archive` (05 §11.2)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{JourneysStatus, JourneyView, Schemas}

  use Ket.Op,
    name: "journeys.archive",
    summary: "Archive a journey",
    description: """
    Archives a journey: its trigger stops and every enrolled user exits now (nothing more is sent). The journey,
    its versions and enrollments stay readable; an archived journey cannot be edited, published or resumed.
    """,
    permission: "messaging:send",
    scope: :environment,
    input: JourneysStatus,
    output: JourneyView,
    http: {:post, "/api/v1/environments/:env_id/journeys/:id/archive"},
    risk: :write,
    confirm: :production,
    toolset: :messaging,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding"},
        output: JourneyView.example(%{status: "archived"}),
        note: "retire the journey"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, j, n} <- Journeys.archive(opts[:target], input.id),
         do: {:ok, JourneyView.render(j), %{status: [nil, "archived"], exited: [nil, n]}}
  end
end

defmodule Ket.Ops.Messaging.JourneysEnroll do
  @moduledoc "Op `journeys.enroll` (05 §11.1 trigger api, §16)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "JourneysEnrollInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        journey: V.id(),
        user: V.user(),
        vars: %Schema{
          type: :object,
          additionalProperties: true,
          description: "enrollment vars (templates read vars.*), at most 16 KB"
        }
      },
      required: [:env_id, :journey, :user],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "JourneysEnrollOutput",
      type: :object,
      properties: %{
        status: %Schema{type: :string, enum: ~w(enrolled already_enrolled ineligible)},
        enrollment_id: %Schema{type: :string, nullable: true},
        reason: %Schema{
          type: :string,
          nullable: true,
          description: "reentry, concurrency, cooldown, audience, consent or duplicate"
        }
      }
    })
  end

  use Ket.Op,
    name: "journeys.enroll",
    summary: "Enroll a user in a journey",
    description: """
    Starts a live journey for one user (a usr_ id or {app_id}) with optional vars, as its trigger would. The
    journey's entry rules apply: already_enrolled (reentry or concurrency rule), ineligible (audience condition,
    marketing consent, reentry cooldown). The user starts at the journey's start node of its live version and gets
    real messages.
    """,
    permission: "messaging:send",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/journeys/:journey/enrollments"},
    risk: :write,
    confirm: :always,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          journey: "onboarding",
          user: %{app_id: "user-42"},
          vars: %{"plan" => "pro"}
        },
        output: %{status: "enrolled", enrollment_id: V.enr_example(), reason: nil},
        note: "start onboarding for a user"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env

    with {:ok, r} <-
           Journeys.enroll(env, input.journey, V.plain(input.user), %{vars: V.plain(input.vars)}),
         do: {:ok, r, %{status: [nil, r.status], enrollment_id: [nil, r.enrollment_id]}}
  end
end

defmodule Ket.Ops.Messaging.JourneysTest do
  @moduledoc "Op `journeys.test` (05 §11.2 test mode)."

  alias Ket.Error
  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "JourneysTestInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        user: V.user(),
        version: %Schema{type: :string, enum: ~w(draft live), description: "default draft"},
        vars: %Schema{type: :object, additionalProperties: true},
        event: %Schema{
          type: :object,
          additionalProperties: true,
          description: "a trigger event to simulate: {name, props}"
        }
      },
      required: [:env_id, :id, :user],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "JourneysTestOutput",
      type: :object,
      properties: %{
        enrollment_id: %Schema{type: :string, description: "read it with journeys.test_run"},
        version: %Schema{type: :integer, description: "negative: a snapshot of the draft"},
        to: %Schema{type: :string, nullable: true, description: "where test emails go"}
      }
    })
  end

  use Ket.Op,
    name: "journeys.test",
    summary: "Test a journey with one user",
    description: """
    Runs one chosen user through the journey's draft (or version: live) in test mode: entry rules are skipped,
    waits are compressed 1000x (at least 1 s), email goes only to the calling member's own address and other
    channels are skipped; actions (User Store, flag overrides, offers, in-app inbox) apply to that user. Each node
    run is recorded (journeys.test_run, kept 7 days). The draft must validate. Needs a member (or an agent acting
    for one).
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/journeys/:id/test"},
    risk: :write,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding", user: %{app_id: "user-42"}},
        output: %{enrollment_id: V.enr_example(), version: -1, to: "me@example.com"},
        note: "dry-run the draft on one user"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env
    event = V.plain(input.event)

    with {:ok, to} <- member_email(actor),
         {:ok, r} <-
           Journeys.test(env, input.id, V.plain(input.user), %{
             version: input.version,
             vars: V.plain(input.vars),
             event: event && Map.take(event, ~w(name ts props)),
             to: to
           }),
         do: {:ok, Map.put(r, :to, to)}
  end

  defp member_email(actor) do
    id = if actor.kind == :member, do: actor.id, else: actor.on_behalf_of

    case is_binary(id) && Ket.Tenancy.get_member(id) do
      %{email: email} when is_binary(email) ->
        {:ok, email}

      _ ->
        {:error,
         Error.new(
           :invalid_input,
           "test mode sends to a member's own address; call it as a member"
         )}
    end
  end
end

defmodule Ket.Ops.Messaging.JourneysTestRun do
  @moduledoc "Op `journeys.test_run` (05 §11.1.1 execution view)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{EnrollmentView, Schemas}
  alias Ket.Ops.Messaging.JourneyViews, as: V
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "JourneysTestRunInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: %Schema{type: :string, description: "`enr_` id from journeys.test"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "journeys.test_run",
    summary: "Read a journey test run",
    description: """
    Reads a test-mode run (journeys.test): where the test user is now and trace, one entry per node run with its
    node, type, port taken, status (ok or error), time, duration and details (delivery_id of a send, error message,
    skipped reason). Kept 7 days.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: EnrollmentView,
    http: {:get, "/api/v1/environments/:env_id/journey_test_runs/:id"},
    risk: :read,
    toolset: :messaging,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: V.enr_example()},
        output:
          EnrollmentView.example(%{
            version: -1,
            state: "completed",
            node: "n3",
            next_at: nil,
            test: true,
            trace: [
              %{
                "node" => "n1",
                "type" => "send",
                "port" => "queued",
                "status" => "ok",
                "at" => V.at(),
                "duration_ms" => 12,
                "delivery_id" => "dlv_01h455vb4pex5vsknk084sn02q"
              }
            ]
          }),
        note: "a finished test run"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Journeys.test_run(opts[:target].env_id, input.id),
         do: {:ok, EnrollmentView.render(e, opts[:mask_pii] != nil)}
  end
end

defmodule Ket.Ops.Messaging.JourneysNodeTypes do
  @moduledoc "Op `journeys.node_types` (05 §11.1.1 palette)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "JourneysNodeTypesInput",
      type: :object,
      properties: %{env_id: Schemas.env_id()},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "JourneysNodeTypesOutput",
      type: :object,
      properties: %{
        node_types: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              type: %Schema{type: :string},
              name: %Schema{type: :string},
              icon: %Schema{type: :string},
              fields: %Schema{type: :array, items: %Schema{type: :string}},
              outputs: %Schema{type: :array, items: %Schema{type: :string}},
              custom: %Schema{type: :boolean},
              node: %Schema{
                type: :string,
                description: "custom nodes: the slug a custom node uses"
              },
              description: %Schema{type: :string, nullable: true},
              input: %Schema{type: :object, description: "JSON Schema of the settings"},
              output: %Schema{type: :object, nullable: true, description: "JSON Schema of data"},
              execution: %Schema{type: :string, enum: ["sync", "durable"]},
              timeout_ms: %Schema{type: :integer},
              max_attempts: %Schema{type: :integer},
              script: %Schema{type: :string, description: "the providing script's slug"},
              schema_hash: %Schema{type: :string},
              conflict: %Schema{type: :boolean},
              used_by: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  properties: %{
                    journey_id: %Schema{type: :string},
                    journey_key: %Schema{type: :string},
                    journey_name: %Schema{type: :string},
                    version: %Schema{type: :integer},
                    node: %Schema{type: :string},
                    status: %Schema{type: :string, enum: ["current", "compatible", "mismatch"]}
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
    name: "journeys.node_types",
    summary: "List journey node types",
    description: """
    Lists the node types a journey graph can use in this environment (the builder's palette): type, display name,
    icon, the node's fields and its outgoing edges (outputs). Custom nodes registered by scripts with
    journeys.node(slug, def) follow the built-ins (type custom, custom true): their slug (node), settings schema
    (input), data schema (output), named ports (outputs), execution, providing script, schema_hash and used_by,
    the live journeys that use them with status current, compatible or mismatch (a redeploy that removed a wired
    port, a read output field or added a required input). A graph uses one as {"type":"custom","node":slug,
    "settings":{...},"ports":{port: node id or null}}.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/journey_node_types"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example()},
        output: %{
          node_types: [
            %{
              type: "wait",
              name: "Wait",
              icon: "clock",
              fields: ["duration_ms", "until_local_time"],
              outputs: ["next"],
              custom: false
            },
            %{
              type: "custom",
              node: "lead_score",
              name: "Lead score",
              icon: "gauge",
              description: nil,
              fields: ["min", "plan"],
              outputs: ["hot", "cold", "error"],
              custom: true,
              input: %{
                "type" => "object",
                "required" => ["plan"],
                "properties" => %{
                  "plan" => %{"type" => "string"},
                  "min" => %{"type" => "number", "default" => 50}
                }
              },
              output: %{"type" => "object", "properties" => %{"score" => %{"type" => "number"}}},
              execution: "durable",
              timeout_ms: 30_000,
              max_attempts: 3,
              script: "scoring",
              schema_hash: "9f2c" <> String.duplicate("0", 60),
              conflict: false,
              used_by: [
                %{
                  journey_id: "jrn_01h455vb4pex5vsknk084sn02q",
                  journey_key: "onboarding",
                  journey_name: "Onboarding",
                  version: 3,
                  node: "n7",
                  status: "current"
                }
              ]
            }
          ]
        },
        note: "the palette: a built-in node type and a custom node a script registered"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, %{node_types: Journeys.node_types(opts[:target].env_id)}}
end

defmodule Ket.Ops.Messaging.JourneysList do
  @moduledoc "Op `journeys.list` (05 §16)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{JourneyView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Messaging.Journeys
    alias Ket.Ops.Messaging.Schemas
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "JourneysListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("key or name"), %{
          env_id: Schemas.env_id(),
          status: %Schema{type: :string, enum: Journeys.statuses()}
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
      title: "JourneysListOutput",
      type: :object,
      properties: %{
        journeys: %Schema{type: :array, items: Ket.Ops.Messaging.JourneyView},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "journeys.list",
    summary: "List journeys",
    description:
      "Lists the environment's journeys by key, with their status, live version and draft; filter status, search q " <>
        "(key or name); limit per page (default 50; pass next as after).",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/journeys"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), status: "live"},
        output: %{journeys: [JourneyView.example()], next: nil},
        note: "live journeys"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {js, next}} <-
           Journeys.page(opts[:target].env_id, %{status: input.status}, Page.opts(input)),
         do: {:ok, %{journeys: Enum.map(js, &JourneyView.render/1), next: next}}
  end
end

defmodule Ket.Ops.Messaging.JourneysGet do
  @moduledoc "Op `journeys.get` (05 §16)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{JourneysStatus, JourneyView, Schemas}

  use Ket.Op,
    name: "journeys.get",
    summary: "Read a journey",
    description:
      "Reads one journey (by jrn_ id or key) with its status, live version and draft graph (with canvas positions).",
    permission: "messaging:read",
    scope: :environment,
    input: JourneysStatus,
    output: JourneyView,
    http: {:get, "/api/v1/environments/:env_id/journeys/:id"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding"},
        output: JourneyView.example(),
        note: "a live journey"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, j} <- Journeys.get(opts[:target].env_id, input.id),
         do: {:ok, JourneyView.render(j)}
  end
end

defmodule Ket.Ops.Messaging.JourneysVersions do
  @moduledoc "Op `journeys.versions` (05 §16)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{JourneyVersionView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "JourneysVersionsInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: Schemas.env_id(),
          id: V.id()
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
      title: "JourneysVersionsOutput",
      type: :object,
      properties: %{
        versions: %Schema{type: :array, items: Ket.Ops.Messaging.JourneyVersionView},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "journeys.versions",
    summary: "List a journey's published versions",
    description:
      "Lists a journey's published versions, newest first, each with its frozen graph, the events it watches, who " <>
        "published it and when; limit per page (default 50; pass next as after).",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/journeys/:id/versions"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding"},
        output: %{versions: [JourneyVersionView.example()], next: nil},
        note: "one published version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, j} <- Journeys.get(opts[:target].env_id, input.id),
         {:ok, {vs, next}} <- Journeys.versions(j, Page.opts(input)),
         do: {:ok, %{versions: Enum.map(vs, &JourneyVersionView.render/1), next: next}}
  end
end

defmodule Ket.Ops.Messaging.JourneysEnrollments do
  @moduledoc "Op `journeys.enrollments` (added, 05 §11.2)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.{EnrollmentView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "JourneysEnrollmentsInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: Schemas.env_id(),
          id: V.id(),
          state: %Schema{type: :string, enum: ~w(active waiting completed exited failed)},
          user_id: %Schema{type: :string, description: "`usr_` id"},
          test: %Schema{type: :boolean, description: "true: test-mode runs instead"}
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
      title: "JourneysEnrollmentsOutput",
      type: :object,
      properties: %{
        enrollments: %Schema{type: :array, items: Ket.Ops.Messaging.EnrollmentView},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "journeys.enrollments",
    summary: "List a journey's enrollments",
    description:
      "Lists the users in a journey, newest first: each one's version, current node, state (active, waiting, " <>
        "completed, exited, failed), what it waits for and its vars. Filters state, user_id, test (test-mode runs). " <>
        "limit per page (default 50; pass next as after).",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/journeys/:id/enrollments"},
    risk: :read,
    toolset: :messaging,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding", state: "waiting"},
        output: %{enrollments: [EnrollmentView.example()], next: nil},
        note: "users waiting in a journey"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = %{state: input.state, user_id: input.user_id, test: input.test}

    with :ok <- user_id(input.user_id),
         {:ok, j} <- Journeys.get(opts[:target].env_id, input.id),
         {:ok, {es, next}} <- Journeys.enrollments(j, filters, Page.opts(input)),
         do:
           {:ok,
            %{
              enrollments: Enum.map(es, &EnrollmentView.render(&1, opts[:mask_pii] != nil)),
              next: next
            }}
  end

  defp user_id(nil), do: :ok

  defp user_id(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, _} ->
        :ok

      _ ->
        {:error, Ket.Error.new(:invalid_input, "user_id must be a usr_ id", %{field: "user_id"})}
    end
  end
end

defmodule Ket.Ops.Messaging.JourneysStats do
  @moduledoc "Op `journeys.stats` (05 §11.2 observability)."

  alias Ket.Messaging.Journeys
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Messaging.JourneyViews, as: V
    alias Ket.Ops.Messaging.Schemas

    OpenApiSpex.schema(%{
      title: "JourneysStatsInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: V.id(),
        version: %Schema{type: :integer, minimum: 1, description: "one version (default: all)"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    node =
      %Schema{
        type: :object,
        properties: %{
          entered: %Schema{type: :integer},
          errors: %Schema{type: :integer},
          ports: %Schema{type: :object, additionalProperties: %Schema{type: :integer}},
          active: %Schema{type: :integer},
          waiting: %Schema{type: :integer},
          sends: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :integer},
            description: "deliveries of a send node by current status"
          }
        }
      }

    OpenApiSpex.schema(%{
      title: "JourneysStatsOutput",
      type: :object,
      properties: %{
        nodes: %Schema{type: :object, additionalProperties: node, description: "node id -> stats"},
        totals: %Schema{
          type: :object,
          properties: %{
            enrolled: %Schema{type: :integer},
            by_state: %Schema{type: :object, additionalProperties: %Schema{type: :integer}},
            goal_reached: %Schema{type: :integer}
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "journeys.stats",
    summary: "Per-node journey stats",
    description: """
    Per-node stats of a journey (every published version, or one): entered (node runs), errors, ports (how often
    each outgoing edge was taken: branch case_<i>/else, split arm keys, send decisions, wait_until event/timeout),
    active/waiting (users there now) and sends (deliveries by current status); totals has enrollments by state and
    goals reached. Test runs are not counted. Analyze further with $journey_step events in insights.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/journeys/:id/stats"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "onboarding"},
        output: %{
          nodes: %{
            "n2" => %{
              entered: 120,
              errors: 0,
              ports: %{"queued" => 110, "suppressed" => 10},
              active: 0,
              waiting: 0,
              sends: %{"delivered" => 104, "bounced" => 6}
            }
          },
          totals: %{
            enrolled: 130,
            by_state: %{"completed" => 120, "waiting" => 10},
            goal_reached: 31
          }
        },
        note: "the send node of an onboarding journey"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, j} <- Journeys.get(opts[:target].env_id, input.id),
         do: {:ok, Journeys.stats(j, input.version)}
  end
end
