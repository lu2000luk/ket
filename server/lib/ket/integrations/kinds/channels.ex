defmodule Ket.Integrations.Kinds.Channels do
  @moduledoc """
  The notification channels `Ket.Alerts.Channels` already sends (Discord, Slack, Microsoft Teams, email, a Standard
  Webhooks signed webhook, PagerDuty) as integration kinds (12 §4.3): `deliver/3` and `test/2` hand the install's
  config and credentials to `Ket.Alerts.Channels.deliver/2` as its action. A test sends one info message (PagerDuty
  also resolves it right away). No dry request exists for incoming-webhook URLs, so `health/2` is `:skip`: the
  status follows deliveries.

  `use Ket.Integrations.Kinds.Channels, type: "discord", title: ..., schema: ..., sink: bool` defines one kind.
  """

  @doc false
  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour Ket.Integrations.Kind
      @type_key Keyword.fetch!(opts, :type)
      @title Keyword.fetch!(opts, :title)
      @schema Keyword.fetch!(opts, :schema)
      @description opts[:description]
      @caps if(opts[:sink],
              do: ["notification_channel", "alert_sink"],
              else: ["notification_channel"]
            )

      @impl true
      def meta,
        do: %{
          title: @title,
          category: :notifications,
          description: @description,
          docs: "docs/guides/integrations/README.md"
        }

      @impl true
      def config_schema, do: @schema

      @impl true
      def capabilities, do: @caps

      @impl true
      def test(install, _opts), do: Ket.Integrations.Kinds.Channels.test(@type_key, install)

      @impl true
      def health(_install, _opts), do: :skip

      @impl true
      def deliver(install, msg, _opts),
        do: Ket.Integrations.Kinds.Channels.deliver(@type_key, install, msg)
    end
  end

  @doc "Sends `msg` through the install as a `Ket.Alerts.Channels` action of `type`."
  @spec deliver(String.t(), map(), map()) :: :ok | {:error, String.t()}
  def deliver(type, install, msg) do
    action =
      install.config
      |> Map.merge(install.credentials)
      |> Map.put("type", type)

    Ket.Alerts.Channels.deliver(action, Map.merge(%{severity: "info", url: nil}, msg))
  end

  @doc false
  def test(type, install) do
    msg = %{
      title: "Test notification from Ket",
      text: "Sent by integrations.test for #{install.name}.",
      severity: "info",
      url: nil,
      dedup_key: "ket-test-#{install.name}",
      data: %{"type" => "integration.test", "integration" => install.name}
    }

    with :ok <- deliver(type, install, msg),
         :ok <- deliver(type, install, Map.put(msg, :action, :resolve)),
         do: {:ok, %{sent: true}}
  end

  @doc false
  def url(title),
    do: %{"type" => "string", "format" => "uri", "maxLength" => 2048, "title" => title}

  @doc false
  def secret_url(title), do: Map.put(url(title), "writeOnly", true)
end

defmodule Ket.Integrations.Kinds.Channels.Discord do
  @moduledoc "Kind `discord`: a Discord Execute Webhook URL (12 §4.3)."
  alias Ket.Integrations.Kinds.Channels

  use Channels,
    type: "discord",
    title: "Discord",
    description: "Messages to a Discord channel through a channel webhook.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "url" => Channels.secret_url("Webhook URL"),
        "mention" => %{
          "type" => "string",
          "title" => "Mention",
          "enum" => ["here", "everyone"],
          "description" => "Pings the channel with every message"
        }
      },
      "required" => ["url"]
    }
end

defmodule Ket.Integrations.Kinds.Channels.Slack do
  @moduledoc "Kind `slack`: an incoming-webhook URL, or a bot token and channel (`chat.postMessage`, 12 §4.3)."
  alias Ket.Integrations.Kinds.Channels

  use Channels,
    type: "slack",
    title: "Slack",
    description: "Messages to a Slack channel through an incoming webhook or a bot token.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "url" => Channels.secret_url("Incoming webhook URL"),
        "token" => %{
          "type" => "string",
          "title" => "Bot token",
          "writeOnly" => true,
          "maxLength" => 512,
          "description" => "Instead of a webhook URL; uploads report files"
        },
        "channel" => %{
          "type" => "string",
          "title" => "Channel ID",
          "maxLength" => 64,
          "examples" => ["C0123456789"]
        }
      }
    }
end

defmodule Ket.Integrations.Kinds.Channels.MSTeams do
  @moduledoc "Kind `msteams`: a Microsoft Teams Workflows webhook URL (an Adaptive Card, 12 §4.3)."
  alias Ket.Integrations.Kinds.Channels

  use Channels,
    type: "msteams",
    title: "Microsoft Teams",
    description: "Adaptive Card messages through a Teams Workflows webhook.",
    schema: %{
      "type" => "object",
      "properties" => %{"url" => Channels.secret_url("Workflows webhook URL")},
      "required" => ["url"]
    }
end

defmodule Ket.Integrations.Kinds.Channels.Email do
  @moduledoc "Kind `email`: mail through the instance SMTP server (`KET_SMTP_URL`, 12 §4.3)."
  use Ket.Integrations.Kinds.Channels,
    type: "email",
    title: "Email",
    description: "Mail to a list of addresses through the instance's SMTP server.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "to" => %{
          "type" => "array",
          "title" => "Recipients",
          "items" => %{"type" => "string", "format" => "email", "maxLength" => 320},
          "minItems" => 1,
          "maxItems" => 50
        }
      },
      "required" => ["to"]
    }
end

defmodule Ket.Integrations.Kinds.Channels.Webhook do
  @moduledoc "Kind `webhook`: a JSON POST signed with Standard Webhooks headers when a secret is set (12 §4.3)."
  alias Ket.Integrations.Kinds.Channels

  use Channels,
    type: "webhook",
    title: "Webhook",
    sink: true,
    description: "A signed JSON POST to any HTTPS endpoint.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "url" => Channels.url("URL"),
        "secret" => %{
          "type" => "string",
          "title" => "Signing secret",
          "writeOnly" => true,
          "maxLength" => 512,
          "description" => "Standard Webhooks; a whsec_ value or any string"
        }
      },
      "required" => ["url"]
    }
end

defmodule Ket.Integrations.Kinds.Channels.PagerDuty do
  @moduledoc "Kind `pagerduty`: Events API v2 triggers and resolves with a dedup key (12 §4.3)."
  use Ket.Integrations.Kinds.Channels,
    type: "pagerduty",
    title: "PagerDuty",
    sink: true,
    description: "Incidents through the Events API v2, resolved when the alert resolves.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "routing_key" => %{
          "type" => "string",
          "title" => "Integration key",
          "writeOnly" => true,
          "minLength" => 8,
          "maxLength" => 128
        },
        "severity" => %{
          "type" => "string",
          "title" => "Severity",
          "enum" => ["critical", "error", "warning", "info"],
          "description" => "Overrides the alert's own severity"
        }
      },
      "required" => ["routing_key"]
    }
end
