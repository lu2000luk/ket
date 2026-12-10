defmodule Ket.Ops.Railway.ScaleSchemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  @str %Schema{type: :string}
  @nstr %Schema{type: :string, nullable: true}
  @int %Schema{type: :integer}

  @doc false
  def layout(description),
    do: %Schema{
      type: :object,
      additionalProperties: %Schema{type: :integer, minimum: 0, maximum: 64},
      maxProperties: 16,
      description: description
    }

  @doc false
  def service_id,
    do: %Schema{
      type: :string,
      maxLength: 64,
      description:
        "a tracked Railway service of the instance connection with allow_writes (default Ket's own service)"
    }

  @doc false
  def options,
    do: %{
      org_id: %Schema{type: :string, description: "Org id (`org_...`) the call is audited under"},
      service_id: service_id(),
      layout:
        layout(
          ~s(replicas per Railway region, e.g. {"europe-west4-drams3a": 2, "us-west2": 1}; a region left ) <>
            "out or 0 runs no replicas"
        ),
      force: %Schema{
        type: :boolean,
        description:
          "apply anyway when the replicas are set in config as code (the next deploy may undo it)"
      },
      set_draining: %Schema{
        type: :boolean,
        description: "also raise the service's draining time to 30 s in the same change"
      },
      path: %Schema{
        type: :string,
        enum: ["update", "staged"],
        description:
          "update (default): serviceInstanceUpdate; staged: one environment patch commit, which deploys"
      }
    }

  @doc false
  # the preview options of an Op input
  def preview_opts(input),
    do: [
      force: Map.get(input, :force) == true,
      set_draining: Map.get(input, :set_draining) == true,
      path: Map.get(input, :path) || "update"
    ]

  @doc false
  def check_item,
    do: %Schema{
      type: :object,
      properties: %{
        check: %Schema{
          type: :string,
          description:
            "no_change, zero_replicas, in_flight, plan_max, cluster_max, volume, config_as_code, unknown_region, " <>
              "app_db, analytics_db, storage (refusals); sleeping, draining, far_region, wal, config_as_code (warnings)"
        },
        region: @nstr,
        message: @str
      }
    }

  @doc false
  def preview_properties,
    do: %{
      service_id: @str,
      before: layout("the current layout"),
      after: layout("the requested layout (zeros dropped)"),
      diff: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{region: @str, before: @int, after: @int, delta: @int}
        }
      },
      total: @int,
      max_replicas: %Schema{
        type: :integer,
        description: "the Railway plan's replica maximum, all regions together"
      },
      deployment_id: %Schema{
        type: :string,
        nullable: true,
        description: "the latest deployment now"
      },
      path: %Schema{type: :string, enum: ["update", "staged"]},
      set_draining: %Schema{type: :boolean},
      ok: %Schema{type: :boolean, description: "no refusals"},
      refusals: %Schema{type: :array, items: check_item()},
      warnings: %Schema{
        type: :array,
        items: check_item(),
        description: "applied only with accept_warnings"
      },
      placement: %Schema{
        type: :array,
        description: "the Ket roles each region of the new layout runs (railway.region_roles)",
        items: %Schema{
          type: :object,
          properties: %{
            region: @str,
            replicas: @int,
            roles: %Schema{type: :array, items: @str}
          }
        }
      },
      cost: %Schema{
        type: :object,
        nullable: true,
        description:
          "approximate monthly cost change from the project's estimated usage (null when the token cannot read usage)",
        properties: %{
          approximate: %Schema{type: :boolean},
          basis: @str,
          month_usd: %Schema{type: :number},
          per_replica_usd: %Schema{type: :number},
          delta_usd: %Schema{type: :number}
        }
      }
    }

  @doc false
  def change, do: %Schema{type: :object, properties: change_properties()}

  @doc false
  def change_properties,
    do: %{
      id: %Schema{type: :string, description: "rsc_ id"},
      service_id: @str,
      environment_id: @str,
      before: layout("layout before"),
      after: layout("layout after"),
      state: %Schema{
        type: :string,
        enum: ["pending", "applying", "waiting", "done", "failed", "rolled_back"],
        description:
          "pending: stored; applying: being sent; waiting: deployment and cluster join; done: every new " <>
            "replica runs and is clustered; failed; rolled_back: a later rollback undid it"
      },
      path: %Schema{type: :string, enum: ["update", "staged"]},
      set_draining: %Schema{type: :boolean},
      actor: @str,
      reason: @nstr,
      base_deployment_id: @nstr,
      deployment_id: %Schema{
        type: :string,
        nullable: true,
        description: "the deployment watched"
      },
      rollback_of: %Schema{
        type: :string,
        nullable: true,
        description: "the change this one rolls back"
      },
      warnings: %Schema{
        type: :array,
        items: check_item(),
        description: "warnings accepted at apply"
      },
      status: %Schema{
        type: :object,
        nullable: true,
        description:
          "last watch: deployment_id, deployment_status, running and clustered replicas per region, checked_at"
      },
      error: @nstr,
      redeployed_at: %Schema{
        type: :string,
        nullable: true,
        description: "when Ket redeployed because the update alone did not roll the replicas"
      },
      started_at: @nstr,
      finished_at: @nstr,
      inserted_at: @str
    }

  @doc false
  def change_example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: "rsc_01jf3k8m2xq7v9w4b6n5t0r1ya",
          service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
          environment_id: "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71",
          before: %{"europe-west4-drams3a" => 2},
          after: %{"europe-west4-drams3a" => 2, "us-west2" => 1},
          state: "done",
          path: "update",
          set_draining: false,
          actor: "mem_01h455vb4pex5vsknk084sn02s",
          reason: "traffic from the US",
          base_deployment_id: "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d",
          deployment_id: "4b3a2c1d-0e9f-4a8b-8c7d-6e5f4a3b2c1d",
          rollback_of: nil,
          warnings: [],
          status: %{
            "deployment_id" => "4b3a2c1d-0e9f-4a8b-8c7d-6e5f4a3b2c1d",
            "deployment_status" => "SUCCESS",
            "running" => %{"europe-west4-drams3a" => 2, "us-west2" => 1},
            "clustered" => %{"europe-west4-drams3a" => 2, "us-west2" => 1},
            "checked_at" => "2026-12-09T10:04:10.000000Z"
          },
          error: nil,
          redeployed_at: nil,
          started_at: "2026-12-09T10:00:00.000000Z",
          finished_at: "2026-12-09T10:04:10.000000Z",
          inserted_at: "2026-12-09T10:00:00.000000Z"
        },
        overrides
      )

  @doc false
  def preview_example,
    do: %{
      service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
      before: %{"europe-west4-drams3a" => 2},
      after: %{"europe-west4-drams3a" => 2, "us-west2" => 1},
      diff: [
        %{region: "europe-west4-drams3a", before: 2, after: 2, delta: 0},
        %{region: "us-west2", before: 0, after: 1, delta: 1}
      ],
      total: 3,
      max_replicas: 42,
      deployment_id: "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d",
      path: "update",
      set_draining: false,
      ok: true,
      refusals: [],
      warnings: [
        %{
          check: "far_region",
          region: "us-west2",
          message:
            "us-west2 runs query and jobs outside the primary region europe-west4-drams3a, so they reach the app DB " <>
              "across regions; the edge preset (edge,api,ai,scripts) keeps the hot paths there"
        }
      ],
      placement: [
        %{
          region: "europe-west4-drams3a",
          replicas: 2,
          roles: ["edge", "api", "query", "ai", "scripts", "jobs"]
        },
        %{
          region: "us-west2",
          replicas: 1,
          roles: ["edge", "api", "query", "ai", "scripts", "jobs"]
        }
      ],
      cost: %{
        approximate: true,
        basis: "project",
        month_usd: 38.4,
        per_replica_usd: 19.2,
        delta_usd: 19.2
      }
    }
