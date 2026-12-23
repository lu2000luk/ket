defmodule Ket.Ops.Admin.Input do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AdminInput",
    type: :object,
    properties: %{
      org_id: %Schema{type: :string, description: "Org id (`org_...`) the call is audited under"}
    },
    required: [:org_id],
    additionalProperties: false
  })
end

defmodule Ket.Ops.Admin.Health do
  @moduledoc "Op `admin.health` (08 §2.5 `/admin`, `/admin/health`, §9.4): this node, the cluster, readiness, queues."
  import Ecto.Query, only: [from: 2]

  alias Ket.Ops.Admin.Input
  alias OpenApiSpex.Schema

  @states ~w(available scheduled executing retryable discarded)a

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdminHealthOutput",
      type: :object,
      properties: %{
        node: %Schema{
          type: :object,
          properties: %{
            name: %Schema{type: :string},
            version: %Schema{type: :string, description: "Ket version"},
            otp_release: %Schema{type: :string},
            elixir: %Schema{type: :string},
            roles: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description: "KET_ROLES of this node"
            },
            failed_roles: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description: "roles the keeper gave up on (the node reports not live)"
            },
            uptime_s: %Schema{type: :integer},
            memory_bytes: %Schema{type: :integer},
            processes: %Schema{type: :integer},
            schedulers: %Schema{type: :integer},
            admin_port: %Schema{
              type: :integer,
              description:
                "internal port with /_health/live, /_health/ready, /metrics (never public)"
            }
          }
        },
        cluster: %Schema{
          type: :object,
          properties: %{
            nodes: %Schema{type: :array, items: %Schema{type: :string}},
            roles: %Schema{
              type: :object,
              additionalProperties: %Schema{type: :array, items: %Schema{type: :string}},
              description: "role => the nodes running it"
            }
          }
        },
        ready: %Schema{type: :boolean},
        checks: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string, enum: ["ok", "down"]}
        },
        details: %Schema{
          type: :object,
          additionalProperties: true,
          description: "reasons of down checks"
        },
        queues: %Schema{
          type: :array,
          description: "background job counts per queue and state",
          items: %Schema{
            type: :object,
            properties: %{
              queue: %Schema{type: :string},
              available: %Schema{type: :integer},
              scheduled: %Schema{type: :integer},
              executing: %Schema{type: :integer},
              retryable: %Schema{type: :integer},
              discarded: %Schema{type: :integer}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "admin.health",
    summary: "Instance health: node, cluster, readiness, job queues",
    description: """
    Instance admin view of the node answering: version, roles, failed roles, uptime, memory; the cluster's nodes
    and which node runs each role; the readiness checks (app DB, ClickHouse, WAL, batchers, ...) with reasons for
    the down ones; and background job counts per queue and state. Prometheus metrics and the raw health probes are
    on the internal admin port (`admin_port`). Needs instance admin (org owner or admin).
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/health"},
    maintenance_ok: true,
    risk: :read,
    exposure: [:rest],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          node: %{
            name: "ket@10.0.0.4",
            version: "0.1.0",
            otp_release: "29",
            elixir: "1.20.5",
            roles: ["edge", "api", "jobs"],
            failed_roles: [],
            uptime_s: 86_400,
            memory_bytes: 268_435_456,
            processes: 4200,
            schedulers: 4,
            admin_port: 9090
          },
          cluster: %{nodes: ["ket@10.0.0.4"], roles: %{"api" => ["ket@10.0.0.4"]}},
          ready: true,
          checks: %{"app_db" => "ok", "clickhouse" => "ok"},
          details: %{},
          queues: [
            %{
              queue: "default",
              available: 0,
              scheduled: 2,
              executing: 1,
              retryable: 0,
              discarded: 0
            }
          ]
        },
        note: "a healthy single node"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    boot = Application.get_env(:ket, :boot, [])
    roles = boot[:roles] || Ket.Config.roles()
    # tests pass `checks:` (the real ones probe ClickHouse and the WAL)
    {ready?, checks, details} =
      Ket.Health.report(Keyword.get_lazy(opts, :checks, &Ket.Health.checks/0))

    {uptime_ms, _} = :erlang.statistics(:wall_clock)

    {:ok,
     %{
       node: %{
         name: to_string(node()),
         version: to_string(Application.spec(:ket, :vsn)),
         otp_release: to_string(:erlang.system_info(:otp_release)),
         elixir: System.version(),
         roles: Enum.map(roles, &to_string/1),
         failed_roles: Enum.map(Ket.Roles.failed(), &to_string/1),
         uptime_s: div(uptime_ms, 1000),
         memory_bytes: :erlang.memory(:total),
         processes: :erlang.system_info(:process_count),
         schedulers: :erlang.system_info(:schedulers_online),
         admin_port: boot[:admin_port] || 9090
       },
       cluster: %{
         nodes: Enum.map([node() | Node.list()], &to_string/1),
         roles:
           Map.new(Ket.Config.roles(), fn r ->
             {to_string(r), Enum.map(Ket.Cluster.members(r), &to_string/1)}
           end)
       },
       ready: ready?,
       checks: Map.new(checks, fn {k, v} -> {to_string(k), to_string(v)} end),
       details: details,
       queues: queues()
     }}
  end

  defp queues do
    zero = Map.new(@states, &{&1, 0})
    states = Enum.map(@states, &to_string/1)

    from(j in "oban_jobs",
      where: j.state in ^states,
      group_by: [j.queue, j.state],
      select: {j.queue, j.state, count(j.id)}
    )
    |> Ket.Repo.all()
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.sort()
    |> Enum.map(fn {q, rows} ->
      counts =
        for {_, s, n} <- rows,
            a = Enum.find(@states, &(to_string(&1) == s)),
            into: %{},
            do: {a, n}

      zero |> Map.merge(counts) |> Map.put(:queue, q)
    end)
  rescue
    # the app DB may be away: health still answers
    _ -> []
  end
end

defmodule Ket.Ops.Admin.Config do
  @moduledoc "Op `admin.config` (01 §10.4, 08 §5.3): the boot config with secrets redacted."
  alias Ket.Ops.Admin.Input
  alias OpenApiSpex.Schema

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdminConfigOutput",
      type: :object,
      properties: %{
        config: %Schema{
          type: :object,
          additionalProperties: true,
          description: "boot config key => value; secrets and URL credentials are [REDACTED]"
        },
        env_vars: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description:
            "the KET_* variables the config reads (set by env var: locked, read-only here)"
        }
      }
    })
  end

  use Ket.Op,
    name: "admin.config",
    summary: "The instance's boot config, secrets redacted",
    description: """
    The configuration this node booted with (from KET_* environment variables and defaults) with every secret and
    URL credential replaced by [REDACTED], plus the list of KET_* variables it reads. Read-only: these settings are
    locked by the environment. The same dump the admin port serves at /_admin/config. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/config"},
    risk: :read,
    audit_read: true,
    exposure: [:rest],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          config: %{
            "http_port" => 8080,
            "admin_port" => 9090,
            "app_db_url" => "postgres://ket:[REDACTED]@db/ket"
          },
          env_vars: ["KET_HTTP_PORT", "KET_ADMIN_PORT", "KET_APP_DB_URL"]
        },
        note: "a few keys"
      }
    ]

  @impl true
  def run(_actor, _input, _opts) do
    config =
      Application.get_env(:ket, :boot, [])
      |> Ket.Config.redact()
      |> Map.new(fn {k, v} -> {to_string(k), json_safe(v)} end)

    {:ok, %{config: config, env_vars: Ket.Config.env_vars()}}
  end

  defp json_safe(v) when is_tuple(v) or is_pid(v) or is_function(v) or is_reference(v),
    do: inspect(v)

  defp json_safe(v) when is_list(v), do: Enum.map(v, &json_safe/1)
  defp json_safe(%{__struct__: _} = v), do: inspect(v)

  defp json_safe(v) when is_map(v),
    do: Map.new(v, fn {k, x} -> {to_string(k), json_safe(x)} end)

  defp json_safe(v), do: v
