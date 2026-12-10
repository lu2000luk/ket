defmodule Ket.Ops.Railway.Schemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  @str %Schema{type: :string}
  @nstr %Schema{type: :string, nullable: true}
  @nint %Schema{type: :integer, nullable: true}

  @doc false
  def rate_limit,
    do: %Schema{
      type: :object,
      nullable: true,
      description:
        "the token's hourly API budget from Railway's rate-limit headers (null until a call answered)",
      properties: %{
        limit: @nint,
        remaining: @nint,
        reset_at: %Schema{type: :string, format: :"date-time", nullable: true},
        paused_until: %Schema{
          type: :string,
          format: :"date-time",
          nullable: true,
          description: "after a 429, every call waits until then"
        },
        throttled: %Schema{type: :boolean}
      }
    }

  @doc false
  def check,
    do: %Schema{
      type: :object,
      properties: %{
        kind: %Schema{type: :string, enum: ["project", "workspace", "account"]},
        project_id: @nstr,
        environment_id: @nstr,
        project_name: @nstr,
        workspaces: %Schema{
          type: :array,
          items: %Schema{type: :object, properties: %{id: @str, name: @nstr}}
        },
        projects_visible: %Schema{type: :integer},
        can: %Schema{
          type: :object,
          description:
            "one probe query each: what the token can read (scale: it can read Ket's service instance)",
          properties: %{
            metrics: %Schema{type: :boolean},
            http_logs: %Schema{type: :boolean},
            traces: %Schema{type: :boolean},
            deployments: %Schema{type: :boolean},
            scale: %Schema{type: :boolean},
            usage: %Schema{type: :boolean}
          }
        },
        guidance: %Schema{type: :string, description: "what this token kind reaches"},
        rate_limit: rate_limit()
      }
    }

  @doc false
  def connection,
    do: %Schema{
      type: :object,
      nullable: true,
      description:
        "the instance connection (the `railway` integration install Ket uses for its own service)",
      properties: %{
        id: @str,
        name: @str,
        org_id: @str,
        status: %Schema{type: :string, enum: ["unknown", "ok", "degraded", "failing", "disabled"]},
        token_set: %Schema{type: :boolean},
        token_kind: @nstr,
        project_id: @nstr,
        environment_id: @nstr,
        services: %Schema{type: :array, items: @str, description: "tracked Railway service ids"},
        edge_sync: %Schema{type: :string, enum: ["off", "kept", "errors", "all"]},
        last_check_at: %Schema{type: :string, format: :"date-time", nullable: true},
        last_error: @nstr,
        rate_limit: rate_limit()
      }
    }

  @doc false
  def check_example,
    do: %{
      kind: "project",
      project_id: "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10",
      environment_id: "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71",
      project_name: "shop",
      workspaces: [%{id: "f0a1b2c3-d4e5-4f60-8a9b-0c1d2e3f4a5b", name: nil}],
      projects_visible: 1,
      can: %{
        metrics: true,
        http_logs: true,
        traces: true,
        deployments: true,
        scale: true,
        usage: false
      },
      guidance:
        "Reaches one environment of one project: Ket's own service and the other services of that environment, " <>
          "with scaling. The least privilege Ket needs.",
      rate_limit: %{limit: 1000, remaining: 992, reset_at: "2026-12-09T11:00:00Z"}
    }

  @doc false
  def connection_example,
    do: %{
      id: "int_01jfx2q8e4b0c6d9a7f3k5m1n2",
      name: "railway",
      org_id: "org_01h455vb4pex5vsknk084sn02q",
      status: "ok",
      token_set: true,
      token_kind: "project",
      project_id: "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10",
      environment_id: "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71",
      services: ["5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6"],
      edge_sync: "errors",
      last_check_at: "2026-12-09T10:05:00Z",
      last_error: nil,
      rate_limit: %{
        limit: 1000,
        remaining: 940,
        reset_at: "2026-12-09T11:00:00Z",
        paused_until: nil,
        throttled: false
      }
    }
end