end

defmodule Ket.Ops.Railway.ScaleGet do
  @moduledoc "Op `railway_scale.get` (27 §14.1): the layout and replicas of Ket's Railway service."
  alias Ket.Railway
  alias Ket.Railway.Scale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ScaleSchemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayScaleGetInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        service_id: %Schema{
          type: :string,
          maxLength: 64,
          description:
            "a tracked Railway service of the instance connection (default Ket's own service)"
        }
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ScaleSchemas
    alias OpenApiSpex.Schema

    @str %Schema{type: :string}
    @nstr %Schema{type: :string, nullable: true}

    OpenApiSpex.schema(%{
      title: "RailwayScaleGetOutput",
      type: :object,
      properties: %{
        service_id: @str,
        own: %Schema{type: :boolean, description: "Ket's own service"},
        service_name: @nstr,
        environment_id: @str,
        layout: ScaleSchemas.layout("replicas per region now (Railway's service settings)"),
        running: ScaleSchemas.layout("RUNNING replicas per region of the latest deployment"),
        replicas: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string, description: "Railway deployment instance id"},
              region: @nstr,
              status: %Schema{type: :string, description: "Railway instance status (RUNNING, …)"},
              node: %Schema{
                type: :string,
                nullable: true,
                description: "the Ket node running it"
              },
              clustered: %Schema{
                type: :boolean,
                nullable: true,
                description: "joined Ket's cluster (null for other services)"
              }
            }
          }
        },
        deployment: %Schema{
          type: :object,
          nullable: true,
          properties: %{id: @str, status: @str, created_at: @nstr}
        },
        regions: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{name: @str, country: @nstr, location: @nstr}
          }
        },
        plan: %Schema{
          type: :string,
          nullable: true,
          description: "Railway plan (free, trial, hobby, pro)"
        },
        max_replicas: %Schema{type: :integer},
        in_flight: Map.put(ScaleSchemas.change(), :nullable, true),
        settings: %Schema{
          type: :object,
          properties: %{
            sleeping: %Schema{type: :boolean},
            draining_seconds: %Schema{type: :integer, nullable: true},
            overlap_seconds: %Schema{type: :integer, nullable: true},
            config_as_code: %Schema{
              type: :string,
              nullable: true,
              description: "the config file that sets the replicas"
            },
            volume: %Schema{type: :boolean}
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "railway_scale.get",
    summary: "Replicas and regions of Ket's Railway service",
    description: """
    Ket's own Railway service as the Scale view shows it, read through the instance's Railway connection: layout
    (replicas per region from the service settings), running (RUNNING replicas per region of the latest
    deployment), every replica with its Railway status, the Ket node running it and whether it is clustered, the
    latest deployment, the regions of the project, the plan and its replica maximum, the scale change in flight
    and the settings the preflight reads (sleeping, draining and overlap seconds, config as code, volume).
    service_id reads another tracked service instead (own false, no cluster state). conflict when Ket is not on
    Railway or not connected. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/scale"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
          own: true,
          service_name: "ket",
          environment_id: "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71",
          layout: %{"europe-west4-drams3a" => 2},
          running: %{"europe-west4-drams3a" => 2},
          replicas: [
            %{
              id: "0f1e2d3c-4b5a-4968-8776-655443322110",
              region: "europe-west4-drams3a",
              status: "RUNNING",
              node: "ket@10.250.0.4",
              clustered: true
            },
            %{
              id: "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d",
              region: "europe-west4-drams3a",
              status: "RUNNING",
              node: "ket@10.250.0.7",
              clustered: true
            }
          ],
          deployment: %{
            id: "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d",
            status: "SUCCESS",
            created_at: "2026-12-08T16:20:00.000Z"
          },
          regions: [
            %{name: "us-west2", country: "US", location: "California, USA"},
            %{
              name: "europe-west4-drams3a",
              country: "NL",
              location: "Amsterdam, Netherlands"
            }
          ],
          plan: "pro",
          max_replicas: 42,
          in_flight: nil,
          settings: %{
            sleeping: false,
            draining_seconds: 30,
            overlap_seconds: 20,
            config_as_code: nil,
            volume: false
          }
        },
        note: "two replicas in Amsterdam, both clustered"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, t} <- Railway.service_target(Map.get(input, :service_id), false),
         {:ok, st} <- Scale.read(t),
         do: {:ok, Scale.view(t, st)}
  end
end

defmodule Ket.Ops.Railway.ScalePreview do
  @moduledoc "Op `railway_scale.preview` (27 §14.1, §14.2): a layout checked before it is applied."
  alias Ket.Ops.Railway.ScaleSchemas
  alias Ket.Railway
  alias Ket.Railway.Scale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ScaleSchemas

    OpenApiSpex.schema(%{
      title: "RailwayScalePreviewInput",
      type: :object,
      properties: ScaleSchemas.options(),
      required: [:org_id, :layout],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ScaleSchemas

    OpenApiSpex.schema(%{
      title: "RailwayScalePreviewOutput",
      type: :object,
      properties: ScaleSchemas.preview_properties()
    })
  end

  use Ket.Op,
    name: "railway_scale.preview",
    summary: "Preview a replica layout for Ket's Railway service",
    description: """
    Checks a new layout (replicas per Railway region) for Ket's own service without changing anything: the diff
    per region, the total against the plan's maximum, refusals (no change, zero replicas, a change in flight, over
    the plan or 64 nodes, a volume or a single-node backend (local SQLite app DB, DuckDB, file:// storage) with
    more than one replica, replicas set in config as code unless force, a region the project lacks) and warnings
    that apply needs accept_warnings for (serverless sleeping, draining under 30 s unless set_draining, jobs or
    query outside the primary region, the WAL on ephemeral disk), the roles each region runs and an approximate
    monthly cost change. service_id checks another tracked service with allow_writes (Railway's own limits only).
    conflict when Ket is not on Railway or not connected. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/scale/preview"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          layout: %{"europe-west4-drams3a" => 2, "us-west2" => 1}
        },
        output: ScaleSchemas.preview_example(),
        note: "a third replica in the US: allowed, with a far-region warning"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, t} <- Railway.service_target(Map.get(input, :service_id), true),
         do: Scale.preview(t, input.layout, ScaleSchemas.preview_opts(input))
  end
end

defmodule Ket.Ops.Railway.ScaleApply do
  @moduledoc "Op `railway_scale.apply` (27 §14.1): changes the replicas and regions of Ket's Railway service."
  alias Ket.Ops.Railway.ScaleSchemas
  alias Ket.Railway
  alias Ket.Railway.Scale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ScaleSchemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayScaleApplyInput",
      type: :object,
      properties:
        Map.merge(ScaleSchemas.options(), %{
          reason: %Schema{type: :string, maxLength: 500, description: "why, for the history"},
          accept_warnings: %Schema{
            type: :boolean,
            description: "apply although the preview has warnings"
          }
        }),
      required: [:org_id, :layout],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ScaleSchemas

    OpenApiSpex.schema(%{
      title: "RailwayScaleApplyOutput",
      type: :object,
      properties: ScaleSchemas.change_properties()
    })
  end

  use Ket.Op,
    name: "railway_scale.apply",
    summary: "Change the replicas and regions of Ket's Railway service",
    description: """
    Applies a new layout (replicas per Railway region) to Ket's own service through the Railway API after the
    checks of railway_scale.preview: refused (conflict, details.refusals) while the preview has refusals, and
    (details.warnings, reason confirm_warnings) while it has warnings unless accept_warnings is true. Stores a
    scale change (rsc_) in state pending and returns it; a background job sends it (serviceInstanceUpdate, or one
    staged patch commit with path staged) and watches the deployment: done only when every new replica runs and
    joined Ket's cluster, failed when the deployment fails, Railway refuses or 10 minutes pass. Follow it with
    railway_scale.changes. One change per service at a time. service_id scales another tracked service whose
    allow_writes is on (done once its replicas run). Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/scale"},
    risk: :write,
    confirm: :always,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          layout: %{"europe-west4-drams3a" => 2, "us-west2" => 1},
          reason: "traffic from the US",
          accept_warnings: true
        },
        output:
          ScaleSchemas.change_example(%{
            state: "pending",
            deployment_id: nil,
            status: nil,
            started_at: nil,
            finished_at: nil,
            warnings: [hd(ScaleSchemas.preview_example().warnings)]
          }),
        note: "a third replica in the US, far-region warning accepted"
      }
    ]

  # the Railway reads run before (outside) the Op's transaction; nothing is stored when they fail
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, tp} <- previewed(input), do: {:ok, Keyword.put(opts, :railway_scale, tp)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, {t, p}} <- prepared(input, opts),
         {:ok, row} <-
           Scale.create(t, p, %{
             actor: actor.id,
             reason: input.reason,
             accept_warnings: input.accept_warnings == true
           }) do
      {:ok, Scale.change_view(row),
       %{
         layout: [p.before, p.after],
         reason: [nil, input.reason],
         warnings: [nil, Enum.map(p.warnings, & &1.check)]
       }}
    end
  end

  defp prepared(input, opts) do
    case opts[:railway_scale] do
      nil -> previewed(input)
      tp -> {:ok, tp}
    end
  end

  defp previewed(input) do
    with {:ok, t} <- Railway.service_target(Map.get(input, :service_id), true),
         {:ok, p} <- Scale.preview(t, input.layout, ScaleSchemas.preview_opts(input)),
         do: {:ok, {t, p}}
  end
end

defmodule Ket.Ops.Railway.ScaleRollback do
  @moduledoc "Op `railway_scale.rollback` (27 §14.1): applies a change's `before` layout as a new change."
  alias Ket.Ops.Railway.ScaleSchemas
  alias Ket.Railway
  alias Ket.Railway.Scale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ScaleSchemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayScaleRollbackInput",
      type: :object,
      properties:
        ScaleSchemas.options()
        |> Map.drop([:layout])
        |> Map.merge(%{
          id: %Schema{type: :string, description: "the scale change (`rsc_...`) to roll back"},
          reason: %Schema{type: :string, maxLength: 500},
          accept_warnings: %Schema{
            type: :boolean,
            description: "apply although the preview has warnings"
          }
        }),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.ScaleSchemas

    OpenApiSpex.schema(%{
      title: "RailwayScaleRollbackOutput",
      type: :object,
      properties: ScaleSchemas.change_properties()
    })
  end

  use Ket.Op,
    name: "railway_scale.rollback",
    summary: "Roll back a Railway scale change",
    description: """
    Puts Ket's Railway service back to the layout it had before a scale change: the change's before layout goes
    through the same checks and path as railway_scale.apply (refusals, warnings needing accept_warnings, force for
    config as code) and is stored as a new change with rollback_of set; once that one is done the original becomes
    rolled_back. Only a done or failed change rolls back (conflict otherwise). Returns the new change in state
    pending. Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/scale/changes/:id/rollback"},
    risk: :write,
    confirm: :always,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", id: "rsc_01jf3k8m2xq7v9w4b6n5t0r1ya"},
        output:
          ScaleSchemas.change_example(%{
            id: "rsc_01jf3m0q5ve2h8k3c7d9x4w6zb",
            before: %{"europe-west4-drams3a" => 2, "us-west2" => 1},
            after: %{"europe-west4-drams3a" => 2},
            state: "pending",
            reason: "rollback of rsc_01jf3k8m2xq7v9w4b6n5t0r1ya",
            base_deployment_id: "4b3a2c1d-0e9f-4a8b-8c7d-6e5f4a3b2c1d",
            deployment_id: nil,
            rollback_of: "rsc_01jf3k8m2xq7v9w4b6n5t0r1ya",
            status: nil,
            started_at: nil,
            finished_at: nil
          }),
        note: "back to two replicas in Amsterdam"
      }
    ]

  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, tcp} <- previewed(input), do: {:ok, Keyword.put(opts, :railway_scale, tcp)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, {t, c, p}} <- prepared(input, opts),
         {:ok, row} <-
           Scale.create(t, p, %{
             actor: actor.id,
             reason: input.reason || "rollback of #{c.id}",
             accept_warnings: input.accept_warnings == true,
             rollback_of: c.id
           }) do
      {:ok, Scale.change_view(row),
       %{layout: [p.before, p.after], rollback_of: [nil, c.id], reason: [nil, row.reason]}}
    end
  end

  defp prepared(input, opts) do
    case opts[:railway_scale] do
      nil -> previewed(input)
      tcp -> {:ok, tcp}
    end
  end

  defp previewed(input) do
    with {:ok, t} <- Railway.service_target(Map.get(input, :service_id), true),
         {:ok, c} <- Scale.fetch(t, input.id),
         {:ok, t} <- same_service(t, c),
         :ok <- Scale.rollbackable(c),
         {:ok, p} <- Scale.preview(t, c.before, ScaleSchemas.preview_opts(input)),
         do: {:ok, {t, c, p}}
  end

  # A change of another service rolls back on that service (with its allow_writes check).
  defp same_service(%{service_id: s} = t, %{service_id: s}), do: {:ok, t}
  defp same_service(_, c), do: Railway.service_target(c.service_id, true)