end

defmodule Ket.Ops.Admin.AnalyticsInfo do
  @moduledoc """
  Op `instance.analytics_info` (11 §13): the analytics backend, its version and database, its capabilities (§3.3),
  the dialects the SQL editor offers and the write freeze state.
  """
  alias Ket.Analytics.Capabilities
  alias Ket.Ops.Admin.Input
  alias OpenApiSpex.Schema

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InstanceAnalyticsInfoOutput",
      type: :object,
      properties: %{
        backend: %Schema{
          type: :string,
          description: "KET_ANALYTICS_DB: clickhouse, duckdb or doris"
        },
        backends: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "the backends this build supports"
        },
        version: %Schema{
          type: :string,
          nullable: true,
          description: "the backend server's version (null when unreachable)"
        },
        database: %Schema{type: :string, nullable: true},
        configured: %Schema{type: :boolean, description: "the boot config names a database"},
        running: %Schema{type: :boolean, description: "this node runs the backend's pools"},
        reachable: %Schema{type: :boolean, description: "the read pool answered a ping"},
        dialects: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "what the SQL editor accepts: ketql and the backend's raw dialect"
        },
        capabilities: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "what the backend supports: cluster, native_ttl, insert_dedup, rollups, ..."
        },
        freeze: %Schema{
          type: :object,
          properties: %{
            available: %Schema{
              type: :boolean,
              description: "analytics.freeze exists on this build"
            },
            frozen: %Schema{type: :boolean},
            since: %Schema{type: :string, format: :"date-time", nullable: true},
            by: %Schema{type: :string, nullable: true}
          }
        },
        janitor: %Schema{
          type: :object,
          nullable: true,
          description: "TTL deletes for backends without native TTL: {last_run_at, deleted}",
          additionalProperties: true
        },
        backup: %Schema{
          type: :object,
          nullable: true,
          description: "the last backup run: {last_run_at, status}",
          additionalProperties: true
        }
      }
    })
  end

  use Ket.Op,
    name: "instance.analytics_info",
    summary: "The analytics backend: kind, version, capabilities, freeze",
    description: """
    The analytics database this instance runs on (KET_ANALYTICS_DB: clickhouse, duckdb or doris), the server's
    version, the database name, whether this node runs and reaches it, the capability flags code branches on
    (cluster, native TTL, insert dedup, rollups, update and delete kinds, export sinks, sampling, async queries), the
    SQL dialects the editor accepts (ketql plus the backend's raw dialect) and the analytics write freeze state used
    while `ket migrate` copies the data. janitor and backup are null until a run exists. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/instance/analytics"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          backend: "clickhouse",
          backends: ["clickhouse"],
          version: "25.8.33.6",
          database: "ket",
          configured: true,
          running: true,
          reachable: true,
          dialects: ["ketql", "clickhouse"],
          capabilities: %{cluster: false, native_ttl: true, rollups: "mv", server_export: ["s3"]},
          freeze: %{available: false, frozen: false, since: nil, by: nil},
          janitor: nil,
          backup: nil
        },
        note: "a single-node ClickHouse install"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    caps = Ket.Analytics.capabilities()
    name = to_string(caps.name || Ket.Analytics.name())
    running? = safe(&Ket.Analytics.running?/0, false)
    # tests pass `ping:`; the real one probes the read pool
    reachable? = running? and Keyword.get_lazy(opts, :ping, &ping/0) == :ok

    {:ok,
     %{
       backend: name,
       backends: Enum.map(Ket.Analytics.names(), &to_string/1),
       version: if(reachable?, do: version(name)),
       database: safe(fn -> Ket.Analytics.database() end, nil),
       configured: safe(fn -> Ket.Analytics.configured?() end, false),
       running: running?,
       reachable: reachable?,
       dialects: ["ketql", name],
       capabilities: caps |> Capabilities.to_map() |> Map.delete(:name),
       # shortcut: no freeze until #200 adds Ket.Analytics.Freeze and the analytics.freeze Ops; it fills this then
       freeze: %{available: false, frozen: false, since: nil, by: nil},
       janitor: nil,
       backup: nil
     }}
  end

  defp ping, do: safe(fn -> Ket.Analytics.ping(:read, 2_000) end, :error)

  # Doris answers `version()` with its MySQL-compat string (5.7.99); its own version is in @@version_comment
  @doc false
  def version_sql("doris"), do: "SELECT @@version_comment"
  def version_sql(_clickhouse_or_duckdb), do: "SELECT version()"

  defp version(name) do
    case safe(fn -> Ket.Analytics.query({version_sql(name), %{}}, conn: :read) end, :error) do
      {:ok, %{rows: [[v | _] | _]}} -> to_string(v)
      _ -> nil
    end
  end

  # health answers even when the backend's pools are away
  defp safe(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end
end
