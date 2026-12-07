defmodule Ket.Ops.Messaging.TopicsCreate do
  @moduledoc "Op `topics.create` (05 §2.3, §11.8): a subscription topic of the project."

  alias Ket.Messaging.Subscriptions
  alias Ket.Ops.Messaging.{Schemas, Topic}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TopicsCreateInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        key: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9_.-]{0,63}$"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        channels: %Schema{type: :array, minItems: 1, items: Schemas.channel()},
        default_status: %Schema{
          type: :string,
          enum: ~w(opted_in opted_out),
          description: "default opted_in"
        }
      },
      required: [:project_id, :key, :name, :channels],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "topics.create",
    summary: "Create a subscription topic",
    description: """
    Creates a subscription topic of the project (what a user opts in to or out of per channel; the preference
    center and subscriptions.set_user show it). A marketing send naming the topic is suppressed for users opted
    out on that channel. default_status (opted_in by default) applies to users without a choice; an opted_in default
    reads opted_out for users in an opt-in consent region, or everywhere with messaging_settings
    opt_in_everywhere, until they opt in. The key is fixed after creation.
    """,
    permission: "messaging:write",
    scope: :project,
    input: Input,
    output: Topic,
    http: {:post, "/api/v1/projects/:project_id/topics"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "topics.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "product_updates",
          name: "Product updates",
          channels: ["email"]
        },
        output: Topic.example(),
        note: "an email newsletter topic"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = %{
      key: input.key,
      name: input.name,
      channels: input.channels,
      default_status: input.default_status || "opted_in"
    }

    with {:ok, t} <- Subscriptions.create_topic(opts[:target], attrs),
         do: {:ok, Topic.render(t)}
  end
end

defmodule Ket.Ops.Messaging.TopicsUpdate do
  @moduledoc "Op `topics.update` (05 §2.3)."

  alias Ket.Messaging.Subscriptions
  alias Ket.Ops.Messaging.{Schemas, Topic}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TopicsUpdateInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        key: %Schema{type: :string},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        channels: %Schema{type: :array, minItems: 1, items: Schemas.channel()},
        default_status: %Schema{type: :string, enum: ~w(opted_in opted_out)}
      },
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "topics.update",
    summary: "Change a subscription topic",
    description: """
    Changes a topic's name, channels or default_status (omitted fields are kept). Users' explicit choices are kept;
    a channel removed from the topic no longer shows in the preference center.
    """,
    permission: "messaging:write",
    scope: :project,
    input: Input,
    output: Topic,
    http: {:patch, "/api/v1/projects/:project_id/topics/:key"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "product_updates",
          default_status: "opted_out"
        },
        output: Map.put(Topic.example(), :default_status, "opted_out"),
        note: "require an explicit opt-in"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.take([:name, :channels, :default_status])

    with {:ok, old} <- Subscriptions.get_topic(opts[:target].project_id, input.key),
         {:ok, t} <- Subscriptions.update_topic(opts[:target], input.key, attrs) do
      changes = for k <- Map.keys(attrs), into: %{}, do: {k, [Map.get(old, k), Map.get(t, k)]}
      {:ok, Topic.render(t), changes}
    end
  end
end

defmodule Ket.Ops.Messaging.TopicsDelete do
  @moduledoc "Op `topics.delete` (05 §2.3)."

  alias Ket.Messaging.Subscriptions
  alias Ket.Ops.Messaging.{Schemas, Topic}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TopicsDeleteInput",
      type: :object,
      properties: %{project_id: Schemas.project_id(), key: %Schema{type: :string}},
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "topics.delete",
    summary: "Delete a subscription topic",
    description: """
    Deletes a topic and every user's choice for it, in every environment of the project. Sends naming the deleted
    topic then pass the topic check. Cannot be undone.
    """,
    permission: "messaging:write",
    scope: :project,
    input: Input,
    output: Topic,
    http: {:delete, "/api/v1/projects/:project_id/topics/:key"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :messaging,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", key: "product_updates"},
        output: Topic.example(),
        note: "drop the topic"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, t} <- Subscriptions.delete_topic(opts[:target], input.key),
         do: {:ok, Topic.render(t), %{deleted: [false, true]}}
  end
end

defmodule Ket.Ops.Messaging.TopicsList do
  @moduledoc "Op `topics.list` (05 §2.3)."

  alias Ket.Messaging.Subscriptions
  alias Ket.Ops.Messaging.{Schemas, Topic}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TopicsListInput",
      type: :object,
      properties: Map.put(Page.input(), :project_id, Schemas.project_id()),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TopicsListOutput",
      type: :object,
      properties: %{topics: %Schema{type: :array, items: Topic}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "topics.list",
    summary: "List subscription topics",
    description:
      "Lists the project's subscription topics by key; limit per page (default 50; pass next as after).",
    permission: "messaging:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/topics"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{topics: [Topic.example()], next: nil},
        note: "one topic"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {ts, next}} <-
           Subscriptions.page_topics(opts[:target], Page.opts(input)),
         do: {:ok, %{topics: Enum.map(ts, &Topic.render/1), next: next}}
  end
end
