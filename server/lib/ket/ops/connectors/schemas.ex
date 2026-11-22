defmodule Ket.Ops.Connectors.EnvConfig do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ConnectorEnvConfig",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      settings: %Schema{
        type: :object,
        additionalProperties: true,
        description: "non-secret target: host, port, database, tls {mode, ca_pem}, kind extras"
      },
      mode: %Schema{type: :string, enum: ["read_only", "read_write"]},
      private_network: %Schema{
        type: :boolean,
        description: "private address ranges allowed (default true, OD-29)"
      },
      pool_size: %Schema{type: :integer},
      max_concurrency: %Schema{type: :integer},
      statement_timeout_ms: %Schema{type: :integer},
      status: %Schema{type: :string, enum: ["untested", "ok", "failing", "disabled"]},
      last_tested_at: %Schema{type: :string, format: :"date-time", nullable: true},
      last_latency_ms: %Schema{type: :integer, nullable: true},
      last_error: %Schema{type: :string, nullable: true},
      username: %Schema{type: :string, nullable: true},
      has_credentials: %Schema{type: :boolean},
      fingerprint: %Schema{
        type: :string,
        nullable: true,
        description: "changes when the credentials change; the credentials are never returned"
      },
      version: %Schema{type: :integer, description: "bumps on every change"},
      breaker: %Schema{
        type: :string,
        enum: ["closed", "open", "half_open"],
        description: "this node's circuit breaker"
      },
      updated_by: %Schema{type: :string},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(e) do
    # a config whose key was dropped too early still renders (without its username)
    creds =
      case Ket.Connectors.credentials(e) do
        {:ok, m} -> m
        {:error, _} -> %{}
      end

    %{
      env_id: e.env_id,
      settings: e.settings,
      mode: to_string(e.mode),
      private_network: e.private_network,
      pool_size: e.pool_size,
      max_concurrency: e.max_concurrency,
      statement_timeout_ms: e.statement_timeout_ms,
      status: to_string(e.status),
      last_tested_at: e.last_tested_at,
      last_latency_ms: e.last_latency_ms,
      last_error: e.last_error,
      username: creds["username"],
      has_credentials: e.credentials_enc != nil or creds != %{},
      fingerprint: e.fingerprint,
      version: e.version,
      breaker: Ket.Connectors.breaker(e.connector_id, e.env_id),
      updated_by: e.updated_by,
      updated_at: e.updated_at
    }
  end

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          settings: %{"host" => "db.internal", "port" => 5432, "database" => "app"},
          mode: "read_only",
          private_network: true,
          pool_size: 3,
          max_concurrency: 20,
          statement_timeout_ms: 2000,
          status: "untested",
          last_tested_at: nil,
          last_latency_ms: nil,
          last_error: nil,
          username: "ket_reader",
          has_credentials: true,
          fingerprint: "sha256:3f9a1c0b7d2e4a61",
          version: 1,
          breaker: "closed",
          updated_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          updated_at: "2026-03-01T10:00:00.000000Z"
        },
        extra
      )
end

defmodule Ket.Ops.Connectors.Connector do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Connectors.Connector, as: Cnn
  alias Ket.Ops.Connectors.EnvConfig
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Connector",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`cnn_` id"},
      project_id: %Schema{type: :string},
      name: %Schema{type: :string, description: "the name scripts use: utils.app.db(name)"},
      kind: %Schema{type: :string, enum: Enum.map(Cnn.kinds(), &to_string/1)},
      description: %Schema{type: :string, nullable: true},
      environments: %Schema{
        type: :array,
        items: EnvConfig,
        description: "per-environment configs (get only)"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(c, configs \\ nil) do
    base = %{
      id: c.id,
      project_id: c.project_id,
      name: c.name,
      kind: to_string(c.kind),
      description: c.description,
      created_at: c.inserted_at,
      updated_at: c.updated_at
    }

    if configs,
      do: Map.put(base, :environments, Enum.map(configs, &EnvConfig.render/1)),
      else: base
  end

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "cnn_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "main",
          kind: "postgres",
          description: nil,
          created_at: "2026-03-01T10:00:00.000000Z",
          updated_at: "2026-03-01T10:00:00.000000Z"
        },
        extra
      )

  @doc false
  def project_property,
    do: %{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}}

  @doc false
  def env_property,
    do: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}

  @doc false
  def id_property,
    do: %{id: %Schema{type: :string, description: "`cnn_` id or the connector's name"}}

  @doc false
  def changes(old, new, keys),
    do: for(k <- keys, into: %{}, do: {k, [old && Map.get(old, k), Map.get(new, k)]})
end
