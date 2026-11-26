defmodule Ket.Ops.AI.ConversationSchemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  @ts "2026-03-01T10:00:00.000000Z"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @cnv "cnv_01h455vb4pex5vsknk084sn02q"

  def ids, do: %{env_id: @env, id: @cnv}

  def env, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  def ref,
    do: %Schema{
      type: :string,
      minLength: 1,
      maxLength: 256,
      description:
        "a `cnv_` id, or the app's own conversation id (what it sends as ket-conversation-id / session_id)"
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @cnv,
          env_id: @env,
          external_id: "chat-42",
          user_id: nil,
          turns: 12,
          messages: 23,
          usage: %{
            tokens: 61_200,
            input_tokens: 40_100,
            output_tokens: 6_100,
            cache_read_tokens: 15_000,
            cache_write_tokens: 0,
            cost_micros: 91_500
          },
          model_override: nil,
          effort_override: nil,
          params_override: %{},
          metadata: %{},
          first_seen_at: @ts,
          last_seen_at: @ts,
          ended_at: nil
        },
        extra
      )
end

defmodule Ket.Ops.AI.Conversation do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiConversation",
    type: :object,
    description:
      "an AI conversation (04 §9): cumulative usage and the overrides scripts or Ops set",
    properties: %{
      id: %Schema{type: :string, description: "`cnv_` id"},
      env_id: %Schema{type: :string},
      external_id: %Schema{
        type: :string,
        nullable: true,
        description: "the app's conversation id"
      },
      user_id: %Schema{type: :string, nullable: true, description: "`usr_` id"},
      turns: %Schema{type: :integer, description: "proxied requests"},
      messages: %Schema{type: :integer, description: "messages as of the last request"},
      usage: %Schema{
        type: :object,
        properties: %{
          tokens: %Schema{type: :integer},
          input_tokens: %Schema{type: :integer},
          output_tokens: %Schema{type: :integer},
          cache_read_tokens: %Schema{type: :integer},
          cache_write_tokens: %Schema{type: :integer},
          cost_micros: %Schema{type: :integer}
        }
      },
      model_override: %Schema{
        type: :string,
        nullable: true,
        description:
          "`mdl_` id, reserved alias slug, `$$ket:alias=<alias>` (a script's setModel, R-27) or `<provider>/<model>`"
      },
      effort_override: %Schema{type: :string, nullable: true},
      params_override: %Schema{type: :object, additionalProperties: true},
      metadata: %Schema{type: :object, additionalProperties: %Schema{type: :string}},
      first_seen_at: %Schema{type: :string, format: :"date-time"},
      last_seen_at: %Schema{type: :string, format: :"date-time"},
      ended_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })
end

defmodule Ket.Ops.AI.Conversations.List do
  @moduledoc "Op `ai_conversations.list` (04 §9, §18.1)."
  alias Ket.AI.Conversations
  alias Ket.Ops.AI.Conversation
  alias Ket.Ops.AI.ConversationSchemas, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiConversationsListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: S.env(),
            user_id: %Schema{type: :string, description: "only this user's (`usr_` id)"}
          },
          Page.input()
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiConversationsListOutput",
      type: :object,
      properties: %{
        conversations: %Schema{type: :array, items: Conversation},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "ai_conversations.list",
    summary: "List AI conversations",
    description: """
    Lists the environment's AI conversations, newest first (04 §9): turns, cumulative usage and cost, and the
    model / effort / params overrides set by conversation hooks (setModel, setModelReasoningEffort) or by
    ai_conversations.set_override. Rows trail the live state by about a second. Paged by `limit` and `after`.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/conversations"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: S.ids().env_id},
        output: %{conversations: [S.example()], next: nil},
        note: "newest first"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, user_id} <- user(input.user_id),
         {:ok, {rows, next}} <-
           Conversations.list(
             opts[:target].env_id,
             Page.opts(input) ++ [user_id: user_id]
           ),
         do: {:ok, %{conversations: rows, next: next}}
  end

  defp user(nil), do: {:ok, nil}

  defp user(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, _} -> {:ok, id}
      :error -> {:error, Ket.Error.new(:invalid_input, "user_id is a usr_ id")}
    end
  end
end

defmodule Ket.Ops.AI.Conversations.Get do
  @moduledoc "Op `ai_conversations.get` (04 §9)."
  alias Ket.AI.Conversations
  alias Ket.Ops.AI.Conversation
  alias Ket.Ops.AI.ConversationSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiConversationsGetInput",
      type: :object,
      properties: %{env_id: S.env(), conversation: S.ref()},
      required: [:env_id, :conversation],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_conversations.get",
    summary: "Get an AI conversation",
    description: """
    Reads one conversation by `cnv_` id or by the app's own conversation id, live from its state owner (the
    counters and overrides the next request will see).
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Conversation,
    http: {:get, "/api/v1/environments/:env_id/ai/conversations/:conversation"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, conversation: S.ids().id},
        output: S.example(),
        note: "by id"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: Conversations.get(opts[:target].env_id, input.conversation)
