defmodule Ket.Ops.Messaging.Schemas do
  @moduledoc false
  # shared input fields, views and examples of the messaging Ops (05 §11–§12, roadmap #116)
  alias Ket.Messaging.Providers
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @chn "chn_01h455vb4pex5vsknk084sn02q"
  @at "2026-03-01T10:00:00.000Z"

  def env_example, do: @env
  def chn_example, do: @chn
  def at_example, do: @at

  def env_id, do: %Schema{type: :string, description: "Environment id (`env_...`)"}
  def project_id, do: %Schema{type: :string, description: "Project id (`prj_...`)"}

  def channel,
    do: %Schema{
      type: :string,
      enum: Providers.channels(),
      description: "message channel"
    }

  # cast nested objects are structs or atom-keyed maps: back to plain JSON values
  def plain(v) when is_list(v), do: Enum.map(v, &plain/1)
  def plain(%_{} = s), do: s |> Map.from_struct() |> plain()
  def plain(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), plain(v)} end)
  def plain(v), do: v
end

defmodule Ket.Ops.Messaging.Connection do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Messaging.{Connections, Providers}
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "MessagingChannelConnection",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`chn_` id"},
      env_id: %Schema{type: :string},
      channel: %Schema{type: :string, enum: ~w(email webhook slack discord)},
      provider: %Schema{
        type: :string,
        description:
          "ses, postmark, resend, sendgrid, mailgun, smtp, webhook, slack, discord or script:<slug>"
      },
      name: %Schema{type: :string},
      config: %Schema{
        type: :object,
        additionalProperties: true,
        description: "non-secret settings"
      },
      secrets_set: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "names of the stored secret fields (values are never returned)"
      },
      is_default: %Schema{
        type: :boolean,
        description: "the channel's default connection of the env"
      },
      verified_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "last passing channels.test since the settings changed"
      },
      callback_path: %Schema{
        type: :string,
        nullable: true,
        description: "where the provider posts delivery events (configure it at the provider)"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def render(c) do
    %{
      id: c.id,
      env_id: c.env_id,
      channel: c.channel,
      provider: c.provider,
      name: c.name,
      config: c.config || %{},
      secrets_set: Connections.secret_keys(c),
      is_default: c.is_default,
      verified_at: c.verified_at,
      callback_path: callback_path(c),
      created_at: c.inserted_at,
      updated_at: c.updated_at
    }
  end

  # script providers (05 §11.4.1) verify in their callback hook; the endpoint answers 404 while it has none
  defp callback_path(%{provider: "script:" <> _, id: id}),
    do: "/api/v1/messaging/callbacks/script/#{id}"

  defp callback_path(c) do
    {:ok, p} = Providers.fetch(c.provider)
    if p.callbacks, do: "/api/v1/messaging/callbacks/#{c.provider}/#{c.id}"
  end

  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: Schemas.chn_example(),
          env_id: Schemas.env_example(),
          channel: "email",
          provider: "postmark",
          name: "Postmark",
          config: %{"from" => "hello@example.com", "from_name" => "Example"},
          secrets_set: ["api_key", "webhook_password", "webhook_user"],
          is_default: true,
          verified_at: nil,
          callback_path: "/api/v1/messaging/callbacks/postmark/#{Schemas.chn_example()}",
          created_at: Schemas.at_example(),
          updated_at: Schemas.at_example()
        },
        over
      )
end

defmodule Ket.Ops.Messaging.Topic do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "MessagingTopic",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`sub_` id"},
      project_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      channels: %Schema{type: :array, items: %Schema{type: :string}},
      default_status: %Schema{type: :string, enum: ~w(opted_in opted_out)},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def render(t),
    do: %{
      id: t.id,
      project_id: t.project_id,
      key: t.key,
      name: t.name,
      channels: t.channels,
      default_status: t.default_status,
      created_at: t.inserted_at,
      updated_at: t.updated_at
    }

  def example,
    do: %{
      id: "sub_01h455vb4pex5vsknk084sn02q",
      project_id: "prj_01h455vb4pex5vsknk084sn02q",
      key: "product_updates",
      name: "Product updates",
      channels: ["email"],
      default_status: "opted_in",
      created_at: "2026-03-01T10:00:00.000Z",
      updated_at: "2026-03-01T10:00:00.000Z"
    }
