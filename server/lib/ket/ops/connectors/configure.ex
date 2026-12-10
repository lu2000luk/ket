defmodule Ket.Ops.Connectors.Configure do
  @moduledoc "Op `connectors.configure` (03 §12.1, §12.3, §12.4, §18): a connector's target in one environment."

  alias Ket.Ops.Connectors.{Connector, EnvConfig}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsConfigureInput",
      type: :object,
      properties:
        Connector.env_property()
        |> Map.merge(Connector.id_property())
        |> Map.merge(%{
          url: %Schema{
            type: :string,
            maxLength: 2048,
            description:
              "postgres://, mysql:// or mariadb://, redis[s]://, mongodb://, clickhouse[s]://, sqlite libsql:// or https:// (?authToken=) or file:/path, http(s):// base URL (also prometheus, loki, tempo; ?tenant= sets X-Scope-OrgID); split into settings and credentials (explicit fields win)"
          },
          settings: %Schema{
            type: :object,
            additionalProperties: true,
            description:
              "replaces the stored settings: host, port, database, tls {mode: disable|require|verify_full, ca_pem}; postgres search_path, application_name; mysql flavor (mysql|mariadb); mongodb auth_source; sqlite url or path; http base_url, headers, health_path; prometheus, loki, tempo the same plus tenant"
          },
          credentials: %Schema{
            type: :object,
            additionalProperties: %Schema{
              oneOf: [
                %Schema{type: :string, maxLength: 4096},
                %Schema{
                  type: :object,
                  additionalProperties: %Schema{type: :string, maxLength: 8192}
                }
              ]
            },
            description:
              "username, password; sqlite auth_token; http headers (object), bearer_token; write-only, kept when left out"
          },
          mode: %Schema{
            type: :string,
            enum: ["read_only", "read_write"],
            description: "default read_only; write grants work only on read_write"
          },
          private_network: %Schema{
            type: :boolean,
            description: "allow private address ranges (default true, OD-29)"
          },
          pool_size: %Schema{type: :integer, minimum: 1, maximum: 10},
          max_concurrency: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 1000,
            description: "calls in flight per node before connector_busy (default 20)"
          },
          statement_timeout_ms: %Schema{type: :integer, minimum: 10, maximum: 60_000},
          enabled: %Schema{
            type: :boolean,
            description: "false disables the connector in this environment"
          }
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "connectors.configure",
    summary: "Configure an app-DB connector in an environment",
    description: """
    Sets where a connector points in one environment (upsert): settings (host, port, database, tls; sqlite url
    or path; http base_url and headers), write-only credentials (kept when omitted: username, password,
    auth_token, http headers / bearer_token) or a connection url, mode read_only (default) or read_write, private_network
    (default true), pool_size 1-10 (default 3), max_concurrency (default 20), statement_timeout_ms (default 2000)
    and enabled. The host must pass the egress guard: loopback, link-local and metadata addresses are refused;
    private ranges only with private_network. Every change resets the status to untested and starts new pools;
    run connectors.test to check it. Use a dedicated read-only database user. Credentials holding secret refs
    (https://ket-secret.invalid/NAME) need secrets:reveal and a human caller (not agent or MCP).
    """,
    permission: "connectors:write",
    scope: :environment,
    input: Input,
    output: EnvConfig,
    http: {:put, "/api/v1/environments/:env_id/connectors/:id/config"},
    risk: :write,
    confirm: :production,
    toolset: :connectors,
    undo: {:inverse, "connectors.unconfigure"},
    sensitive_inputs: [:credentials, :url],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "main",
          settings: %{"host" => "db.internal", "port" => 5432, "database" => "app"},
          credentials: %{"username" => "ket_reader", "password" => "s3cret"}
        },
        output: EnvConfig.example(),
        note: "read-only Postgres on the private network"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.drop([:env_id, :id])

    # a secret ref sends the secret's plaintext to the configured host: only for who may reveal it (never agent/MCP)
    refs? =
      not Ket.Actor.model?(actor) and Ket.Authz.can?(actor, "secrets:reveal", opts[:target])

    with {:ok, _c, e, old} <-
           Ket.Connectors.configure(opts[:target], input.id, attrs, actor, secret_refs: refs?) do
      keys = Map.keys(Map.drop(attrs, [:credentials, :url])) ++ [:version, :fingerprint]
      changes = Connector.changes(old, e, keys)

      changes =
        if Map.has_key?(attrs, :credentials) or Map.has_key?(attrs, :url),
          do: Map.put(changes, :credentials, ["[redacted]", "[redacted]"]),
          else: changes

      {:ok, EnvConfig.render(e), changes}
    end
  end
end