defmodule Ket.Ops.Railway.Status do
  @moduledoc "Op `railway.status` (27 §4): Railway detection, boot adaptations, cluster strategy, connection, preflight."
  alias Ket.Ops.Admin.Input
  alias Ket.Ops.Railway.Schemas

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.Schemas
    alias OpenApiSpex.Schema

    @nstr %Schema{type: :string, nullable: true}
    @nint %Schema{type: :integer, nullable: true}

    OpenApiSpex.schema(%{
      title: "RailwayStatusOutput",
      type: :object,
      properties: %{
        detected: %Schema{
          type: :boolean,
          description: "this node runs on Railway (RAILWAY_* variables)"
        },
        mode: %Schema{type: :string, enum: ["auto", "off"], description: "KET_RAILWAY"},
        railway: %Schema{
          type: :object,
          nullable: true,
          description: "what the RAILWAY_* variables say (null off Railway)",
          properties: %{
            project_id: @nstr,
            project_name: @nstr,
            environment_id: @nstr,
            environment_name: @nstr,
            service_id: @nstr,
            service_name: @nstr,
            replica_id: @nstr,
            region: @nstr,
            deployment_id: @nstr,
            private_domain: @nstr,
            public_domain: @nstr,
            volume_name: @nstr,
            volume_mount_path: @nstr,
            draining_seconds: @nint,
            overlap_seconds: @nint,
            healthcheck_timeout_s: @nint,
            tracing: %Schema{
              type: :boolean,
              description: "Railway tracing injects its OTLP receiver"
            },
            git: %Schema{
              type: :object,
              nullable: true,
              description:
                "GitHub-triggered deploys: commit_sha, branch, repo_owner, repo_name, author",
              additionalProperties: %Schema{type: :string}
            }
          }
        },
        adaptations: %Schema{
          type: :array,
          description: "what Ket changed at boot because it runs on Railway",
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{
                type: :string,
                enum: [
                  "http_port",
                  "telemetry_otlp",
                  "bind",
                  "trusted_proxies",
                  "public_health",
                  "cluster_strategy"
                ]
              },
              detail: %Schema{type: :string}
            }
          }
        },
        strategy: %Schema{
          type: :object,
          properties: %{
            effective: %Schema{
              type: :string,
              description: "railway, none or the configured strategy"
            },
            configured: %Schema{
              type: :string,
              nullable: true,
              description: "KET_CLUSTER_STRATEGY"
            },
            reason: %Schema{
              type: :string,
              nullable: true,
              description: "why replicas cannot cluster"
            },
            node: %Schema{type: :string},
            peers: %Schema{type: :array, items: %Schema{type: :string}}
          }
        },
        connection: Schemas.connection(),
        bootstrap_token: %Schema{type: :boolean, description: "KET_RAILWAY_TOKEN is set"},
        token_page_url: %Schema{
          type: :string,
          nullable: true,
          description: "where to create a project token"
        },
        preflight: %Schema{
          type: :array,
          description: "what stops or risks running more than one replica",
          items: %Schema{
            type: :object,
            properties: %{
              check: %Schema{type: :string},
              level: %Schema{type: :string, enum: ["refuse", "warn"]},
              message: %Schema{type: :string}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "railway.status",
    summary: "Railway detection, adaptations, cluster and connection",
    description: """
    Whether this Ket runs on Railway and what follows: the RAILWAY_* facts (project, environment, service, replica,
    region, deployment, domains, volume, tracing, git), the boot adaptations Ket made (PORT, the :: bind, the
    railway proxy preset, the public health paths, Ket's own traces to Railway's receiver, the cluster strategy),
    the effective cluster strategy with this node and its peers, the instance connection (token kind, project and
    environment, tracked services, health, the token's API budget), whether KET_RAILWAY_TOKEN is set, where to
    create a project token, and the preflight for running more than one replica (refusals: local SQLite, DuckDB,
    file:// storage, a volume; warnings: short draining, WAL on ephemeral disk). Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          detected: true,
          mode: "auto",
          railway: %{
            project_id: "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10",
            project_name: "shop",
            environment_id: "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71",
            environment_name: "production",
            service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
            service_name: "ket",
            replica_id: "0f1e2d3c-4b5a-4968-8776-655443322110",
            region: "europe-west4-drams3a",
            deployment_id: "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d",
            private_domain: "ket.railway.internal",
            public_domain: "ket-production.up.railway.app",
            volume_name: nil,
            volume_mount_path: nil,
            draining_seconds: 30,
            overlap_seconds: 20,
            healthcheck_timeout_s: 300,
            tracing: false,
            git: nil
          },
          adaptations: [
            %{key: "http_port", detail: "the public listener uses PORT 8080"},
            %{key: "bind", detail: "the public listener binds :: (IPv4 and IPv6)"},
            %{key: "trusted_proxies", detail: "the railway proxy preset is trusted"},
            %{
              key: "public_health",
              detail: "/_health/live and /_health/ready answer on the public port"
            },
            %{
              key: "cluster_strategy",
              detail: "railway: replicas cluster over private networking"
            }
          ],
          strategy: %{
            effective: "railway",
            configured: nil,
            reason: nil,
            node: "ket@fd12:3456::2",
            peers: []
          },
          connection: Schemas.connection_example(),
          bootstrap_token: false,
          token_page_url:
            "https://railway.com/project/8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10/settings/tokens",
          preflight: [
            %{
              check: "wal",
              level: "warn",
              message:
                "The WAL is on ephemeral disk: events not yet flushed are lost when a replica is killed"
            }
          ]
        },
        note: "one replica in Europe, connected with a project token"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, Ket.Railway.status()}
end

defmodule Ket.Ops.Railway.TokenCheck do
  @moduledoc "Op `railway.token_check` (27 §5.2 step 3): the kind of a Railway token, its reach and what it can read."
  alias Ket.Ops.Railway.Schemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayTokenCheckInput",
      type: :object,
      properties: %{
        org_id: %Schema{
          type: :string,
          description: "Org id (`org_...`) the call is audited under"
        },
        token: %Schema{
          type: :string,
          minLength: 8,
          maxLength: 512,
          description: "a Railway API token; never echoed"
        },
        project_id: %Schema{
          type: :string,
          maxLength: 64,
          description: "the Railway project the token must reach (default: the one Ket runs in)"
        },
        environment_id: %Schema{
          type: :string,
          maxLength: 64,
          description: "the Railway environment it must reach (default: the one Ket runs in)"
        }
      },
      required: [:org_id, :token],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.Schemas

    OpenApiSpex.schema(Map.put(Schemas.check(), :title, "RailwayTokenCheckOutput"))
  end

  use Ket.Op,
    name: "railway.token_check",
    summary: "Check a Railway API token: kind, reach, permissions",
    description: """
    Tries a Railway token as a project token, then as a workspace or account token, and answers its kind, the
    project and environment it reaches, its workspaces, how many projects it sees, one probe per capability (can:
    metrics, http_logs, traces, deployments, scale, usage), a line of guidance on what that kind reaches, and the
    token's hourly API budget. A project token of another project or environment than the one Ket runs in (or the
    given project_id / environment_id), and a workspace or account token that cannot see it, are refused; a revoked
    or mistyped token is invalid_input with reason token_rejected. Stores nothing; the token is never echoed.
    Recommend a project token: the least privilege. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/token-check"},
    risk: :read,
    exposure: [:rest, :mcp],
    sensitive_inputs: [:token],
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          token: "3f0c9e2a-6b1d-4e7f-a8c9-0d1e2f3a4b5c"
        },
        output: Schemas.check_example(),
        note: "a project token of Ket's own environment"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    Ket.Railway.token_check(input.token,
      project_id: Map.get(input, :project_id),
      environment_id: Map.get(input, :environment_id)
    )
  end
end

defmodule Ket.Ops.Railway.Connect do
  @moduledoc "Op `railway.connect` (27 §5.2 step 5): stores a checked token as the instance's Railway connection."
  alias Ket.Ops.Railway.Schemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayConnectInput",
      type: :object,
      properties: %{
        org_id: %Schema{
          type: :string,
          description: "Org id (`org_...`) the connection is installed in"
        },
        token: %Schema{
          type: :string,
          minLength: 8,
          maxLength: 512,
          description: "a Railway API token"
        },
        name: %Schema{type: :string, maxLength: 63, description: "install name (default railway)"},
        env_id: %Schema{
          type: :string,
          description: "the Ket env (`env_...`) that receives Ket's own Railway metrics"
        },
        services: %Schema{
          type: :array,
          maxItems: 49,
          items: %Schema{type: :string, maxLength: 64},
          description: "more Railway service ids to track besides Ket's own"
        },
        service_envs: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "Railway service id → Ket env id receiving its metrics"
        },
        edge_sync: %Schema{
          type: :string,
          enum: ["off", "kept", "errors", "all"],
          description:
            "which Railway HTTP logs to fetch for request traces (default errors: kept plus edge-only 5xx)"
        }
      },
      required: [:org_id, :token],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.Schemas

    OpenApiSpex.schema(%{
      title: "RailwayConnectOutput",
      type: :object,
      properties: %{connection: Schemas.connection(), check: Schemas.check()}
    })
  end

  use Ket.Op,
    name: "railway.connect",
    summary: "Connect Ket to Railway with an API token",
    description: """
    Checks a Railway token like railway.token_check, then stores it in the vault as the instance's Railway connection
    (a railway integration install in this org, named railway unless name is given): the token kind, project and
    environment it was checked against, tracked services (Ket's own always, plus services), the Ket env receiving
    the metrics (env_id, service_envs) and the edge sync mode (default errors). When the connection exists, its token
    is replaced (rotation): the new token, of any kind, must reach the same project and environment; tracked services
    and settings stay. Refused tokens are invalid_input. Needs instance admin; audited without the token.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/connect"},
    risk: :write,
    exposure: [:rest],
    toolset: :projects,
    sensitive_inputs: [:token],
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          token: "3f0c9e2a-6b1d-4e7f-a8c9-0d1e2f3a4b5c",
          env_id: "env_01h455vb4pex5vsknk084sn02r"
        },
        output: %{connection: Schemas.connection_example(), check: Schemas.check_example()},
        note: "the first connection from the Railway banner"
      }
    ]

  # the HTTP checks run before (outside) the Op's transaction
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, check} <- check(input), do: {:ok, Keyword.put(opts, :railway_check, check)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, check} <- checked(input, opts),
         {:ok, install, changes} <-
           Ket.Railway.connect(opts[:target], attrs(input), check, actor.id) do
      {:ok, %{connection: connection(install), check: check}, changes}
    end
  end

  defp checked(input, opts) do
    case opts[:railway_check] do
      nil -> check(input)
      check -> {:ok, check}
    end
  end

  defp check(input), do: Ket.Railway.token_check(input.token)

  defp attrs(input),
    do: %{
      token: input.token,
      name: Map.get(input, :name),
      env_id: Map.get(input, :env_id),
      services: Map.get(input, :services),
      service_envs: Map.get(input, :service_envs),
      edge_sync: Map.get(input, :edge_sync)
    }

  defp connection(install), do: Ket.Railway.connection_view(install)
end
