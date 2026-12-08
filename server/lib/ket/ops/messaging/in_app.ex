defmodule Ket.Ops.Messaging.InAppView do
  @moduledoc false
  # the in-app message view of the `in_app.*` Ops (05 §11.6, roadmap #214)
  require OpenApiSpex
  alias Ket.Messaging.InAppMessage
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "InAppMessage",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`iam_` id"},
      env_id: %Schema{type: :string},
      key: %Schema{type: :string},
      kind: %Schema{type: :string, enum: InAppMessage.kinds()},
      status: %Schema{type: :string, enum: InAppMessage.statuses()},
      spec: %Schema{type: :object, additionalProperties: true},
      starts_at: %Schema{type: :string, format: :"date-time", nullable: true},
      ends_at: %Schema{type: :string, format: :"date-time", nullable: true},
      version: %Schema{type: :integer},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @spec_example %{
    "trigger" => %{"event" => "$pageview", "where" => "ctx.path.startsWith('/billing')"},
    "audience" => "user.props.plan == 'free'",
    "content" => %{
      "title" => "Upgrade to Pro",
      "body" => "Unlimited projects and priority support.",
      "buttons" => [%{"label" => "Upgrade", "action" => %{"type" => "url", "url" => "/upgrade"}}]
    },
    "frequency" => %{"max_impressions" => 3, "per_ms" => 604_800_000, "dismiss_forever" => true},
    "priority" => 50,
    "delay_ms" => 2000
  }

  def spec_example, do: @spec_example

  def render(m),
    do: %{
      id: m.id,
      env_id: m.env_id,
      key: m.key,
      kind: m.kind,
      status: m.status,
      spec: m.spec,
      starts_at: m.starts_at,
      ends_at: m.ends_at,
      version: m.version,
      created_at: m.inserted_at,
      updated_at: m.updated_at
    }

  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "iam_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "upgrade-modal",
          kind: "modal",
          status: "draft",
          spec: @spec_example,
          starts_at: nil,
          ends_at: nil,
          version: 1,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        over
      )

  # the SDK form (`Ket.Messaging.InApp.wire/4`)
  def wire_schema,
    do: %Schema{
      type: :object,
      additionalProperties: true,
      description:
        "SDK form: id, key, version, kind, priority, delayMs, trigger (where as KIR), content, variant?, survey?, surveyDef?"
    }

  def wire_example,
    do: %{
      "id" => "iam_01h455vb4pex5vsknk084sn02q",
      "key" => "upgrade-modal",
      "version" => 2,
      "kind" => "modal",
      "priority" => 50,
      "delayMs" => 2000,
      "trigger" => %{
        "event" => "$pageview",
        "where" => ["fn", "startsWith", ["v", "ctx.path"], "/billing"],
        "regex" => %{}
      },
      "content" => @spec_example["content"]
    }
end

