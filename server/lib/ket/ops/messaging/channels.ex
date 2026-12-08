defmodule Ket.Ops.Messaging.ChannelsConnect do
  @moduledoc "Op `channels.connect` (05 §11.4): add a channel connection to an environment."

  alias Ket.Messaging.{Connections, Providers}
  alias Ket.Ops.Messaging.{Connection, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ChannelsConnectInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        provider: %Schema{
          type: :string,
          pattern: "^(#{Enum.join(Providers.names(), "|")}|script:[A-Za-z0-9_.-]{1,64})$",
          description: "a built-in provider or script:<slug> (see channels.providers)"
        },
        name: %Schema{type: :string, minLength: 1, maxLength: 100},
        config: %Schema{
          type: :object,
          additionalProperties: true,
          description: "non-secret settings"
        },
        secrets: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "credentials, write-only (sealed in the vault)"
        },
        is_default: %Schema{
          type: :boolean,
          description: "make it the channel's default (the first one is)"
        }
      },
      required: [:env_id, :provider, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "channels.connect",
    summary: "Connect a messaging channel",
    description: """
    Adds a channel connection to the environment: email through ses, postmark, resend, sendgrid, mailgun or smtp
    (Swoosh), webhook (config.endpoint_id: a webhooks.create endpoint of the env or org, signed and retried there),
    slack (secrets.url incoming webhook, or secrets.token with config.channel), discord (secrets.url), or a script
    email provider deployed in the env (script:<slug>; config only, ket-secret fields name project secrets). config
    and secrets follow the provider's config_schema from channels.providers; config.rate_per_s caps the send rate.
    secrets are write-only: stored encrypted and never returned (secrets_set lists the names). The first connection
    of a channel is its default; the send pipeline uses the default unless a send names a connection. Providers
    with callbacks get a callback_path to configure at the provider (delivered, bounced, complained, opened,
    clicked; signed with the webhook secrets). Run channels.test to verify.
    """,
    permission: "messaging:admin",
    scope: :environment,
    input: Input,
    output: Connection,
    http: {:post, "/api/v1/environments/:env_id/channels"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "channels.remove"},
    sensitive_inputs: [:secrets],
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          provider: "postmark",
          name: "Postmark",
          config: %{"from" => "hello@example.com", "from_name" => "Example"},
          secrets: %{
            "api_key" => "pm-server-token",
            "webhook_user" => "ket",
            "webhook_password" => "s3cret"
          }
        },
        output: Connection.example(),
        note: "Postmark with basic-auth callbacks"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = %{
      provider: input.provider,
      name: input.name,
      config: Schemas.plain(input.config || %{}),
      secrets: Schemas.plain(input.secrets || %{}),
      is_default: input.is_default
    }

    with {:ok, c} <- Connections.connect(opts[:target], attrs) do
      {:ok, Connection.render(c),
       %{provider: [nil, c.provider], name: [nil, c.name], config: [nil, c.config]}}
    end
  end
end