end

defmodule Ket.Ops.Messaging.Suppression do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Messaging.Suppressions
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "MessagingSuppression",
    type: :object,
    properties: %{
      channel: %Schema{type: :string},
      address_hash: %Schema{type: :string, description: "hex sha256 of the normalized address"},
      reason: %Schema{type: :string, enum: Suppressions.reasons()},
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def render(s),
    do: %{
      channel: s.channel,
      address_hash: Base.encode16(s.address_hash, case: :lower),
      reason: s.reason,
      created_at: s.inserted_at
    }

  def example,
    do: %{
      channel: "email",
      address_hash: "973dfe463ec85785f5f95af5ba3906eedb2d931c24e69824a89ea65dba4e813b",
      reason: "hard_bounce",
      created_at: "2026-03-01T10:00:00.000Z"
    }
end

defmodule Ket.Ops.Messaging.Delivery do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Messaging.Deliveries
  alias OpenApiSpex.Schema

  @fields ~w(id env_id user_id channel connection_id provider category topic template_id template_version journey_id
             journey_version node_id run_id variant source status reason provider_message_id attempts sent_at)a

  OpenApiSpex.schema(%{
    title: "MessagingDelivery",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`dlv_` id"},
      env_id: %Schema{type: :string},
      user_id: %Schema{type: :string},
      channel: %Schema{type: :string},
      connection_id: %Schema{type: :string, nullable: true},
      provider: %Schema{type: :string, nullable: true},
      category: %Schema{type: :string, enum: ~w(marketing transactional operational)},
      topic: %Schema{type: :string, nullable: true},
      template_id: %Schema{type: :string, nullable: true},
      template_version: %Schema{type: :integer, nullable: true},
      journey_id: %Schema{type: :string, nullable: true},
      journey_version: %Schema{type: :integer, nullable: true},
      node_id: %Schema{type: :string, nullable: true},
      run_id: %Schema{
        type: :string,
        nullable: true,
        description: "`bcr_`: the broadcast run that sent it"
      },
      variant: %Schema{
        type: :string,
        nullable: true,
        description: "the broadcast variant it carried"
      },
      source: %Schema{
        type: :string,
        description: "api, script, agent, journey, broadcast or test"
      },
      status: %Schema{type: :string, enum: Deliveries.statuses()},
      reason: %Schema{
        type: :string,
        nullable: true,
        description:
          "suppressed: no_address, consent, unsubscribed, topic, list, cap, hook_cancel; deferred: cap, quiet_hours; failed: provider_rejected, provider_error, connection_removed; bounced: hard, soft"
      },
      provider_message_id: %Schema{type: :string, nullable: true},
      attempts: %Schema{type: :integer},
      sent_at: %Schema{type: :string, format: :"date-time", nullable: true},
      history: %Schema{
        type: :array,
        description: "status changes, oldest first (at most 50)",
        items: %Schema{
          type: :object,
          properties: %{
            status: %Schema{type: :string},
            reason: %Schema{type: :string, nullable: true},
            at: %Schema{type: :string, format: :"date-time"}
          }
        }
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def render(d),
    do:
      d
      |> Map.take(@fields)
      |> Map.merge(%{
        history: d.history || [],
        created_at: d.inserted_at,
        updated_at: d.updated_at
      })

  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "dlv_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          channel: "email",
          connection_id: "chn_01h455vb4pex5vsknk084sn02q",
          provider: "postmark",
          category: "marketing",
          topic: "product_updates",
          template_id: nil,
          template_version: nil,
          journey_id: nil,
          journey_version: nil,
          node_id: nil,
          run_id: nil,
          variant: nil,
          source: "journey",
          status: "delivered",
          reason: nil,
          provider_message_id: "b7bc2f4a-e38e-4336-af7d-e6c392c2f817",
          attempts: 1,
          sent_at: "2026-03-01T10:00:01.000Z",
          history: [
            %{status: "queued", reason: nil, at: "2026-03-01T10:00:00.000Z"},
            %{status: "sent", reason: nil, at: "2026-03-01T10:00:01.000Z"},
            %{status: "delivered", reason: nil, at: "2026-03-01T10:00:03.000Z"}
          ],
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:03.000Z"
        },
        over
      )
end