defmodule Ket.Ops.Messaging.InAppCreate do
  @moduledoc "Op `in_app.create` (05 §11.6): a draft in-app message."

  alias Ket.Messaging.{InApp, InAppMessage}
  alias Ket.Ops.Messaging.{InAppView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppCreateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        key: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9_.-]{0,63}$"},
        kind: %Schema{type: :string, enum: InAppMessage.kinds()},
        spec: %Schema{type: :object, additionalProperties: true, description: "05 §11.6 spec"},
        starts_at: %Schema{type: :string, format: :"date-time", nullable: true},
        ends_at: %Schema{type: :string, format: :"date-time", nullable: true}
      },
      required: [:env_id, :key, :kind, :spec],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "in_app.create",
    summary: "Create an in-app message",
    description: """
    Creates a draft in-app message of the environment; in_app.publish makes it live. kind: banner, modal, slide_in,
    tooltip, fullscreen (Ket's renderer), survey (places a survey: spec.survey, its targeting and cooldown still
    apply) or custom (content is your JSON for your own renderer). spec: trigger (one of {event, where?},
    {screen, where?}, {url: "/path*", where?}, {flag, variant}, {manual: true}; where is KEX over ctx, device and app
    only, run by the SDK), audience (KEX run by Ket: cohorts, props), content (title, body, image, buttons with
    action url|dismiss|event, theme, position, anchor for tooltips), frequency (max_impressions, per_ms,
    min_gap_ms, dismiss_forever), priority 0..100, delay_ms, category marketing|transactional, variants_flag with
    variants (content overrides per flag variant). starts_at/ends_at bound when it may show.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: InAppView,
    http: {:post, "/api/v1/environments/:env_id/in_app"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "in_app.archive"},
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          key: "upgrade-modal",
          kind: "modal",
          spec: InAppView.spec_example()
        },
        output: InAppView.example(),
        note: "an upgrade modal for free users on billing pages"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.take([:key, :kind, :starts_at, :ends_at])
      |> Map.put(:spec, Schemas.plain(input.spec))

    with {:ok, m} <- InApp.create(opts[:target], attrs) do
      {:ok, InAppView.render(m), %{key: [nil, m.key], kind: [nil, m.kind], spec: [nil, m.spec]}}
    end
  end
end

defmodule Ket.Ops.Messaging.InAppUpdate do
  @moduledoc "Op `in_app.update` (05 §11.6)."

  alias Ket.Messaging.{InApp, InAppMessage}
  alias Ket.Ops.Messaging.{InAppView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppUpdateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        key: %Schema{type: :string, description: "key or `iam_` id"},
        kind: %Schema{type: :string, enum: InAppMessage.kinds()},
        spec: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the whole new spec"
        },
        starts_at: %Schema{type: :string, format: :"date-time", nullable: true},
        ends_at: %Schema{type: :string, format: :"date-time", nullable: true}
      },
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "in_app.update",
    summary: "Change an in-app message",
    description: """
    Changes an in-app message's kind, spec (replaced whole, validated as in in_app.create), starts_at or ends_at
    (null clears); omitted fields are kept and version goes up by one. A live message changes for users at once
    (their open SDK streams are told), so changing a live message also needs messaging:send, as in_app.publish.
    Archived messages cannot change.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: InAppView,
    http: {:patch, "/api/v1/environments/:env_id/in_app/:key"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          key: "upgrade-modal",
          ends_at: "2026-04-01T00:00:00Z"
        },
        output: InAppView.example(%{ends_at: "2026-04-01T00:00:00.000000Z", version: 2}),
        note: "end the campaign on April 1"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    params = Map.merge(Ket.Op.params(input), Ket.Op.nulls(opts, [:starts_at, :ends_at]))
    attrs = Map.take(params, [:kind, :starts_at, :ends_at])
    attrs = if input.spec, do: Map.put(attrs, :spec, Schemas.plain(input.spec)), else: attrs

    with {:ok, old} <- InApp.get(opts[:target].env_id, input.key),
         :ok <- live_allowed(actor, old, opts[:target]),
         {:ok, m} <- InApp.update(opts[:target].env_id, input.key, attrs) do
      changes = for k <- Map.keys(attrs), into: %{}, do: {k, [Map.get(old, k), Map.get(m, k)]}
      {:ok, InAppView.render(m), changes}
    end
  end

  # a live message reaches end users at once: the same permission as publishing it
  defp live_allowed(actor, %{status: "live"}, target) do
    if Ket.Authz.can?(actor, "messaging:send", target),
      do: :ok,
      else: {:error, Ket.Error.new(:forbidden, "changing a live message needs messaging:send")}
  end

  defp live_allowed(_actor, _m, _target), do: :ok
end

defmodule Ket.Ops.Messaging.InAppStatus do
  @moduledoc false
  # the shared run of in_app.publish / pause / archive
  alias Ket.Messaging.InApp
  alias Ket.Ops.Messaging.{InAppView, Schemas}
  alias OpenApiSpex.Schema

  def input(title) do
    %{
      title: title,
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        key: %Schema{type: :string, description: "key or `iam_` id"}
      },
      required: [:env_id, :key],
      additionalProperties: false
    }
  end

  def run(input, opts, status) do
    with {:ok, {old, m}} <- InApp.set_status(opts[:target].env_id, input.key, status) do
      {:ok, InAppView.render(m), %{status: [old.status, m.status]}}
    end
  end
end

defmodule Ket.Ops.Messaging.InAppPublish do
  @moduledoc "Op `in_app.publish` (05 §11.6)."

  alias Ket.Ops.Messaging.{InAppStatus, InAppView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(InAppStatus.input("InAppPublishInput"))
  end

  use Ket.Op,
    name: "in_app.publish",
    summary: "Make an in-app message live",
    description: """
    Makes a draft or paused in-app message live: from now on SDKs asking /f/v1/evaluate for messages (and open
    streams) get it for users matching its audience and caps, and show it at its trigger. It reaches end users, so
    an agent always asks a human to confirm. Publishing a live message changes nothing.
    """,
    permission: "messaging:send",
    scope: :environment,
    input: Input,
    output: InAppView,
    http: {:post, "/api/v1/environments/:env_id/in_app/:key/publish"},
    risk: :write,
    toolset: :messaging,
    confirm: :always,
    idempotent: true,
    undo: {:inverse, "in_app.pause"},
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), key: "upgrade-modal"},
        output: InAppView.example(%{status: "live", version: 2}),
        note: "go live"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: InAppStatus.run(input, opts, "live")
end

