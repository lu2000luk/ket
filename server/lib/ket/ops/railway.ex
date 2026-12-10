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

defmodule Ket.Ops.Railway.MetricsSchemas do
  @moduledoc false
  # shared inputs, views and examples of the #564 Ops (tracked services and the metrics streams, 27 §6–§7)
  alias Ket.Ops.Integrations.Schemas, as: I
  alias Ket.Railway.Mapping
  alias OpenApiSpex.Schema

  @nstr %Schema{type: :string, nullable: true}

  def ids,
    do: %{
      org_id: "org_01h455vb4pex5vsknk084sn02q",
      id: "railway",
      env_id: "env_01h455vb4pex5vsknk084sn02r",
      service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6"
    }

  @doc false
  # the install addressed in the path, plus `props`
  def input(title, props, required \\ []),
    do: %{
      title: title,
      type: :object,
      properties: Map.merge(Map.put(I.scope_properties(), :id, install()), props),
      required: [:org_id, :id | required],
      additionalProperties: false
    }

  def install,
    do: %Schema{
      type: :string,
      description:
        "the railway install (`int_...` or name); railway.status names the instance connection"
    }

  def service_id, do: %Schema{type: :string, maxLength: 64, description: "a Railway service id"}

  def settings,
    do: %{
      env_id: %Schema{
        type: :string,
        description: "the Ket env (`env_...`) that receives the service's metrics"
      },
      sample_s: %Schema{
        type: :integer,
        minimum: 10,
        maximum: 300,
        description: "Railway's sampleRateSeconds for live metrics (default 30)"
      },
      http_metrics: %Schema{
        type: :boolean,
        description:
          "read HTTP request counts and duration quantiles when it has a public domain (default true)"
      },
      volumes: %Schema{
        type: :boolean,
        description: "read its volume and backup usage (default true)"
      },
      logs: %Schema{
        type: :boolean,
        description:
          "import its deploy logs into otel_logs with source railway (default false: log volume)"
      },
      build_logs: %Schema{
        type: :boolean,
        description: "import its build logs too (default false)"
      },
      allow_writes: %Schema{
        type: :boolean,
        description:
          "let Ket scale the service and change its settings and limits (default false; needs integrations:admin)"
      },
      measurements: %Schema{
        type: :array,
        items: %Schema{type: :string, enum: Mapping.measurements()},
        description: "the Railway measurements to store (default all)"
      },
      project_id: %Schema{
        type: :string,
        maxLength: 64,
        description:
          "Railway project of the service when not the install's (workspace or account token)"
      },
      environment_id: %Schema{
        type: :string,
        maxLength: 64,
        description: "Railway environment of the service when not the install's"
      }
    }

  def attrs(input),
    do:
      Map.new(
        [
          :env_id,
          :sample_s,
          :http_metrics,
          :volumes,
          :measurements,
          :logs,
          :build_logs,
          :allow_writes,
          :project_id,
          :environment_id,
          :backfill_days
        ],
        &{&1, Map.get(input, &1)}
      )

  def service,
    do: %Schema{
      type: :object,
      properties: %{
        service_id: %Schema{type: :string},
        name: @nstr,
        tracked: %Schema{type: :boolean},
        own: %Schema{type: :boolean, description: "Ket's own service (always tracked)"},
        env_id: @nstr,
        sample_s: %Schema{type: :integer},
        http_metrics: %Schema{type: :boolean},
        volumes: %Schema{type: :boolean},
        measurements: %Schema{type: :array, items: %Schema{type: :string}},
        logs: %Schema{type: :boolean, description: "deploy logs imported into otel_logs"},
        build_logs: %Schema{type: :boolean, description: "build logs imported too"},
        allow_writes: %Schema{
          type: :boolean,
          description: "Ket may scale it and change its settings and limits"
        },
        project_id: @nstr,
        environment_id: @nstr,
        monitor_id: %Schema{
          type: :string,
          nullable: true,
          description: "the service's KRM monitor (`krm_`)"
        },
        monitor: %Schema{type: :string, nullable: true, description: "its name, rw.<service>"},
        state: @nstr,
        region: @nstr,
        replicas: %Schema{
          type: :integer,
          nullable: true,
          description: "replicas of the latest deployment"
        },
        deployment_status: @nstr,
        per_replica: %Schema{
          type: :boolean,
          nullable: true,
          description:
            "false: Railway answered per deployment only, so only the service sums are stored"
        }
      }
    }

  def service_example(over \\ %{}),
    do:
      Map.merge(
        %{
          service_id: ids().service_id,
          name: "ket",
          tracked: true,
          own: true,
          env_id: ids().env_id,
          sample_s: 30,
          http_metrics: true,
          volumes: true,
          measurements: Mapping.measurements(),
          logs: false,
          build_logs: false,
          allow_writes: false,
          project_id: "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10",
          environment_id: "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71",
          monitor_id: "krm_01h455vb4pex5vsknk084sn02q",
          monitor: "rw.ket",
          state: "online",
          region: "europe-west4-drams3a",
          replicas: 2,
          deployment_status: "SUCCESS",
          per_replica: true
        },
        over
      )

  @doc false
  # allow_writes lets Ket write to a service Ket was only reading (27 §16 idea 8): integrations:admin only
  def writes_allowed(actor, input, opts) do
    if is_nil(Map.get(input, :allow_writes)) or
         Ket.Authz.can?(actor, "integrations:admin", opts[:target]),
       do: :ok,
       else:
         {:error,
          Ket.Error.new(:forbidden, "allow_writes needs integrations:admin", %{
            permission: "integrations:admin"
          })}
  end

  @doc false
  # the railway install of the Op's target
  def install(opts, ref) do
    case Ket.Integrations.get(opts[:target], ref) do
      {:ok, %{kind: "railway"} = i} -> {:ok, i}
      {:ok, _} -> {:error, Ket.Error.new(:invalid_input, "#{ref} is not a railway install")}
      e -> e
    end
  end
