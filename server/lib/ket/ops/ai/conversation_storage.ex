defmodule Ket.Ops.AI.ConversationStorage do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AI.Settings
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiConversationStorage",
    type: :object,
    description:
      "\"Store conversations\" (04 §9): whether AI conversations are kept as rows with per-user history",
    properties: %{
      project_id: %Schema{type: :string},
      env_id: %Schema{type: :string, nullable: true},
      project: %Schema{type: :boolean, description: "the project's value (default true)"},
      env: %Schema{
        type: :boolean,
        nullable: true,
        description: "the environment's override; null inherits the project's"
      },
      effective: %Schema{type: :boolean, description: "env ?? project"}
    }
  })

  @doc false
  def view(project, env) do
    p = Settings.store_conversations_at(project.settings) != false
    e = env && Settings.store_conversations_at(env.settings)

    %{
      project_id: project.id,
      env_id: env && env.id,
      project: p,
      env: e,
      effective: if(e == nil, do: p, else: e)
    }
  end

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          project: true,
          env: false,
          effective: false
        },
        extra
      )
end

defmodule Ket.Ops.AI.Conversations.GetStorage do
  @moduledoc "Op `ai_conversations.get_storage` (04 §9)."
  alias Ket.Ops.AI.{ConversationStorage, DirectDefault}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiConversationsGetStorageInput",
      type: :object,
      properties: DirectDefault.input_props(),
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_conversations.get_storage",
    summary: "Read the Store conversations setting",
    description: """
    Reads "Store conversations": the project's value (default true) and, with env_id, that environment's override
    (null inherits) and the effective value. Off: no conversation rows or per-user history are kept; the
    conversation is still identified for sticky routing and the prompt cache, its state lives in proxy memory for
    30 idle minutes, and ai_conversations.list derives conversations from the request log.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: ConversationStorage,
    http: {:get, "/api/v1/projects/:project_id/ai/conversation-storage"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q"
        },
        output: ConversationStorage.example(),
        note: "on for the project, off in this environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, project, env} <- DirectDefault.scope(opts[:target], input.env_id),
         do: {:ok, ConversationStorage.view(project, env)}
  end
end

defmodule Ket.Ops.AI.Conversations.SetStorage do
  @moduledoc "Op `ai_conversations.set_storage` (04 §9)."
  alias Ket.AI.Settings
  alias Ket.Ops.AI.{ConversationStorage, DirectDefault}
  alias Ket.Tenancy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiConversationsSetStorageInput",
      type: :object,
      properties:
        Map.put(DirectDefault.input_props(), :enabled, %Schema{
          type: :boolean,
          nullable: true,
          description: "true or false; null clears the value at this scope"
        }),
      required: [:project_id, :enabled],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_conversations.set_storage",
    summary: "Set the Store conversations setting",
    description: """
    Sets "Store conversations" for the project or, with env_id, an environment override; null clears it at that
    scope (an env then inherits the project's, the project falls back to on). Off stops writing conversation rows
    and per-user history from the next request (existing rows stay until retention); routing stickiness keeps
    working. A virtual key's store_conversations and the ket-store-conversation request header override it. Proxy
    nodes apply the change within seconds.
    """,
    permission: "ai:admin",
    scope: :project,
    input: Input,
    output: ConversationStorage,
    http: {:put, "/api/v1/projects/:project_id/ai/conversation-storage"},
    risk: :write,
    toolset: :ai,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          enabled: false
        },
        output: ConversationStorage.example(),
        note: "keep no conversation history in this environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, project, env} <- DirectDefault.scope(opts[:target], input.env_id),
         {:ok, project, env, old} <- put(project, env, input.enabled) do
      {:ok, ConversationStorage.view(project, env), %{store_conversations: [old, input.enabled]}}
    end
  end

  # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent change
  defp put(project, nil, v) do
    project = Tenancy.lock_project(project)
    old = Settings.store_conversations_at(project.settings)

    with {:ok, project} <-
           Tenancy.update_project(project, %{
             settings: Settings.put_store_conversations(project.settings, v)
           }) do
      Enum.each(Tenancy.list_environments(project.id), &Settings.changed(&1.id))
      {:ok, project, nil, old}
    end
  end

  defp put(project, env, v) do
    env = Tenancy.lock_environment(env)
    old = Settings.store_conversations_at(env.settings)

    with {:ok, env} <-
           Tenancy.update_environment(env, %{
             settings: Settings.put_store_conversations(env.settings, v)
           }) do
      Settings.changed(env.id)
      {:ok, project, env, old}
    end
  end
end