defmodule Ket.Ops.Messaging.InAppPause do
  @moduledoc "Op `in_app.pause` (05 §11.6)."

  alias Ket.Ops.Messaging.{InAppStatus, InAppView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(InAppStatus.input("InAppPauseInput"))
  end

  use Ket.Op,
    name: "in_app.pause",
    summary: "Pause an in-app message",
    description: """
    Pauses a live in-app message: SDKs stop getting it (open streams are told at once); impressions, caps and inbox
    entries are kept. in_app.publish resumes it.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: InAppView,
    http: {:post, "/api/v1/environments/:env_id/in_app/:key/pause"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), key: "upgrade-modal"},
        output: InAppView.example(%{status: "paused", version: 3}),
        note: "stop showing it for now"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: InAppStatus.run(input, opts, "paused")
end

defmodule Ket.Ops.Messaging.InAppArchive do
  @moduledoc "Op `in_app.archive` (05 §11.6)."

  alias Ket.Ops.Messaging.{InAppStatus, InAppView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(InAppStatus.input("InAppArchiveInput"))
  end

  use Ket.Op,
    name: "in_app.archive",
    summary: "Archive an in-app message",
    description: """
    Archives an in-app message for good: it is no longer served, leaves users' inboxes and cannot change or go live
    again (create a new message instead). Its key stays taken; its events and counters are kept.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: InAppView,
    http: {:post, "/api/v1/environments/:env_id/in_app/:key/archive"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), key: "upgrade-modal"},
        output: InAppView.example(%{status: "archived", version: 4}),
        note: "retire the campaign"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: InAppStatus.run(input, opts, "archived")
end

defmodule Ket.Ops.Messaging.InAppList do
  @moduledoc "Op `in_app.list` (05 §11.6)."

  alias Ket.Messaging.{InApp, InAppMessage}
  alias Ket.Ops.Messaging.{InAppView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: Schemas.env_id(),
          status: %Schema{type: :string, enum: InAppMessage.statuses()},
          kind: %Schema{type: :string, enum: InAppMessage.kinds()}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppListOutput",
      type: :object,
      properties: %{messages: %Schema{type: :array, items: InAppView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "in_app.list",
    summary: "List in-app messages",
    description: """
    Lists the environment's in-app messages by key with their kind, status (draft, live, paused, archived), spec,
    window and version. Filters: status, kind. limit per page (default 50; pass next as after).
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/in_app"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), status: "live"},
        output: %{messages: [InAppView.example(%{status: "live", version: 2})], next: nil},
        note: "what is live now"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(input, [:status, :kind])

    with {:ok, {ms, next}} <- InApp.list(opts[:target].env_id, filters, Page.opts(input)),
         do: {:ok, %{messages: Enum.map(ms, &InAppView.render/1), next: next}}
  end
end

defmodule Ket.Ops.Messaging.InAppGet do
  @moduledoc "Op `in_app.get` (05 §11.6)."

  alias Ket.Messaging.InApp
  alias Ket.Ops.Messaging.{InAppView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppGetInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        key: %Schema{type: :string, description: "key or `iam_` id"}
      },
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "in_app.get",
    summary: "Read an in-app message",
    description:
      "Reads one in-app message (by key or iam_ id) with its spec, status, window and version.",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: InAppView,
    http: {:get, "/api/v1/environments/:env_id/in_app/:key"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), key: "upgrade-modal"},
        output: InAppView.example(),
        note: "one message"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- InApp.get(opts[:target].env_id, input.key), do: {:ok, InAppView.render(m)}
  end
end

defmodule Ket.Ops.Messaging.InAppEvaluate do
  @moduledoc "Op `in_app.evaluate` (05 §11.6): which in-app messages a user would get now (a dry run)."

  alias Ket.Messaging.InApp
  alias Ket.Ops.Messaging.{InAppView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppEvaluateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        context: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            ~s(the flag evaluation context, e.g. {"user": {"appId": "u_1", "props": {"plan": "free"}}})
        }
      },
      required: [:env_id, :context],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppEvaluateOutput",
      type: :object,
      properties: %{
        messages: %Schema{type: :array, items: InAppView.wire_schema()},
        inbox: %Schema{type: :array, items: InAppView.wire_schema()}
      }
    })
  end

  use Ket.Op,
    name: "in_app.evaluate",
    summary: "Preview a user's in-app messages",
    description: """
    Evaluates the environment's live in-app messages for a flag context as POST /f/v1/evaluate with include
    messages and inbox does for SDKs, without recording anything: window, frequency caps from the user's
    impressions, consent and the env's in_app caps for marketing messages, audience, the placed survey's own rules
    and the variants flag. Returns the messages in the SDK form (highest priority first; the SDK still checks each
    trigger) and the user's inbox. The context is trusted (profile props, cohorts and User Store are filled).
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/in_app/evaluate"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          context: %{"user" => %{"appId" => "u_1", "props" => %{"plan" => "free"}}}
        },
        output: %{messages: [InAppView.wire_example()], inbox: []},
        note: "a free user gets the upgrade modal on billing pages"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    %{messages: ms, inbox: inbox} =
      InApp.for_request(opts[:target].env_id, Schemas.plain(input.context),
        include: ["messages", "inbox"],
        trusted: true
      )

    {:ok, %{messages: ms, inbox: inbox}}
  end
end

defmodule Ket.Ops.Messaging.InAppInboxAdd do
  @moduledoc "Op `in_app.inbox_add` (05 §11.6): put a message into a user's inbox."

  alias Ket.Messaging.InApp
  alias Ket.Ops.Messaging.{Schemas, SubscriptionsGetUser}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppInboxAddInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        key: %Schema{type: :string, description: "message key or `iam_` id"},
        user_id: %Schema{type: :string, description: "`usr_` id (or pass app_user_id)"},
        app_user_id: %Schema{type: :string, maxLength: 255, description: "your id of the user"},
        ttl_ms: %Schema{
          type: :integer,
          minimum: 60_000,
          maximum: 31_622_400_000,
          description: "how long it stays (default 30 days)"
        }
      },
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppInboxAddOutput",
      type: :object,
      properties: %{
        user_id: %Schema{type: :string},
        key: %Schema{type: :string},
        at: %Schema{type: :integer, description: "unix ms"},
        expires_at: %Schema{type: :integer, description: "unix ms"}
      }
    })
  end

  use Ket.Op,
    name: "in_app.inbox_add",
    summary: "Put a message in a user's inbox",
    description: """
    Puts an in-app message (not archived) at the top of one user's inbox, unread, for ttl_ms (default 30 days).
    The SDK's inbox() lists it and open streams are told; it does not depend on the message's trigger, audience or
    caps. One entry per message (a repeat moves it to the top), at most 20 (the oldest drop). Identify the user by
    user_id or app_user_id. It reaches an end user, so an agent always asks a human to confirm.
    """,
    permission: "messaging:send",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/in_app/:key/inbox"},
    risk: :write,
    toolset: :messaging,
    confirm: :always,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), key: "upgrade-modal", app_user_id: "u_42"},
        output: %{
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          key: "upgrade-modal",
          at: 1_772_359_200_000,
          expires_at: 1_774_951_200_000
        },
        note: "drop the offer into one user's inbox"
      }
    ]

  # the inbox is a user KV entry written by its shard owner: write before the Op's transaction (like users.kv_set),
  # so the owner never waits on the connection the transaction holds
  @impl true
  def prepare(_actor, input, opts),
    do: with({:ok, r} <- add(input, opts), do: {:ok, Keyword.put(opts, :written, r)})

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {usr, e}} <- written(input, opts) do
      {:ok, %{user_id: usr, key: e["key"], at: e["at"], expires_at: e["expires_at"]}}
    end
  end

  defp written(input, opts) do
    case Keyword.fetch(opts, :written) do
      {:ok, r} -> {:ok, r}
      :error -> add(input, opts)
    end
  end

  defp add(input, opts) do
    env_id = opts[:target].env_id

    with {:ok, usr} <- SubscriptionsGetUser.user(env_id, input),
         {:ok, e} <- InApp.inbox_add(env_id, usr, input.key, ttl_ms: input.ttl_ms) do
      {:ok, {usr, e}}
    end
  end
