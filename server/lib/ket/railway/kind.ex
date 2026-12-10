defmodule Ket.Railway.Kind do
  @moduledoc """
  Kind `railway` (27 §5.1): a Railway API token (vault, write-only) and what it tracks. Capabilities, named for any
  later platform: `platform_metrics` (service and replica metrics, #564), `platform_edge` (edge data on request
  traces, #566–#568), `platform_scale` (replicas and regions, #569–#574), `platform_events` (deploy events, #573),
  `data_source` (RailQL through `integrations.query`, #574: off until `config.railql` is true, a preview API).

  `config`: `token_kind` (`project`, `workspace`, `account`), the Railway `project_id`, `environment_id` and
  `workspace_id` the token was checked against, `services` (tracked Railway service ids; Ket's own is always one),
  `service_envs` (service id → Ket env id receiving its metrics), `service_settings` (service id → the tracked
  service's settings, `Ket.Railway.Services`), `edge_sync`, `edge_spans` and `edge_all_max_per_s` (27 §10.2,
  `Ket.Railway.Edge`), `budget_share` (the
  share of the token's hourly limit background streams may use, 27 §7.3) and `events_rule_id` (the Railway
  notification rule `railway_events.register` created, #573), `railql` (#574) and, for a connection made with Sign in
  with Railway (`Ket.Railway.OAuth`, #574), `oauth: true` with `token_expires_at` (ms) and the `refresh_token`
  credential.

  **Inbound** (#573): an install has an inbound endpoint (scheme `bearer`) for Railway's project webhook;
  `receive/3` hands deliveries to `Ket.Railway.Deploys.receive/2`. The instance's own install is the one
  `railway.connection_id` names (`Ket.Railway.connection/0`); other installs track services of other projects with
  a workspace or account token.

  `test/2` runs the token check; `health/2` makes one cheap call (`projectToken`, `me` or `projects`, by token kind)
  and, at most hourly, compares the schema fingerprint of the operations Ket sends with the live API's
  (`Ket.Railway.GQL`): a drift answers `{:degraded, fields}`, so the install shows `degraded` without failing.
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Railway.{Budget, Client, Deploys, GQL, Queries, RailQL, TokenCheck}

  @fingerprint_every_s 3600

  @impl true
  def meta,
    do: %{
      title: "Railway",
      category: :observability,
      description:
        "Railway service and replica metrics, edge data on request traces, deploy events and scaling Ket's replicas.",
      inbound: [scheme: :bearer]
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "token" => %{
          "type" => "string",
          "title" => "API token",
          "writeOnly" => true,
          "minLength" => 8,
          "maxLength" => 512,
          "description" => "A project token is enough for Ket's own environment"
        },
        "token_kind" => %{
          "type" => "string",
          "title" => "Token kind",
          "enum" => ["project", "workspace", "account"]
        },
        "project_id" => %{"type" => "string", "title" => "Project", "maxLength" => 64},
        "environment_id" => %{"type" => "string", "title" => "Environment", "maxLength" => 64},
        "workspace_id" => %{"type" => "string", "title" => "Workspace", "maxLength" => 64},
        "services" => %{
          "type" => "array",
          "title" => "Tracked services",
          "items" => %{"type" => "string", "maxLength" => 64},
          "maxItems" => 50
        },
        "service_envs" => %{
          "type" => "object",
          "title" => "Environment per service",
          "additionalProperties" => %{"type" => "string", "maxLength" => 64}
        },
        "edge_sync" => %{
          "type" => "string",
          "title" => "Edge sync",
          "enum" => ["off", "kept", "errors", "all"],
          "default" => "errors",
          "description" => "errors: kept requests plus edge-only 5xx"
        },
        "edge_spans" => %{
          "type" => "boolean",
          "title" => "Import edge spans",
          "default" => true,
          "description" => "Railway's edge and service spans of kept traces when tracing is on"
        },
        "edge_all_max_per_s" => %{
          "type" => "integer",
          "title" => "Edge logs per second (all)",
          "minimum" => 1,
          "maximum" => 500,
          "default" => 500
        },
        "service_settings" => %{
          "type" => "object",
          "title" => "Settings per service",
          "description" =>
            "service id → sample_s, http_metrics, volumes, measurements, logs, build_logs, allow_writes, project_id, environment_id (railway_services.update)",
          "additionalProperties" => %{"type" => "object"}
        },
        "events_rule_id" => %{
          "type" => "string",
          "title" => "Deploy events rule",
          "maxLength" => 64,
          "description" => "the Railway notification rule sending deploy events here"
        },
        "refresh_token" => %{
          "type" => "string",
          "title" => "OAuth refresh token",
          "writeOnly" => true,
          "maxLength" => 4096,
          "description" => "Set by Sign in with Railway"
        },
        "oauth" => %{"type" => "boolean", "title" => "Signed in with Railway", "default" => false},
        "token_expires_at" => %{"type" => "integer", "title" => "Token expires (ms)"},
        "railql" => %{
          "type" => "boolean",
          "title" => "RailQL queries",
          "default" => false,
          "description" =>
            "integrations.query runs RailQL in the install's environment (a Railway preview API)"
        },
        "budget_share" => %{
          "type" => "number",
          "title" => "Background API share",
          "minimum" => 0.1,
          "maximum" => 0.9,
          "default" => 0.5
        }
      },
      "required" => ["token"]
    }

  @impl true
  def capabilities,
    do: ~w(platform_metrics platform_edge platform_scale platform_events data_source)

  @doc "The client connection of an install: its token and token kind."
  @spec conn(map()) :: Client.conn()
  def conn(install),
    do: %{token: install.credentials["token"], kind: install.config["token_kind"] || "project"}

  @impl true
  def test(install, _opts) do
    case TokenCheck.run(install.credentials["token"] || "",
           project_id: install.config["project_id"],
           environment_id: install.config["environment_id"]
         ) do
      {:ok, check} -> {:ok, Jason.decode!(Jason.encode!(check))}
      {:error, e} -> {:error, e.message}
    end
  end

  @impl true
  def health(install, _opts) do
    conn = conn(install)
    copts = [class: :background, share: install.config["budget_share"] || 0.5]

    case Client.run(conn, cheap(conn.kind), %{}, copts) do
      {:ok, _, _} -> drift(install, conn, copts)
      {:error, %{details: %{reason: "budget"}}} -> :skip
      {:error, e} -> {:error, e.message}
    end
  end

  @impl true
  def receive(install, %{body: body}, _opts), do: Deploys.receive(install, body)

  @impl true
  def query(install, query, _opts), do: RailQL.run(install, query)

  defp cheap("project"), do: :project_token
  defp cheap("workspace"), do: :projects
  defp cheap(_), do: :me

  # the live fingerprint is fetched at most hourly per install; a drift stays reported until the next comparison
  defp drift(install, conn, copts) do
    if Budget.due?({:fingerprint, install.id}, @fingerprint_every_s),
      do: compare(install, conn, copts)

    case :persistent_term.get({__MODULE__, :drift, install.id}, nil) do
      nil -> :ok
      fields -> {:degraded, "Railway API schema changed: " <> Enum.join(fields, ", ")}
    end
  end

  @doc """
  Compares the schema fingerprint of every operation Ket sends with the live API's; the drifted signatures (at
  most 5), `[]` when equal, or `{:error, e}` when the introspection failed.
  """
  @spec compare(map(), Client.conn(), keyword()) :: [String.t()] | {:error, Ket.Error.t()}
  def compare(install, conn, copts \\ []) do
    queries = Map.values(Queries.all())
    types = GQL.used_types(queries)

    case Client.request(conn, "KetSchemaFingerprint", GQL.fingerprint_query(types), %{}, copts) do
      {:ok, data, _} ->
        live = GQL.from_introspection(Map.values(data))
        drifted = Enum.take(GQL.lines(queries) -- GQL.lines(queries, live), 5)
        key = {__MODULE__, :drift, install.id}

        if drifted == [],
          do: :persistent_term.erase(key),
          else: :persistent_term.put(key, drifted)

        drifted

      {:error, _} = e ->
        e
    end
  end
end