defmodule Ket.Ops.Messaging.ChannelsUpdate do
  @moduledoc "Op `channels.update` (05 §11.4)."

  alias Ket.Messaging.Connections
  alias Ket.Ops.Messaging.{Connection, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ChannelsUpdateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: %Schema{type: :string, description: "`chn_` id"},
        name: %Schema{type: :string, minLength: 1, maxLength: 100},
        config: %Schema{
          type: :object,
          additionalProperties: true,
          description: "merged; a null value removes a field"
        },
        secrets: %Schema{
          type: :object,
          additionalProperties: true,
          description: "merged; a null value removes a field"
        },
        is_default: %Schema{type: :boolean, description: "true: make it the channel's default"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "channels.update",
    summary: "Change a channel connection",
    description: """
    Changes a channel connection: name, config and secrets are merged into the stored ones (a null value removes a
    field; secrets stay write-only), is_default true makes it the channel's default. The provider cannot change
    (connect a new one instead). Changing config or secrets clears verified_at until the next passing
    channels.test.
    """,
    permission: "messaging:admin",
    scope: :environment,
    input: Input,
    output: Connection,
    http: {:patch, "/api/v1/environments/:env_id/channels/:id"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    sensitive_inputs: [:secrets],
    examples: [
      %{
        input: %{
          env_id: Schemas.env_example(),
          id: Schemas.chn_example(),
          config: %{"message_stream" => "broadcast"}
        },
        output:
          Connection.example(%{
            config: %{
              "from" => "hello@example.com",
              "from_name" => "Example",
              "message_stream" => "broadcast"
            }
          }),
        note: "send through Postmark's broadcast stream"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = %{
      name: input.name,
      config: input.config && Schemas.plain(input.config),
      secrets: input.secrets && Schemas.plain(input.secrets),
      is_default: input.is_default
    }

    with {:ok, old} <- Connections.get(opts[:target], input.id),
         {:ok, c} <- Connections.update(opts[:target], input.id, attrs) do
      {:ok, Connection.render(c), %{config: [old.config, c.config], name: [old.name, c.name]}}
    end
  end
end

defmodule Ket.Ops.Messaging.ChannelsRemove do
  @moduledoc "Op `channels.remove` (05 §11.4)."

  alias Ket.Messaging.Connections
  alias Ket.Ops.Messaging.{Connection, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ChannelsRemoveInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: %Schema{type: :string, description: "`chn_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "channels.remove",
    summary: "Remove a channel connection",
    description: """
    Removes a channel connection: queued and deferred deliveries through it fail with reason connection_removed,
    its callbacks stop being accepted, and the oldest other connection of the channel becomes the default.
    Delivery history is kept.
    """,
    permission: "messaging:admin",
    scope: :environment,
    input: Input,
    output: Connection,
    http: {:delete, "/api/v1/environments/:env_id/channels/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :messaging,
    undo: :soft_delete,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: Schemas.chn_example()},
        output: Connection.example(%{is_default: false}),
        note: "remove the Postmark connection"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, c} <- Connections.remove(opts[:target], input.id),
         do: {:ok, Connection.render(c), %{deleted: [false, true]}}
  end
end

defmodule Ket.Ops.Messaging.ChannelsList do
  @moduledoc "Op `channels.list` (05 §11.4)."

  alias Ket.Messaging.Connections
  alias Ket.Ops.Messaging.{Connection, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ChannelsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{env_id: Schemas.env_id(), channel: Schemas.channel()}),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ChannelsListOutput",
      type: :object,
      properties: %{connections: %Schema{type: :array, items: Connection}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "channels.list",
    summary: "List channel connections",
    description: """
    Lists the environment's channel connections, oldest first, optionally of one channel; limit per page (default
    50; pass next as after). Secrets are never returned, secrets_set names the stored ones.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/channels"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), channel: "email"},
        output: %{connections: [Connection.example()], next: nil},
        note: "the email connections"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {cs, next}} <-
           Connections.page(
             opts[:target],
             Keyword.put(Page.opts(input), :channel, input.channel)
           ),
         do: {:ok, %{connections: Enum.map(cs, &Connection.render/1), next: next}}
  end
end

defmodule Ket.Ops.Messaging.ChannelsProviders do
  @moduledoc "Op `channels.providers` (05 §11.4, §11.4.1)."

  alias Ket.Messaging.{Providers, ScriptProviders}
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ChannelsProvidersInput",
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
      title: "ChannelsProvidersOutput",
      type: :object,
      properties: %{
        providers: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              provider: %Schema{type: :string},
              channel: %Schema{type: :string},
              label: %Schema{type: :string},
              source: %Schema{type: :string, enum: ["builtin", "script"]},
              script: %Schema{
                type: :string,
                description: "script providers: the slug of the script that registers it"
              },
              config_schema: %Schema{
                type: :object,
                additionalProperties: true,
                description: "JSON Schema of config and secrets (secret fields are writeOnly)"
              },
              callbacks: %Schema{type: :boolean, description: "accepts signed delivery callbacks"}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "channels.providers",
    summary: "List messaging providers",
    description: """
    Lists the providers a channel connection can use, with their channel, label, whether they accept delivery
    callbacks and the JSON Schema of their config and secrets fields (secret fields are writeOnly and go in
    channels.connect secrets). Built-in: ses, postmark, resend, sendgrid, mailgun, smtp (email), webhook, slack,
    discord. Script email providers deployed in the env (messaging.provider hooks) are listed as script:<slug>
    with source script; their ket-secret fields take a project secret's name.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/channel-providers"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example()},
        output: %{
          providers: [
            %{
              provider: "discord",
              channel: "discord",
              label: "Discord",
              source: "builtin",
              config_schema: %{
                "type" => "object",
                "properties" => %{
                  "url" => %{
                    "type" => "string",
                    "writeOnly" => true,
                    "description" => "webhook URL"
                  }
                },
                "required" => ["url"]
              },
              callbacks: false
            }
          ]
        },
        note: "one entry shown"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, %{providers: Providers.list() ++ ScriptProviders.list(opts[:target].env_id)}}
end

defmodule Ket.Ops.Messaging.ChannelsTest do
  @moduledoc "Op `channels.test` (05 §11.4): send one test message through a connection."

  alias Ket.Messaging.{Channels, Connections}
  alias Ket.Ops.Messaging.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ChannelsTestInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: %Schema{type: :string, description: "`chn_` id"},
        to: %Schema{
          type: :string,
          format: :email,
          maxLength: 320,
          description: "email: the recipient"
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
      title: "ChannelsTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        provider_message_id: %Schema{type: :string, nullable: true},
        error: %Schema{
          type: :string,
          nullable: true,
          description: "the provider's answer, without credentials"
        },
        verified_at: %Schema{type: :string, format: :"date-time", nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "channels.test",
    summary: "Send a test message through a channel connection",
    description: """
    Sends one test message through a connection, outside the send pipeline (no consent, cap or suppression checks,
    no delivery row): an email to `to` (required for email connections), a message.sent webhook delivery, or a
    Slack/Discord post. ok true marks the connection verified; ok false gives the provider's error (never the
    credentials). Use it after channels.connect or a credentials change.
    """,
    permission: "messaging:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/channels/:id/test"},
    risk: :egress,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: Schemas.chn_example(), to: "me@example.com"},
        output: %{
          ok: true,
          provider_message_id: "b7bc2f4a-e38e-4336-af7d-e6c392c2f817",
          error: nil,
          verified_at: Schemas.at_example()
        },
        note: "a test email"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, c} <- Connections.get(opts[:target], input.id),
         :ok <- recipient(c, input.to),
         {:ok, secrets} <- Connections.secrets(c) do
      id = Ket.ID.generate("dlv")

      msg = %{
        "delivery_id" => id,
        "to" => %{"email" => input.to},
        "subject" => "Ket test message",
        "text" => "This test message from Ket reached you through the #{c.name} connection.",
        "html" =>
          "<p>This test message from Ket reached you through the <b>#{escape(c.name)}</b> connection.</p>",
        "channel" => c.channel,
        "category" => "operational"
      }

      case Channels.send(c, secrets, msg) do
        {:ok, pid} ->
          verified(c, pid)

        {:ok, pid, _extra} ->
          verified(c, pid)

        {_, reason} ->
          {:ok, %{ok: false, provider_message_id: nil, error: reason, verified_at: c.verified_at},
           :unchanged}

        {_, reason, _suppress} ->
          {:ok, %{ok: false, provider_message_id: nil, error: reason, verified_at: c.verified_at},
           :unchanged}
      end
    end
  end

  defp verified(c, pid) do
    c = Connections.verified!(c)

    {:ok, %{ok: true, provider_message_id: pid, error: nil, verified_at: c.verified_at},
     :unchanged}
  end

  defp recipient(%{channel: "email"}, to) when is_binary(to), do: :ok

  defp recipient(%{channel: "email"}, _),
    do:
      {:error,
       Ket.Error.new(:invalid_input, "to is required for an email connection", %{field: "to"})}

  defp recipient(_c, _to), do: :ok

  defp escape(s), do: Plug.HTML.html_escape(s)
end