end

defmodule Ket.Ops.Railway.ServicesList do
  @moduledoc "Op `railway_services.list` (27 §6.1)."
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Railway.Services

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    OpenApiSpex.schema(S.input("RailwayServicesListInput", Page.input()))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayServicesListOutput",
      type: :object,
      properties: %{
        reachable: %Schema{
          type: :boolean,
          description: "false: Railway did not answer; tracked services only"
        },
        services: %Schema{type: :array, items: S.service()},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "railway_services.list",
    summary: "List the Railway services an install sees and tracks",
    description: """
    Lists the services of the Railway project a railway install's token sees, tracked or not, by name, paged with
    limit/after. Each has its tracking settings (Ket env, sample_s, http_metrics, volumes, measurements), whether it
    is Ket's own service (always tracked), its KRM service monitor (rw.<service>) and state, region, replica count,
    latest deployment status, and per_replica (false: Railway answers per deployment only). Railway metrics are
    KRM metrics: read them with krm_metrics.query or the nodes page. reachable is false when Railway did not
    answer; tracked services are still listed.
    """,
    permission: "monitors:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/railway/services"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "railway"},
        output: %{
          reachable: true,
          services: [
            S.service_example(),
            S.service_example(%{
              service_id: "svc-pg",
              name: "Postgres",
              tracked: false,
              own: false,
              env_id: nil,
              monitor_id: nil,
              monitor: nil,
              state: nil,
              region: nil,
              replicas: nil,
              deployment_status: nil,
              per_replica: nil
            })
          ],
          next: nil
        },
        note: "Ket tracked, Postgres one tick away"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- S.install(opts, input.id),
         {:ok, %{reachable: r, services: rows}} <- Services.list(i),
         {:ok, {rows, next}} <-
           Ket.Repo.Page.list(
             rows,
             &((&1.name || "") <> "\u0001" <> &1.service_id),
             input.limit,
             input.after
           ) do
      {:ok, %{reachable: r, services: rows, next: next}}
    end
  end
