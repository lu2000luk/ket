defmodule Ket.Ops.Messaging.SubscriptionsGetUser do
  @moduledoc "Op `subscriptions.get_user` (05 §11.8): a user's topic choices."

  alias Ket.Messaging.{Send, Subscriptions}
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SubscriptionsGetUserInput",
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
      title: "SubscriptionsGetUserOutput",
      type: :object,
      properties: %{
        user_id: %Schema{type: :string},
        unsubscribed_all: %Schema{
          type: :boolean,
          description:
            "the user unsubscribed from all: every marketing send is suppressed until an opt-in"
        },
        subscriptions: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              topic: %Schema{type: :string},
              name: %Schema{type: :string},
              channel: %Schema{type: :string},
              status: %Schema{type: :string, enum: ~w(opted_in opted_out)},
              source: %Schema{
                type: :string,
                nullable: true,
                description: "where the choice came from; null: the topic default"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "subscriptions.get_user",
    summary: "Read a user's subscription choices",
    description: """
    Lists every subscription topic of the project per channel with the user's status: their choice (source
    preference_center, one_click, api, sdk or import) or the topic default (source null), which reads opted_out for
    users in an opt-in consent region or with opt_in_everywhere. unsubscribed_all: the user unsubscribed from all
    marketing. For custom preference pages; identify the user by user_id or app_user_id.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/subscriptions"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), app_user_id: "u_42"},
        output: %{
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          unsubscribed_all: false,
          subscriptions: [
            %{
              topic: "product_updates",
              name: "Product updates",
              channel: "email",
              status: "opted_out",
              source: "api"
            }
          ]
        },
        note: "a user who opted out"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, user_id} <- user(t.env_id, input), do: {:ok, view(t, user_id)}
  end

  @doc false
  def view(t, user_id) do
    opt_in? = Send.opt_in_required?(t.env, user_id)

    %{
      user_id: user_id,
      unsubscribed_all: Subscriptions.unsubscribed_all?(t.env_id, user_id),
      subscriptions: Subscriptions.for_user(t.project_id, t.env_id, user_id, opt_in?)
    }
  end

  @doc false
  def user(_env_id, %{user_id: id}) when is_binary(id) do
    case Ket.ID.decode(id) do
      {:ok, {"usr", _}} ->
        {:ok, id}

      _ ->
        {:error, Ket.Error.new(:invalid_input, "user_id is not a usr_ id", %{field: "user_id"})}
    end
  end

  def user(env_id, %{app_user_id: app}) when is_binary(app) and app != "",
    do: {:ok, Ket.ID.derive_user(env_id, :app_user, app)}

  def user(_env_id, _input),
    do:
      {:error,
       Ket.Error.new(:invalid_input, "user_id or app_user_id is required", %{field: "user_id"})}
end

defmodule Ket.Ops.Messaging.SubscriptionsSetUser do
  @moduledoc "Op `subscriptions.set_user` (05 §11.8)."

  alias Ket.Messaging.Subscriptions
  alias Ket.Ops.Messaging.{Schemas, SubscriptionsGetUser}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SubscriptionsSetUserInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        user_id: %Schema{type: :string, description: "`usr_` id (or pass app_user_id)"},
        app_user_id: %Schema{type: :string, maxLength: 255},
        choices: %Schema{
          type: :array,
          maxItems: 200,
          items: %Schema{
            type: :object,
            properties: %{
              topic: %Schema{type: :string},
              channel: %Schema{type: :string, description: "omitted: every channel of the topic"},
              status: %Schema{type: :string, enum: ~w(opted_in opted_out)}
            },
            required: [:topic, :status],
            additionalProperties: false
          }
        },
        source: %Schema{
          type: :string,
          enum: Subscriptions.sources(),
          description: "default api"
        },
        unsubscribe_all: %Schema{
          type: :boolean,
          description:
            "true: opt out of every topic and suppress every marketing send; false: clear it (an opt-in also does)"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "subscriptions.set_user",
    summary: "Set a user's subscription choices",
    description: """
    Records a user's opt-ins and opt-outs: each choice names a topic, optionally a channel (else every channel of
    the topic) and opted_in or opted_out. All-or-nothing: an unknown topic or a channel the topic lacks writes
    nothing. source (default api) is kept with the choice. unsubscribe_all: true opts out of every topic and
    suppresses every marketing send (also without a topic) until an opt-in; any opt-in or false clears it. Pass
    choices, unsubscribe_all or both. Returns the user's statuses as subscriptions.get_user.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: SubscriptionsGetUser.Output,
    http: {:put, "/api/v1/environments/:env_id/subscriptions"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          app_user_id: "u_42",
          choices: [%{topic: "product_updates", status: "opted_out"}]
        },
        output: %{
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          unsubscribed_all: false,
          subscriptions: [
            %{
              topic: "product_updates",
              name: "Product updates",
              channel: "email",
              status: "opted_out",
              source: "api"
            }
          ]
        },
        note: "an opt-out from a custom preference page"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]
    choices = Enum.map(input.choices || [], &Map.new/1)

    with :ok <- something(choices, input.unsubscribe_all),
         {:ok, user_id} <- SubscriptionsGetUser.user(t.env_id, input),
         :ok <- set(t, user_id, choices, input) do
      {:ok, SubscriptionsGetUser.view(t, user_id),
       %{choices: [nil, choices], unsubscribe_all: [nil, input.unsubscribe_all]}}
    end
  end

  defp something([], nil),
    do:
      {:error,
       Ket.Error.new(:invalid_input, "pass choices or unsubscribe_all", %{field: "choices"})}

  defp something(_choices, _all), do: :ok

  defp set(t, user_id, choices, %{unsubscribe_all: true} = input) do
    source = input.source || "api"

    with :ok <- Subscriptions.unsubscribe_all(t.project_id, t.env_id, user_id, source),
         do: set(t, user_id, choices, %{input | unsubscribe_all: nil})
  end

  defp set(_t, _user_id, [], %{unsubscribe_all: nil}), do: :ok

  defp set(t, user_id, choices, input) do
    opts = if is_boolean(input.unsubscribe_all), do: [unsubscribe_all: false], else: []

    Subscriptions.set_for_user(
      t.project_id,
      t.env_id,
      user_id,
      choices,
      input.source || "api",
      opts
    )
  end
end
