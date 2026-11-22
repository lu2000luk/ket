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