end

defmodule Ket.Ops.Railway.ServicesTrack do
  @moduledoc "Op `railway_services.track` (27 §6.1, §7.4)."
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Railway.Services

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      S.input(
        "RailwayServicesTrackInput",
        Map.merge(S.settings(), %{
          service_id: S.service_id(),
          backfill_days: %Schema{
            type: :integer,
            minimum: 0,
            maximum: 30,
            description: "days of Railway's metric history to read back (default 7; 0 = none)"
          }
        }),
        [:service_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    OpenApiSpex.schema(Map.put(S.service(), :title, "RailwayServicesTrackOutput"))
  end

  use Ket.Op,
    name: "railway_services.track",
    summary: "Track a Railway service's metrics",
    description: """
    Tracks a Railway service of a railway install (e.g. the app's Postgres or the customer's app): its CPU, memory,
    network, ephemeral disk, volume, backup and HTTP metrics are stored as KRM metrics under a service monitor
    rw.<service> and one monitor per replica, in env_id (default the install's env, else the first production env).
    Settings: sample_s, http_metrics, volumes, measurements, allow_writes (Ket may scale it and change its settings
    and limits; needs integrations:admin); project_id / environment_id for a service outside the install's project
    (workspace or account token). Reads backfill_days (default 7, at most 30) of history in the
    background. Tracking a tracked service changes its settings. At most 50 per install.
    """,
    permission: "monitors:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/railway/services"},
    risk: :write,
    toolset: :monitors,
    examples: [
      %{
        input: %{
          org_id: S.ids().org_id,
          id: "railway",
          service_id: "svc-pg",
          env_id: S.ids().env_id
        },
        output:
          S.service_example(%{
            service_id: "svc-pg",
            name: "Postgres",
            own: false,
            monitor_id: nil,
            monitor: nil,
            state: nil,
            region: nil,
            replicas: nil,
            deployment_status: nil,
            per_replica: nil
          }),
        note: "track the project's Postgres"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- S.writes_allowed(actor, input, opts),
         {:ok, i} <- S.install(opts, input.id),
         {:ok, i, changes} <-
           Services.track(
             i,
             input.service_id,
             S.attrs(input),
             System.system_time(:millisecond)
           ) do
      {:ok, Services.entry(i, input.service_id, nil, true), changes}
    end
  end
end

defmodule Ket.Ops.Railway.ServicesUpdate do
  @moduledoc "Op `railway_services.update` (27 §6.1)."
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Railway.Services

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S

    OpenApiSpex.schema(
      S.input(
        "RailwayServicesUpdateInput",
        Map.put(S.settings(), :service_id, S.service_id()),
        [:service_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    OpenApiSpex.schema(Map.put(S.service(), :title, "RailwayServicesUpdateOutput"))
  end

  use Ket.Op,
    name: "railway_services.update",
    summary: "Change a tracked Railway service's settings",
    description: """
    Changes how a tracked Railway service is read: env_id (the Ket env receiving its metrics; new points go there,
    stored ones stay), sample_s (Railway's sample rate, 10..300 s), http_metrics, volumes, measurements (the
    Railway measurements stored), logs / build_logs (import its deploy / build logs into otel_logs with source
    railway, read with otel_logs.search), allow_writes (Ket may scale it and change its settings and limits through
    railway_scale.*, railway_settings.apply_recommended, railway_limits.update and autoscale; needs
    integrations:admin), project_id / environment_id. Absent fields keep their value. not_found
    when the service is not tracked (railway_services.track).
    """,
    permission: "monitors:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/orgs/:org_id/integrations/:id/railway/services/:service_id"},
    risk: :write,
    toolset: :monitors,
    examples: [
      %{
        input: %{
          org_id: S.ids().org_id,
          id: "railway",
          service_id: S.ids().service_id,
          sample_s: 60
        },
        output: S.service_example(%{sample_s: 60}),
        note: "sample Ket's own service every minute"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- S.writes_allowed(actor, input, opts),
         {:ok, i} <- S.install(opts, input.id),
         {:ok, i, changes} <- Services.update(i, input.service_id, S.attrs(input)) do
      {:ok, Services.entry(i, input.service_id, nil, true), changes}
    end
  end
end

defmodule Ket.Ops.Railway.ServicesUntrack do
  @moduledoc "Op `railway_services.untrack` (27 §6.1)."
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Railway.Services

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S

    OpenApiSpex.schema(
      S.input("RailwayServicesUntrackInput", %{service_id: S.service_id()}, [:service_id])
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayServicesUntrackOutput",
      type: :object,
      properties: %{service_id: %Schema{type: :string}, tracked: %Schema{type: :boolean}}
    })
  end

  use Ket.Op,
    name: "railway_services.untrack",
    summary: "Stop tracking a Railway service",
    description: """
    Stops reading a Railway service's metrics: its service and replica monitors become retired (hidden on the nodes
    page, deleted after railway.retired_keep days, 30 by default) and a running backfill stops. Stored metrics stay
    until their retention. Ket's own service cannot be untracked while Railway is connected (conflict).
    """,
    permission: "monitors:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/orgs/:org_id/integrations/:id/railway/services/:service_id"},
    risk: :destructive,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "railway", service_id: "svc-pg"},
        output: %{service_id: "svc-pg", tracked: false},
        note: "stop reading Postgres"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- S.install(opts, input.id),
         {:ok, _i, changes} <- Services.untrack(i, input.service_id) do
      {:ok, %{service_id: input.service_id, tracked: false}, changes}
    end
  end
end

defmodule Ket.Ops.Railway.MetricsStreams do
  @moduledoc "Op `railway_metrics.streams` (27 §7.1, §7.3)."
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Railway.Poller

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    OpenApiSpex.schema(S.input("RailwayMetricsStreamsInput", %{}))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    @nstr %Schema{type: :string, nullable: true}
    @ts %Schema{type: :string, format: :"date-time", nullable: true}

    OpenApiSpex.schema(%{
      title: "RailwayMetricsStreamsOutput",
      type: :object,
      properties: %{
        throttled: %Schema{
          type: :boolean,
          description: "the token's API budget stretches some streams beyond their interval"
        },
        budget: %Schema{
          type: :object,
          properties: %{
            limit: %Schema{
              type: :integer,
              nullable: true,
              description: "the token's hourly request limit"
            },
            remaining: %Schema{type: :integer, nullable: true},
            share: %Schema{
              type: :number,
              description: "the part of the limit background streams may use"
            }
          }
        },
        streams: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{
                type: :string,
                enum: [
                  "instances",
                  "ket_metrics",
                  "service_metrics",
                  "volumes",
                  "http",
                  "usage",
                  "logs"
                ]
              },
              priority: %Schema{
                type: :integer,
                description: "1 runs first; the lowest stretches first"
              },
              every_s: %Schema{type: :integer},
              stretch: %Schema{type: :integer, description: "×1..×16 from the budget"},
              effective_s: %Schema{type: :integer},
              calls: %Schema{type: :integer, description: "Railway requests per run"},
              last_run_at: @ts,
              error: @nstr
            }
          }
        },
        services: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              service_id: %Schema{type: :string},
              name: @nstr,
              env_id: @nstr,
              per_replica: %Schema{type: :boolean, nullable: true},
              replicas: %Schema{type: :integer, nullable: true},
              watermark: %Schema{
                type: :string,
                format: :"date-time",
                nullable: true,
                description: "metrics are stored up to here"
              },
              backfill: %Schema{
                type: :object,
                nullable: true,
                properties: %{
                  days: %Schema{type: :integer},
                  from: %Schema{type: :string, format: :"date-time"},
                  to: %Schema{type: :string, format: :"date-time"},
                  done_until: %Schema{type: :string, format: :"date-time"},
                  progress: %Schema{type: :number, description: "0..1"}
                }
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "railway_metrics.streams",
    summary: "Railway metrics polling: streams, budget, backfills",
    description: """
    How a railway install reads Railway: each stream (instances, ket_metrics, service_metrics, volumes, http, usage,
    logs) with
    its priority, interval, the stretch the API budget gives it (throttled when any stream is stretched: the
    background share of the token's hourly limit would be passed), effective interval, requests per run, last run
    and last error; the token's budget; and per tracked service its Ket env, per_replica grouping, replica count,
    the watermark up to which metrics are stored and a running backfill with its progress.
    """,
    permission: "monitors:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/railway/streams"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "railway"},
        output: %{
          throttled: false,
          budget: %{limit: 1000, remaining: 812, share: 0.5},
          streams: [
            %{
              name: "instances",
              priority: 1,
              every_s: 60,
              stretch: 1,
              effective_s: 60,
              calls: 1,
              last_run_at: "2026-12-10T10:04:00Z",
              error: nil
            },
            %{
              name: "ket_metrics",
              priority: 2,
              every_s: 60,
              stretch: 1,
              effective_s: 60,
              calls: 1,
              last_run_at: "2026-12-10T10:04:00Z",
              error: nil
            }
          ],
          services: [
            %{
              service_id: S.ids().service_id,
              name: "ket",
              env_id: S.ids().env_id,
              per_replica: true,
              replicas: 2,
              watermark: "2026-12-10T10:04:00Z",
              backfill: %{
                days: 7,
                from: "2026-12-03T10:00:00Z",
                to: "2026-12-10T10:00:00Z",
                done_until: "2026-12-05T04:00:00Z",
                progress: 0.25
              }
            }
          ]
        },
        note: "a fresh connection filling its first week"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- S.install(opts, input.id), do: {:ok, Poller.view(i)}
  end
end

defmodule Ket.Ops.Railway.MetricsBackfill do
  @moduledoc "Op `railway_metrics.backfill` (27 §7.4)."
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Railway.Poller

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      S.input("RailwayMetricsBackfillInput", %{
        service_id: %Schema{
          type: :string,
          maxLength: 64,
          description: "one tracked service (default: every tracked service)"
        },
        days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 30,
          description: "days back from now (default 7; Railway keeps 30)"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayMetricsBackfillOutput",
      type: :object,
      properties: %{
        services: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "service ids queued"
        },
        days: %Schema{type: :integer},
        from: %Schema{type: :string, format: :"date-time"},
        to: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  use Ket.Op,
    name: "railway_metrics.backfill",
    summary: "Read Railway's metric history into KRM",
    description: """
    Reads up to 30 days (default 7) of a tracked Railway service's metric history (or every tracked service's) in
    the background: 6-hour chunks at 5-minute samples after the live streams, within the API budget, resumable,
    written through the late-data path so the 1 m, 1 h and 1 d rollups fill even where raw retention passed.
    Starting again replaces a running backfill of that service. Progress: railway_metrics.streams.
    """,
    permission: "monitors:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/railway/backfill"},
    risk: :write,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "railway", days: 30},
        output: %{
          services: [S.ids().service_id],
          days: 30,
          from: "2026-11-10T10:00:00Z",
          to: "2026-12-10T10:00:00Z"
        },
        note: "everything Railway still keeps"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    now = System.system_time(:millisecond)
    days = input.days || 7

    with {:ok, i} <- S.install(opts, input.id),
         {:ok, sids} <- services(i, input.service_id),
         {:ok, i} <- Poller.backfill(i, sids, days, now) do
      Poller.enqueue(i.id)

      {:ok,
       %{
         services: sids,
         days: days,
         from: iso(now - days * 86_400_000),
         to: iso(now)
       }, %{backfill: [nil, %{services: sids, days: days}]}}
    end
  end

  defp services(i, nil), do: {:ok, i.config["services"] || []}

  defp services(i, sid) do
    if sid in (i.config["services"] || []),
      do: {:ok, [sid]},
      else: {:error, Ket.Error.new(:not_found, "service #{sid} is not tracked")}
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