end

defmodule Ket.Ops.Railway.ScaleChanges do
  @moduledoc "Op `railway_scale.changes` (27 §14.1): the history of Railway scale changes."
  alias Ket.Ops.Railway.ScaleSchemas
  alias Ket.Railway
  alias Ket.Railway.Scale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayScaleChangesInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
          state: %Schema{
            type: :string,
            enum: ["pending", "applying", "waiting", "done", "failed", "rolled_back"]
          },
          service_id: %Schema{
            type: :string,
            maxLength: 64,
            description: "only this Railway service"
          }
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Railway.ScaleSchemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayScaleChangesOutput",
      type: :object,
      properties: %{
        items: %Schema{type: :array, items: ScaleSchemas.change()},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "railway_scale.changes",
    summary: "History of Railway scale changes",
    description: """
    The scale changes of the instance's Railway connection, newest first: before and after layouts, state
    (pending, applying, waiting, done, failed, rolled_back), who and why, the path, the deployment watched, the
    last watch status (deployment status, running and clustered replicas per region), the error of a failed one,
    the warnings accepted and rollback_of for rollbacks (autoscale actions have actor railway_autoscale:<rule>).
    Filter by state or service_id; paged with limit/after. Empty when Ket
    is not connected to Railway. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/scale/changes"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", limit: 20},
        output: %{items: [ScaleSchemas.change_example()], next: nil},
        note: "one change, done"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    case Railway.connection() do
      nil ->
        {:ok, %{items: [], next: nil}}

      i ->
        opts = [
          limit: input.limit,
          after: input.after,
          state: input.state,
          service_id: Map.get(input, :service_id)
        ]

        with {:ok, {rows, more?}} <- Scale.list(%{install: i}, opts) do
          {:ok,
           %{
             items: Enum.map(rows, &Scale.change_view/1),
             next: if(more?, do: List.last(rows).id)
           }}
        end
    end
  end
end