end

defmodule Ket.Ops.Messaging.InAppInboxGet do
  @moduledoc "Op `in_app.inbox_get` (05 §11.6): a user's inbox."

  alias Ket.Messaging.InApp
  alias Ket.Ops.Messaging.{InAppView, Schemas, SubscriptionsGetUser}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppInboxGetInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        user_id: %Schema{type: :string, description: "`usr_` id (or pass app_user_id)"},
        app_user_id: %Schema{type: :string, maxLength: 255, description: "your id of the user"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InAppInboxGetOutput",
      type: :object,
      properties: %{
        user_id: %Schema{type: :string},
        inbox: %Schema{type: :array, items: InAppView.wire_schema()}
      }
    })
  end

  use Ket.Op,
    name: "in_app.inbox_get",
    summary: "Read a user's inbox",
    description: """
    Lists one user's in-app inbox as the SDK gets it: unexpired entries of messages that are not archived, newest
    first, each in the SDK form plus inbox (at, read). Identify the user by user_id or app_user_id.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/inbox"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), app_user_id: "u_42"},
        output: %{
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          inbox: [
            Map.put(InAppView.wire_example(), "inbox", %{
              "at" => 1_772_359_200_000,
              "read" => false
            })
          ]
        },
        note: "one unread message"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, usr} <- SubscriptionsGetUser.user(env_id, input) do
      ctx = %{"user" => %{"id" => usr}}
      {:ok, %{user_id: usr, inbox: InApp.inbox(env_id, ctx, System.os_time(:millisecond))}}
    end
  end
end
