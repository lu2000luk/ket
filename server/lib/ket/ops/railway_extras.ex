defmodule Ket.Ops.Railway.ExtrasSchemas do
  @moduledoc false
  # shared views and helpers of the #573 Ops (27 §16 ideas 1–6 and 9, §17)
  alias Ket.Railway.Settings
  alias OpenApiSpex.Schema

  @nstr %Schema{type: :string, nullable: true}
  @nnum %Schema{type: :number, nullable: true}

  @doc false
  # the instance connection, for the admin Ops on Ket's own service
  def connection do
    case Ket.Railway.connection() do
      nil ->
        {:error,
         Ket.Error.new(:conflict, "Ket is not connected to Railway: railway.connect first", %{
           reason: "not_connected"
         })}

      i ->
        {:ok, i}
    end
  end

  def admin_input(title, props, required \\ []),
    do: %{
      title: title,
      type: :object,
      properties:
        Map.put(props, :org_id, %Schema{
          type: :string,
          description: "Org id (`org_...`) the call is audited under"
        }),
      required: [:org_id | required],
      additionalProperties: false
    }

  def deployment,
    do: %Schema{
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        service_id: %Schema{type: :string},
        service: @nstr,
        status: %Schema{
          type: :string,
          description: "BUILDING, DEPLOYING, SUCCESS, FAILED, CRASHED, REMOVED, SLEEPING ..."
        },
        created_at: @nstr,
        status_updated_at: @nstr,
        url: @nstr,
        can_rollback: %Schema{type: :boolean},
        commit_sha: @nstr,
        commit_message: @nstr,
        author: @nstr,
        branch: @nstr,
        instances: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{id: %Schema{type: :string}, region: @nstr, status: @nstr}
          }
        },
        events: %Schema{
          type: :array,
          nullable: true,
          description: "the deployment's steps (events: true)",
          items: %Schema{
            type: :object,
            properties: %{step: @nstr, created_at: @nstr, completed_at: @nstr}
          }
        }
      }
    }

  def deployment_example,
    do: %{
      id: "d1e2f3a4-b5c6-4d7e-8f90-a1b2c3d4e5f6",
      service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
      service: "ket",
      status: "SUCCESS",
      created_at: "2026-12-10T09:58:00Z",
      status_updated_at: "2026-12-10T10:01:12Z",
      url: "ket-production.up.railway.app",
      can_rollback: true,
      commit_sha: "9f3c2a1b7e6d5c4b3a291807f6e5d4c3b2a19087",
      commit_message: "Bump the poller budget",
      author: "lu",
      branch: "main",
      instances: [%{id: "r-1", region: "europe-west4-drams3a", status: "RUNNING"}],
      events: nil
    }

  def usage_project,
    do: %Schema{
      type: :object,
      properties: %{
        project_id: %Schema{type: :string},
        project: @nstr,
        period_start: @nstr,
        read_at: %Schema{type: :string, format: :"date-time", nullable: true},
        current_usd: %Schema{
          type: :number,
          nullable: true,
          description: "this month so far, from Ket's price table"
        },
        estimated_usd: %Schema{
          type: :number,
          nullable: true,
          description: "Railway's month-end estimate, priced"
        },
        measurements: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              measurement: %Schema{type: :string},
              unit: %Schema{type: :string},
              current: @nnum,
              current_usd: @nnum,
              estimated: @nnum,
              estimated_usd: @nnum
            }
          }
        },
        services: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{service_id: %Schema{type: :string}, service: @nstr, current_usd: @nnum}
          }
        }
      }
    }

  def usage_example,
    do: %{
      project_id: "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10",
      project: "shop",
      period_start: "2026-12-01T00:00:00Z",
      read_at: "2026-12-10T10:00:00Z",
      current_usd: 6.12,
      estimated_usd: 19.4,
      measurements: [
        %{
          measurement: "CPU_USAGE",
          unit: "vCPU-minutes",
          current: 9850.0,
          current_usd: 4.56,
          estimated: 30_100.0,
          estimated_usd: 13.94
        }
      ],
      services: [
        %{service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6", service: "ket", current_usd: 4.98}
      ]
    }

  def check,
    do: %Schema{
      type: :object,
      properties: %{
        key: %Schema{type: :string, enum: Settings.keys()},
        field: %Schema{type: :string, nullable: true, description: "the Railway setting"},
        current: %Schema{nullable: true, description: "Railway's value"},
        recommended: %Schema{nullable: true},
        ok: %Schema{type: :boolean},
        applicable: %Schema{
          type: :boolean,
          description: "false: shown only (railway_settings.apply_recommended cannot change it)"
        }
      }
    }

  def settings,
    do: %Schema{
      type: :object,
      properties: %{
        service_id: %Schema{type: :string},
        service: @nstr,
        replicas: %Schema{type: :integer},
        config_as_code: %Schema{
          type: :boolean,
          description: "a railway.json / railway.toml overrides these on the next deploy"
        },
        checks: %Schema{type: :array, items: check()}
      }
    }

  def settings_example(over \\ %{}),
    do:
      Map.merge(
        %{
          service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
          service: "ket",
          replicas: 2,
          config_as_code: false,
          checks: [
            %{
              key: "healthcheck_path",
              field: "healthcheckPath",
              current: nil,
              recommended: "/_health/ready",
              ok: false,
              applicable: true
            },
            %{
              key: "draining_seconds",
              field: "drainingSeconds",
              current: 30,
              recommended: 30,
              ok: true,
              applicable: true
            },
            %{
              key: "volume",
              field: nil,
              current: nil,
              recommended: nil,
              ok: true,
              applicable: false
            }
          ]
        },
        over
      )
end

defmodule Ket.Ops.Railway.DeploymentsList do
  @moduledoc "Op `railway_deployments.list` (27 §17, §16 idea 1)."
  alias Ket.Ops.Railway.ExtrasSchemas, as: X
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Railway.Deploys

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      S.input(
        "RailwayDeploymentsListInput",
        Map.merge(Page.input(), %{
          service_id: %Schema{
            type: :string,
            maxLength: 64,
            description: "one tracked service (default: every tracked service)"
          },
          events: %Schema{
            type: :boolean,
            description: "add each deployment's steps (one more Railway request per deployment)"
          }
        })
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Railway.ExtrasSchemas, as: X
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayDeploymentsListOutput",
      type: :object,
      properties: %{
        deployments: %Schema{type: :array, items: X.deployment()},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "railway_deployments.list",
    summary: "List the deployments of tracked Railway services",
    description: """
    Lists the deployments of a railway install's tracked services (or one service_id), newest first, live from
    Railway, paged with limit/after (Railway's cursor): status, times, the commit (sha, message, author, branch),
    the URL, whether it can be rolled back and its replicas. events: true adds each deployment's steps. Deploy
    status changes also arrive as annotations, the railway.deploy_changed webhook event and the
    railway.deployChanged hook (railway_events.register).
    """,
    permission: "monitors:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/railway/deployments"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "railway", limit: 1},
        output: %{deployments: [X.deployment_example()], next: "YXJyYXljb25uZWN0aW9uOjA="},
        note: "the latest deploy"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- S.install(opts, input.id) do
      Deploys.list(i, %{
        service_id: input.service_id,
        events: input.events,
        limit: input.limit,
        after: input.after
      })
    end
  end
end

defmodule Ket.Ops.Railway.UsageGet do
  @moduledoc "Op `railway_usage.get` (27 §16 idea 2)."
  alias Ket.Ops.Railway.ExtrasSchemas, as: X
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Railway.Usage

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      S.input("RailwayUsageGetInput", %{
        refresh: %Schema{
          type: :boolean,
          description: "read Railway now instead of the last hourly read"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ExtrasSchemas, as: X
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayUsageGetOutput",
      type: :object,
      properties: %{projects: %Schema{type: :array, items: X.usage_project()}}
    })
  end

  use Ket.Op,
    name: "railway_usage.get",
    summary: "Railway usage and cost of this month",
    description: """
    The Railway usage of each project a railway install reads (hourly, the usage stream): this month's CPU, memory,
    egress, volume and backup usage so far and Railway's month-end estimate, priced with Ket's table of Railway's
    list prices (current_usd, estimated_usd; plan credits and discounts are not applied), and the cost per tracked
    service. The same numbers are KRM series (railway.usage, railway.cost.current, railway.cost.estimated) and the
    railway.cost alert metric. refresh: true reads Railway now.
    """,
    permission: "monitors:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/railway/usage"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "railway"},
        output: %{projects: [X.usage_example()]},
        note: "a small project ten days into the month"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- S.install(opts, input.id),
         do: Usage.get(i, input.refresh == true)
  end
end

defmodule Ket.Ops.Railway.SettingsCheck do
  @moduledoc "Op `railway_settings.check` (27 §16 idea 5)."
  alias Ket.Ops.Railway.ExtrasSchemas, as: X
  alias Ket.Railway.Settings

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ExtrasSchemas, as: X
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      X.admin_input("RailwaySettingsCheckInput", %{
        service_id: %Schema{
          type: :string,
          maxLength: 64,
          description: "a tracked service (default Ket's own)"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ExtrasSchemas, as: X
    OpenApiSpex.schema(Map.put(X.settings(), :title, "RailwaySettingsCheckOutput"))
  end

  use Ket.Op,
    name: "railway_settings.check",
    summary: "Check Ket's Railway deploy settings",
    description: """
    Compares the Railway settings of Ket's own service (or a tracked service_id) with what replicas and zero-downtime
    deploys need: healthcheck_path /_health/ready, draining_seconds ≥ 30, overlap_seconds ≥ 20, restart_policy
    ALWAYS, sleep off, tracing on, and no volume while replicas > 1 (shown only). Each check has Railway's current
    value, the recommended one and ok. config_as_code: a railway.json or railway.toml overrides them on the next
    deploy. Fix them with railway_settings.apply_recommended. Needs instance admin and the Railway connection.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/settings"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: X.settings_example(),
        note: "two replicas without a readiness check"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, i} <- X.connection(), do: Settings.check(i, input.service_id)
  end
end

defmodule Ket.Ops.Railway.SettingsApply do
  @moduledoc "Op `railway_settings.apply_recommended` (27 §16 idea 5)."
  alias Ket.Ops.Railway.ExtrasSchemas, as: X
  alias Ket.Railway.Settings

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ExtrasSchemas, as: X
    alias Ket.Ops.Railway.ScaleSchemas
    alias Ket.Railway.Settings
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      X.admin_input("RailwaySettingsApplyInput", %{
        keys: %Schema{
          type: :array,
          maxItems: 6,
          items: %Schema{type: :string, enum: Settings.keys() -- ["volume"]},
          description: "the settings to apply (default every failing one)"
        },
        service_id: ScaleSchemas.service_id()
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ExtrasSchemas, as: X
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwaySettingsApplyOutput",
      type: :object,
      properties: %{
        applied: %Schema{type: :array, items: %Schema{type: :string}},
        input: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the serviceInstanceUpdate input sent (empty: nothing to change)"
        },
        before: X.settings()
      }
    })
  end

  use Ket.Op,
    name: "railway_settings.apply_recommended",
    summary: "Apply the recommended Railway settings to Ket's service",
    description: """
    Applies the recommended Railway settings (railway_settings.check) to Ket's own service in one
    serviceInstanceUpdate: keys (default every failing one) among healthcheck_path, draining_seconds,
    overlap_seconds, restart_policy, sleep and tracing. Nothing is sent when all pass. Railway uses them from the
    next deploy; a railway.json or railway.toml (config_as_code) overrides them. Answers the keys applied, the input
    sent and the settings before. service_id applies them to another tracked service with allow_writes. Needs
    instance admin and the Railway connection (its token must reach the service with write access).
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/settings/apply"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          applied: ["healthcheck_path"],
          input: %{"healthcheckPath" => "/_health/ready"},
          before: X.settings_example()
        },
        note: "add the readiness check"
      }
    ]

  # the Railway write runs before (outside) the Op's transaction
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, i} <- X.connection(),
         {:ok, r} <- Settings.apply_recommended(i, input.keys, Map.get(input, :service_id)),
         do: {:ok, Keyword.put(opts, :railway_applied, r)}
  end

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- applied(input, opts) do
      {:ok, Map.take(r, [:applied, :input, :before]), r.changes}
    end
  end

  defp applied(input, opts) do
    case opts[:railway_applied] do
      nil ->
        with {:ok, i} <- X.connection(),
             do: Settings.apply_recommended(i, input.keys, Map.get(input, :service_id))

      r ->
        {:ok, r}
    end
  end
end

defmodule Ket.Ops.Railway.LimitsUpdate do
  @moduledoc "Op `railway_limits.update` (27 §16 idea 6)."
  alias Ket.Ops.Railway.ExtrasSchemas, as: X
  alias Ket.Railway.Settings

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ExtrasSchemas, as: X
    alias Ket.Ops.Railway.ScaleSchemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      X.admin_input("RailwayLimitsUpdateInput", %{
        vcpus: %Schema{type: :number, minimum: 0.1, maximum: 64, description: "vCPUs per replica"},
        memory_gb: %Schema{
          type: :number,
          minimum: 0.1,
          maximum: 256,
          description: "memory per replica in GB"
        },
        service_id: ScaleSchemas.service_id()
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayLimitsUpdateOutput",
      type: :object,
      properties: %{
        service_id: %Schema{type: :string},
        vcpus: %Schema{type: :number, nullable: true},
        memory_gb: %Schema{type: :number, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "railway_limits.update",
    summary: "Set the vCPU and memory limits of Ket's Railway service",
    description: """
    Sets the vertical limits of Ket's own Railway service per replica with serviceInstanceLimitsUpdate: vcpus,
    memory_gb, or both (at least one); an absent one keeps its value. Railway applies them on the next deploy and
    bills what replicas use up to the limit; the replica count is not changed here. service_id sets them on another
    tracked service with allow_writes. Needs instance admin and the Railway connection with write access.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/limits"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", vcpus: 2, memory_gb: 4},
        output: %{service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6", vcpus: 2, memory_gb: 4},
        note: "a larger replica"
      }
    ]

  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, r} <- limits(input), do: {:ok, Keyword.put(opts, :railway_limits, r)}
  end

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <-
           if(opts[:railway_limits], do: {:ok, opts[:railway_limits]}, else: limits(input)) do
      {:ok, r, %{vcpus: [nil, r.vcpus], memory_gb: [nil, r.memory_gb]}}
    end
  end

  defp limits(input) do
    with {:ok, i} <- X.connection(),
         do:
           Settings.update_limits(i, %{
             vcpus: input.vcpus,
             memory_gb: input.memory_gb,
             service_id: Map.get(input, :service_id)
           })
  end
end

defmodule Ket.Ops.Railway.EventsRegister do
  @moduledoc "Op `railway_events.register` (27 §16 idea 1)."
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Railway.Deploys

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    OpenApiSpex.schema(S.input("RailwayEventsRegisterInput", %{}))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayEventsRegisterOutput",
      type: :object,
      properties: %{
        rule_id: %Schema{type: :string, description: "Railway's notification rule"},
        event_types: %Schema{type: :array, items: %Schema{type: :string}},
        url: %Schema{
          type: :string,
          description: "the install's inbound endpoint Railway posts to"
        }
      }
    })
  end

  use Ket.Op,
    name: "railway_events.register",
    summary: "Have Railway send deploy events to Ket",
    description: """
    Creates a Railway notification rule (notificationRuleCreate) that posts the project's deployment events to the
    railway install's inbound endpoint (created when missing), authenticated with the endpoint's secret as a
    Bearer header; Ket keeps the rule id. Each deploy status change becomes an annotation, the
    railway.deploy_changed webhook event (railway.deploy_failed / railway.deploy_succeeded too), the
    railway.deploy_failed alert event and the railway.deployChanged hook. Without a rule the poller sees status
    changes within a minute. Needs a workspace or account token that knows its workspace.
    """,
    permission: "integrations:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/railway/events"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "railway"},
        output: %{
          rule_id: "7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d",
          event_types: Deploys.event_types(),
          url: "https://ket.example.com/i/v1/hooks/whk_01jfx2q8e4b0c6d9a7f3k5m1n2"
        },
        note: "deploy events for the connected project"
      }
    ]

  # the Railway call runs before (outside) the Op's transaction; the rule id is stored in run/3
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, i} <- S.install(opts, input.id),
         {:ok, i, e} <- Ket.Integrations.ensure_inbound(i),
         {:ok, rule} <-
           Deploys.create_rule(i, %{
             url: Ket.Webhooks.incoming_url(e),
             secret: e.secret
           }) do
      # the replaced rule still sends the old secret; the new one delivers even if run/3 fails
      Deploys.delete_rule(i, i.config["events_rule_id"], rule.id)
      {:ok, Keyword.put(opts, :railway_rule, rule)}
    end
  end

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- S.install(opts, input.id),
         {:ok, rule} <- rule(i, opts),
         {:ok, _, _} <-
           Ket.Integrations.update(opts[:target], i.id, %{
             config: %{"events_rule_id" => rule.id}
           }) do
      {:ok, %{rule_id: rule.id, event_types: rule.event_types, url: rule.url},
       %{events_rule_id: [i.config["events_rule_id"], rule.id]}}
    end
  end

  defp rule(i, opts) do
    case opts[:railway_rule] do
      nil ->
        with {:ok, i, e} <- Ket.Integrations.ensure_inbound(i),
             do:
               Deploys.create_rule(i, %{
                 url: Ket.Webhooks.incoming_url(e),
                 secret: e.secret
               })

      rule ->
        {:ok, rule}
    end
  end
end

defmodule Ket.Ops.Railway.TracingPreset do
  @moduledoc "Op `railway_tracing.preset` (27 §16 idea 4)."
  alias Ket.Ops.Integrations.{Schemas, View}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Integrations.Schemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayTracingPresetInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          name: %Schema{
            type: :string,
            maxLength: 63,
            description: "install name (default railway-tracing)"
          },
          endpoint: %Schema{
            type: :string,
            maxLength: 2048,
            description:
              "the receiver's OTLP endpoint (default Railway's OTEL_EXPORTER_OTLP_ENDPOINT)"
          },
          signals: %Schema{
            type: :array,
            items: %Schema{type: :string, enum: ["request_traces", "script_spans", "ai_spans"]},
            description: "what to export (default all three)"
          }
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "railway_tracing.preset",
    summary: "Export Ket's traces to Railway's trace view",
    description: """
    Creates the "Railway tracing" otlp install (name railway-tracing) at the scope's level: Railway's OTLP receiver
    (the OTEL_EXPORTER_OTLP_ENDPOINT Railway gives Ket's service when tracing is on, http/protobuf, with its
    OTEL_EXPORTER_OTLP_HEADERS as the install's headers) receiving kept request traces and script and AI spans, so
    Railway's trace view shows them next to its edge spans. Railway's receiver takes traces only. invalid_input
    (reason no_tracing) when Railway tracing is off and no endpoint is given: turn it on with
    railway_settings.apply_recommended (key tracing) and redeploy. Check it with integrations.test.
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: View,
    http: {:post, "/api/v1/orgs/:org_id/integrations/railway-tracing"},
    risk: :write,
    toolset: :integrations,
    undo: {:inverse, "integrations.delete"},
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, project_id: Schemas.ids().project_id},
        output:
          Schemas.example(%{
            kind: "otlp",
            name: "railway-tracing",
            config: %{
              "endpoint" => "http://otel-collector.railway.internal:4318",
              "protocol" => "http/protobuf",
              "signals" => ["request_traces", "script_spans", "ai_spans"],
              "service_name" => "ket"
            },
            credential_keys: ["headers"],
            inbound: nil,
            inbound_secret: nil,
            status: "unknown"
          }),
        note: "on a Railway service with tracing on"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with :ok <- Schemas.org_admin(actor, target),
         {:ok, i, _secret} <-
           Ket.Railway.tracing_preset(
             target,
             %{name: input.name, endpoint: input.endpoint, signals: input.signals},
             Schemas.created_by(actor)
           ) do
      {:ok, Schemas.view(%{row: i}, %{inbound_secret: nil}),
       %{kind: [nil, i.kind], name: [nil, i.name], config: [nil, i.config]}}
    end
  end
end