end

defmodule Ket.Ops.AI.Conversations.SetOverride do
  @moduledoc "Op `ai_conversations.set_override` (04 §9.3, §16: the app-API side of setModel / effort)."
  alias Ket.AI.Conversations
  alias Ket.Ops.AI.Conversation
  alias Ket.Ops.AI.ConversationSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiConversationsSetOverrideInput",
      type: :object,
      properties: %{
        env_id: S.env(),
        conversation: S.ref(),
        model: %Schema{
          type: :string,
          maxLength: 512,
          description: "alias slug, `mdl_` id or `<provider>/<model>` for the following requests"
        },
        effort: %Schema{type: :string, enum: Conversations.efforts()},
        params: %Schema{
          type: :object,
          additionalProperties: false,
          properties: %{
            temperature: %Schema{type: :number},
            maxTokens: %Schema{type: :integer, minimum: 1}
          },
          description: "replaces the params override"
        }
      },
      required: [:env_id, :conversation],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_conversations.set_override",
    summary: "Set AI conversation overrides",
    description: """
    The app-API equivalent of a conversation hook's setModel / setModelReasoningEffort (04 §9.3): the given
    overrides apply to every following request of the conversation (it may not have started yet: name it by the
    app's id). `model` must resolve in the environment; switching provider or model resets that conversation's
    provider prompt cache. Omitted fields keep their value; ai_conversations.clear_override removes them.
    Durable before it returns.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Conversation,
    http: {:post, "/api/v1/environments/:env_id/ai/conversations/:conversation/override"},
    risk: :write,
    toolset: :ai,
    undo: {:inverse, "ai_conversations.clear_override"},
    examples: [
      %{
        input: %{
          env_id: S.ids().env_id,
          conversation: S.ids().id,
          model: "cheaper",
          effort: "low"
        },
        output:
          S.example(%{model_override: "mdl_01h455vb4pex5vsknk084sn02q", effort_override: "low"}),
        note: "long conversation to the cheaper model"
      }
    ]

  # the durable owner write waits for the shard's store commit: outside the Op's write transaction, which holds
  # SQLite's write lock (the audit row is written in run/3)
  @impl true
  def prepare(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.take([:model, :effort, :params])

    with {:ok, view} <-
           Conversations.set_override(opts[:target].env_id, input.conversation, attrs),
         do: {:ok, Keyword.merge(opts, view: view, attrs: attrs)}
  end

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, opts[:view], Map.new(opts[:attrs], fn {k, v} -> {k, [nil, v]} end)}
end

defmodule Ket.Ops.AI.Conversations.ClearOverride do
  @moduledoc "Op `ai_conversations.clear_override` (04 §9.3: clearOverrides)."
  alias Ket.AI.Conversations
  alias Ket.Ops.AI.Conversation
  alias Ket.Ops.AI.ConversationSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiConversationsClearOverrideInput",
      type: :object,
      properties: %{env_id: S.env(), conversation: S.ref()},
      required: [:env_id, :conversation],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_conversations.clear_override",
    summary: "Clear AI conversation overrides",
    description: """
    Removes a conversation's model, effort and params overrides (the script API's clearOverrides): the following
    requests route by the requested model, rules and hooks again.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Conversation,
    http: {:delete, "/api/v1/environments/:env_id/ai/conversations/:conversation/override"},
    risk: :write,
    toolset: :ai,
    undo: :none,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, conversation: S.ids().id},
        output: S.example(),
        note: "back to normal routing"
      }
    ]

  # outside the Op's write transaction, as for set_override
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, view} <-
           Conversations.clear_override(opts[:target].env_id, input.conversation),
         do: {:ok, Keyword.put(opts, :view, view)}
  end

  @impl true
  def run(_actor, _input, opts), do: {:ok, opts[:view]}
end
