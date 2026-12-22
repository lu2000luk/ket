defmodule Ket.Integrations.Kinds.ScriptSources do
  @moduledoc """
  The kinds that run eligible hooks in another automation tool (12 §5.4, roadmap #233; `Ket.Integrations.ScriptSource`
  has the URLs and auth): `n8n`, `node_red`, `activepieces`, `windmill` and `workflow`. All provide `script_source` and
  `notification_channel`: with `alert_route` set, alerts and `utils.notify` messages start that workflow too, as a
  signed `{type: "ket.notification", timestamp, data: {title, text, severity, url, dedup_key, action}}`.

  `test/2` posts a test notification to `alert_route`; without one it asks the tool's own status page, which proves
  the address and not the credentials (`scripts.test` sends a real test run). `health/2` is `:skip`: the status
  follows the deliveries (`Ket.Integrations.report/3`).
  """

  alias Ket.Integrations.ScriptSource

  @timeout 10_000

  @doc false
  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour Ket.Integrations.Kind
      alias Ket.Integrations.Kinds.ScriptSources
      @opts opts

      @impl true
      def meta,
        do: %{
          title: @opts[:title],
          category: :automation,
          description: @opts[:description],
          docs: @opts[:docs]
        }

      @impl true
      def config_schema, do: ScriptSources.schema(@opts)

      @impl true
      def capabilities, do: ["script_source", "notification_channel"]

      @impl true
      def validate(config, credentials),
        do: ScriptSources.validate(config, credentials)

      @impl true
      def test(install, _opts),
        do: ScriptSources.test(install, @opts[:probe])

      @impl true
      def health(_install, _opts), do: :skip

      @impl true
      def deliver(install, msg, _opts),
        do: ScriptSources.deliver(install, msg)
    end
  end

  @doc false
  def schema(opts) do
    %{
      "type" => "object",
      "properties" =>
        opts[:properties]
        |> Map.merge(auth(opts[:auth]))
        |> Map.merge(%{
          "signing_secret" => %{
            "type" => "string",
            "title" => "Signing secret",
            "writeOnly" => true,
            "minLength" => 16,
            "maxLength" => 512,
            "description" =>
              "Standard Webhooks; a whsec_ value or any string of 16 characters or more"
          },
          "previous_signing_secret" => %{
            "type" => "string",
            "title" => "Previous signing secret",
            "writeOnly" => true,
            "maxLength" => 512,
            "description" => "Signs too while set, to change the secret without a gap"
          },
          "alert_route" => %{
            "type" => "string",
            "title" => opts[:alert_title] || "Webhook path for alerts",
            "maxLength" => 2048
          }
        }),
      "required" => opts[:required] ++ ["signing_secret"]
    }
  end

  @doc false
  def url(title, example),
    do: %{
      "type" => "string",
      "format" => "uri",
      "maxLength" => 2048,
      "title" => title,
      "examples" => [example]
    }

  defp auth(kinds) do
    header = %{
      "header_name" => %{
        "type" => "string",
        "title" => "Auth header name",
        "pattern" => "^[A-Za-z0-9-]{1,64}$",
        "examples" => ["X-Ket-Key"]
      },
      "header_value" => %{
        "type" => "string",
        "title" => "Auth header value",
        "writeOnly" => true,
        "maxLength" => 2048
      }
    }

    basic = %{
      "username" => %{"type" => "string", "title" => "Username", "maxLength" => 256},
      "password" => %{
        "type" => "string",
        "title" => "Password",
        "writeOnly" => true,
        "maxLength" => 1024
      }
    }

    %{}
    |> Map.merge(if(:header in kinds, do: header, else: %{}))
    |> Map.merge(if(:basic in kinds, do: basic, else: %{}))
  end

  # the framework's own headers and the ones an HTTP client owns stay out of reach of a custom one
  @reserved ~w(webhook-id webhook-timestamp webhook-signature traceparent ket-hook ket-env ket-test host
    content-type content-length connection transfer-encoding user-agent)

  @doc false
  def validate(config, credentials) do
    name = String.downcase(config["header_name"] || "")

    cond do
      name in @reserved ->
        {:error, "Ket sends the #{name} header itself; use another auth header name"}

      name == "authorization" and config["username"] not in [nil, ""] ->
        {:error, "use either an Authorization header or a username, not both"}

      String.contains?(credentials["header_value"] || "", ["\r", "\n"]) ->
        {:error, "the auth header value must be one line"}

      true ->
        :ok
    end
  end

  @doc false
  def test(install, probe) do
    if install.config["alert_route"] in [nil, ""] do
      reach(install, probe)
    else
      msg = %{
        title: "Test notification from Ket",
        text: "Sent by integrations.test for #{install.name}.",
        severity: "info",
        url: nil,
        dedup_key: "ket-test-#{install.name}"
      }

      with :ok <- deliver(install, msg, [{"ket-test", "1"}]), do: {:ok, %{sent: true}}
    end
  end

  defp reach(install, probe) do
    base = String.trim_trailing(install.config["base_url"] || install.config["url"], "/")

    egress = [
      timeout: @timeout,
      allow_private: true,
      allow_hosts: Keyword.get(Application.get_env(:ket, ScriptSource, []), :allow_hosts, [])
    ]

    case Ket.Egress.request("GET", base <> probe, [{"accept", "*/*"}], "", egress) do
      {:ok, %{status: s}} when s < 500 -> {:ok, %{reached: true, status: s}}
      {:ok, %{status: s}} -> {:error, "HTTP #{s} from #{base}"}
      {:error, reason} -> {:error, reason(reason)}
    end
  end

  @doc false
  def deliver(install, msg, extra \\ []) do
    ref = install.config["alert_route"]
    route = if to_string(ref) =~ ~r{\Ahttps?://}i, do: %{"url" => ref}, else: %{"path" => ref}

    with true <- ref not in [nil, ""] || {:error, "set a workflow for alerts on the integration"},
         {:ok, %{url: url, headers: auth}} <- ScriptSource.endpoint(install, route, mode: "async") do
      ts = System.os_time(:second)
      id = "msg_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

      body =
        Jason.encode!(%{
          type: "ket.notification",
          timestamp: DateTime.to_iso8601(DateTime.from_unix!(ts)),
          data:
            Map.merge(
              msg[:data] || %{},
              msg
              |> Map.take([:title, :text, :severity, :url, :dedup_key])
              |> Map.put(:action, msg[:action] || :trigger)
              |> Map.new(fn {k, v} -> {to_string(k), v} end)
            )
        })

      signature = ScriptSource.signature(install.credentials, id, to_string(ts), body)

      headers =
        [
          {"content-type", "application/json"},
          {"user-agent", "Ket-Hooks/1"},
          {"webhook-id", id},
          {"webhook-timestamp", to_string(ts)},
          {"webhook-signature", signature}
        ] ++ extra ++ auth

      case ScriptSource.post(url, headers, body, timeout: @timeout) do
        {:ok, %{status: s}} when s in 200..299 -> :ok
        {:ok, %{status: s}} -> {:error, "HTTP #{s}"}
        {:error, r} -> {:error, reason(r)}
      end
    end
  end

  defp reason({:blocked, r}), do: "blocked target (#{r})"
  defp reason(r) when is_atom(r), do: Atom.to_string(r)
  defp reason(_), do: "request failed"
end

defmodule Ket.Integrations.Kinds.ScriptSources.N8n do
  @moduledoc "Kind `n8n`: workflows started through their Webhook node (12 §5.4)."
  alias Ket.Integrations.Kinds.ScriptSources

  use ScriptSources,
    title: "n8n",
    description: "Hooks and alerts run n8n workflows through their Webhook node.",
    docs: "docs/admin/integrations/n8n.md",
    probe: "/healthz",
    auth: [:header, :basic],
    properties: %{"base_url" => ScriptSources.url("n8n URL", "https://n8n.example.com")},
    required: ["base_url"]
end

defmodule Ket.Integrations.Kinds.ScriptSources.NodeRed do
  @moduledoc "Kind `node_red`: flows started through their HTTP In node (12 §5.4)."
  alias Ket.Integrations.Kinds.ScriptSources

  use ScriptSources,
    title: "Node-RED",
    description: "Hooks and alerts run Node-RED flows through their HTTP In node.",
    docs: "docs/admin/integrations/node-red.md",
    probe: "/",
    auth: [:basic],
    properties: %{
      "base_url" => ScriptSources.url("Node-RED URL", "https://nodered.example.com"),
      "http_node_root" => %{
        "type" => "string",
        "title" => "HTTP node root",
        "default" => "/",
        "maxLength" => 256,
        "pattern" => "^/[A-Za-z0-9/_.-]*$",
        "description" => "httpNodeRoot in settings.js"
      }
    },
    required: ["base_url"]
end

defmodule Ket.Integrations.Kinds.ScriptSources.Activepieces do
  @moduledoc "Kind `activepieces`: flows started through their Catch Webhook trigger (12 §5.4)."
  alias Ket.Integrations.Kinds.ScriptSources

  use ScriptSources,
    title: "Activepieces",
    description: "Hooks and alerts run Activepieces flows through their Catch Webhook trigger.",
    docs: "docs/admin/integrations/activepieces.md",
    probe: "/api/v1/flags",
    auth: [:header],
    alert_title: "Catch Webhook URL for alerts",
    properties: %{
      "base_url" => ScriptSources.url("Activepieces URL", "https://cloud.activepieces.com")
    },
    required: ["base_url"]
end

defmodule Ket.Integrations.Kinds.ScriptSources.Windmill do
  @moduledoc "Kind `windmill`: scripts, flows and HTTP routes of a Windmill workspace (12 §5.4)."
  alias Ket.Integrations.Kinds.ScriptSources

  use ScriptSources,
    title: "Windmill",
    description: "Hooks and alerts run Windmill scripts, flows or HTTP routes.",
    docs: "docs/admin/integrations/windmill.md",
    probe: "/api/version",
    auth: [],
    alert_title: "Script path for alerts",
    properties: %{
      "base_url" => ScriptSources.url("Windmill URL", "https://app.windmill.dev"),
      "workspace" => %{
        "type" => "string",
        "title" => "Workspace ID",
        "pattern" => "^[A-Za-z0-9_-]{1,64}$"
      },
      "token" => %{
        "type" => "string",
        "title" => "Token",
        "writeOnly" => true,
        "maxLength" => 512
      }
    },
    required: ["base_url", "workspace", "token"]
end

defmodule Ket.Integrations.Kinds.ScriptSources.Workflow do
  @moduledoc "Kind `workflow`: any HTTPS endpoint that verifies Standard Webhooks (12 §5.4)."
  alias Ket.Integrations.Kinds.ScriptSources

  use ScriptSources,
    title: "HTTP workflow",
    description: "Hooks and alerts call any HTTPS endpoint with a signed request.",
    docs: "docs/admin/integrations/http-workflow.md",
    probe: "",
    auth: [:header, :basic],
    alert_title: "URL for alerts",
    properties: %{"url" => ScriptSources.url("URL", "https://hooks.example.com/ket")},
    required: ["url"]

  defoverridable validate: 2

  @impl true
  def validate(config, credentials) do
    allowed =
      Keyword.get(Application.get_env(:ket, Ket.Integrations.ScriptSource, []), :allow_hosts, [])

    case URI.new(config["url"] || "https://unset") do
      {:ok, %URI{scheme: "https"}} -> ScriptSources.validate(config, credentials)
      {:ok, %URI{host: h}} when h != nil -> if(h in allowed, do: :ok, else: https())
      _ -> https()
    end
  end

  defp https, do: {:error, "the URL must start with https://"}
end
