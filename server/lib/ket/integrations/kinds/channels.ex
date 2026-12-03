defmodule Ket.Integrations.Kinds.Channels do
  @moduledoc """
  The notification channels `Ket.Alerts.Channels` sends (Discord, Slack, Microsoft Teams, email, a Standard Webhooks
  signed webhook, PagerDuty, and since #232 ntfy, Gotify, Matrix, Mattermost, Telegram, Grafana IRM and
  Alertmanager) as integration kinds (12 §4.3): `deliver/3` and `test/2` hand the install's config and credentials
  to `Ket.Alerts.Channels.deliver/2` as its action. A test sends one info message (the alert sinks also resolve it
  right away). `health/2` is the channel's dry check (`Ket.Alerts.Channels.check/1`: Telegram `getMe`, Gotify
  `/health`); the others have none (`:skip`), so their status follows deliveries.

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
      def health(install, _opts),
        do:
          Ket.Integrations.Kinds.Channels.action(@type_key, install)
          |> Ket.Alerts.Channels.check()

      @impl true
      def deliver(install, msg, _opts),
        do: Ket.Integrations.Kinds.Channels.deliver(@type_key, install, msg)
    end
  end

  @doc "Sends `msg` through the install as a `Ket.Alerts.Channels` action of `type`."
  @spec deliver(String.t(), map(), map()) :: :ok | {:error, String.t()}
  def deliver(type, install, msg),
    do:
      Ket.Alerts.Channels.deliver(
        action(type, install),
        Map.merge(%{severity: "info", url: nil}, msg)
      )

  @doc "The `Ket.Alerts.Channels` action of `install`: its config and credentials with `type`."
  @spec action(String.t(), map()) :: map()
  def action(type, install),
    do: install.config |> Map.merge(install.credentials) |> Map.put("type", type)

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

defmodule Ket.Integrations.Kinds.Channels.Ntfy do
  @moduledoc "Kind `ntfy`: push notifications through an ntfy server and topic (12 §4.3)."
  alias Ket.Integrations.Kinds.Channels

  use Channels,
    type: "ntfy",
    title: "ntfy",
    description: "Push notifications to an ntfy topic, priority from the alert's severity.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "url" => Map.put(Channels.url("Server URL"), "default", "https://ntfy.sh"),
        "topic" => %{
          "type" => "string",
          "title" => "Topic",
          "pattern" => "^[A-Za-z0-9_-]{1,64}$"
        },
        "token" => %{
          "type" => "string",
          "title" => "Access token",
          "writeOnly" => true,
          "maxLength" => 256
        },
        "username" => %{"type" => "string", "title" => "Username", "maxLength" => 128},
        "password" => %{
          "type" => "string",
          "title" => "Password",
          "writeOnly" => true,
          "maxLength" => 256
        }
      },
      "required" => ["url", "topic"]
    }
end

defmodule Ket.Integrations.Kinds.Channels.Gotify do
  @moduledoc "Kind `gotify`: messages through a Gotify server's application token (12 §4.3)."
  alias Ket.Integrations.Kinds.Channels

  use Channels,
    type: "gotify",
    title: "Gotify",
    description: "Messages to a Gotify application, priority from the alert's severity.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "url" => Channels.url("Server URL"),
        "token" => %{
          "type" => "string",
          "title" => "Application token",
          "writeOnly" => true,
          "maxLength" => 256
        }
      },
      "required" => ["url", "token"]
    }
end

defmodule Ket.Integrations.Kinds.Channels.Matrix do
  @moduledoc "Kind `matrix`: `m.notice` messages to a Matrix room (12 §4.3)."
  alias Ket.Integrations.Kinds.Channels

  use Channels,
    type: "matrix",
    title: "Matrix",
    description: "Notices to a Matrix room through a bot account's access token.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "url" => Map.put(Channels.url("Homeserver URL"), "examples", ["https://matrix.org"]),
        "room_id" => %{
          "type" => "string",
          "title" => "Room ID",
          "pattern" => "^!.+:.+$",
          "maxLength" => 255,
          "examples" => ["!abcdef:matrix.org"]
        },
        "token" => %{
          "type" => "string",
          "title" => "Access token",
          "writeOnly" => true,
          "maxLength" => 512
        }
      },
      "required" => ["url", "room_id", "token"]
    }
end

defmodule Ket.Integrations.Kinds.Channels.Mattermost do
  @moduledoc "Kind `mattermost`: a Mattermost incoming webhook (12 §4.3)."
  alias Ket.Integrations.Kinds.Channels

  use Channels,
    type: "mattermost",
    title: "Mattermost",
    description: "Messages to a Mattermost channel through an incoming webhook.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "url" => Channels.secret_url("Incoming webhook URL"),
        "channel" => %{"type" => "string", "title" => "Channel override", "maxLength" => 64},
        "username" => %{"type" => "string", "title" => "Username", "maxLength" => 64},
        "icon_url" => Channels.url("Icon URL")
      },
      "required" => ["url"]
    }
end

defmodule Ket.Integrations.Kinds.Channels.Telegram do
  @moduledoc "Kind `telegram`: `sendMessage` through a Telegram bot (12 §4.3); health is `getMe`."
  use Ket.Integrations.Kinds.Channels,
    type: "telegram",
    title: "Telegram",
    description:
      "Messages to a Telegram chat or topic through a bot; info alerts arrive silently.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "token" => %{
          "type" => "string",
          "title" => "Bot token",
          "writeOnly" => true,
          "pattern" => "^[0-9]+:[A-Za-z0-9_-]+$",
          "maxLength" => 128
        },
        "chat_id" => %{
          "type" => "string",
          "title" => "Chat ID",
          "maxLength" => 64,
          "examples" => ["-1001234567890", "@ops_alerts"]
        },
        "thread_id" => %{"type" => "integer", "title" => "Topic ID", "minimum" => 1}
      },
      "required" => ["token", "chat_id"]
    }
end

defmodule Ket.Integrations.Kinds.Channels.GrafanaIRM do
  @moduledoc "Kind `grafana_irm`: Grafana IRM (or OnCall) formatted webhook, resolved natively (12 §4.3)."
  alias Ket.Integrations.Kinds.Channels

  use Channels,
    type: "grafana_irm",
    title: "Grafana IRM",
    sink: true,
    description: "Alert groups in Grafana IRM or OnCall, resolved when the alert resolves.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "url" => Channels.secret_url("Formatted webhook URL"),
        "token" => %{
          "type" => "string",
          "title" => "Service account token",
          "writeOnly" => true,
          "maxLength" => 512
        }
      },
      "required" => ["url"]
    }
end

defmodule Ket.Integrations.Kinds.Channels.Alertmanager do
  @moduledoc "Kind `alertmanager`: alerts posted to Prometheus Alertmanager's v2 API (12 §4.3, §10.3)."
  alias Ket.Integrations.Kinds.Channels

  use Channels,
    type: "alertmanager",
    title: "Alertmanager",
    sink: true,
    description:
      "Alerts into an Alertmanager routing tree, re-posted while firing and resolved with endsAt.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "url" =>
          Map.put(Channels.url("Alertmanager URL"), "examples", ["http://alertmanager:9093"]),
        "token" => %{
          "type" => "string",
          "title" => "Bearer token",
          "writeOnly" => true,
          "maxLength" => 512
        },
        "labels" => %{
          "type" => "object",
          "title" => "Extra labels",
          "additionalProperties" => %{"type" => "string", "maxLength" => 200}
        }
      },
      "required" => ["url"]
    }
end

defmodule Ket.Integrations.Kinds.ScriptJob do
  @moduledoc """
  Kind `script_job` (12 §4.3): a notification runs the deployed script's `jobs.run:<job>` handler in the
  delivery's environment, with the message's `data` (the incident, rule and labels for an alert) as the job args,
  so a Ket script reacts to an alert without a new hook family. Org and project installs run in the environment
  they are resolved in; an install used without one fails.
  """
  @behaviour Ket.Integrations.Kind

  @slug "^[a-z0-9][a-z0-9-]{0,62}$"
  @job "^[A-Za-z0-9_.:-]{1,100}$"

  @impl true
  def meta,
    do: %{
      title: "Script job",
      category: :automation,
      description: "Runs a script's jobs.run handler with the alert as its args.",
      docs: "docs/guides/alerts.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "script" => %{"type" => "string", "title" => "Script", "pattern" => @slug},
        "job" => %{"type" => "string", "title" => "Job", "pattern" => @job}
      },
      "required" => ["script", "job"]
    }

  @impl true
  def capabilities, do: ["notification_channel", "alert_sink"]

  @impl true
  def test(install, _opts) do
    msg = %{
      title: "Test notification from Ket",
      text: "Sent by integrations.test",
      data: %{"type" => "integration.test", "integration" => install.name}
    }

    with :ok <- deliver(install, msg, []), do: {:ok, %{ran: true}}
  end

  @impl true
  def health(_install, _opts), do: :skip

  @impl true
  def deliver(%{env_id: nil}, _msg, _opts),
    do: {:error, "a script job runs in an environment: use the integration from one"}

  def deliver(install, msg, _opts) do
    %{"script" => slug, "job" => job} = install.config
    hook = "jobs.run:" <> job
    trigger = "alert:" <> (msg[:delivery_id] || Ecto.UUID.generate())

    ctx = fn ->
      %{
        user: nil,
        job: %{
          id: trigger,
          name: job,
          args: Map.put(msg[:data] || %{}, "status", status(msg)),
          enqueuedAt: System.os_time(:millisecond)
        },
        invocation: %{attempt: 1}
      }
    end

    # Ket.Scripts depends on this boundary (utils.notify), so the dispatcher is named at run time
    dispatch = Module.concat(["Ket", "Scripts", "Dispatch"])

    case dispatch.run_job(install.env_id, hook, ctx, trigger_id: trigger, script: slug) do
      {:ok, _} -> :ok
      :none -> {:error, "script #{slug} has no live #{hook} handler in this environment"}
      {:error, %{message: m}} -> {:error, "script #{slug} failed: #{m}"}
      {:error, _} -> {:error, "script #{slug} failed"}
    end
  end

  defp status(%{action: :resolve}), do: "resolved"
  defp status(_msg), do: "firing"
end
