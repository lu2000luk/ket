defmodule Ket.Ops.Railway.RolesSchemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  @str %Schema{type: :string}
  @nstr %Schema{type: :string, nullable: true}
  @strs %Schema{type: :array, items: %Schema{type: :string}}

  @doc false
  def view_properties,
    do: %{
      region_roles: %Schema{
        type: :object,
        additionalProperties: @str,
        description:
          "railway.region_roles: Railway region → KET_ROLES value (unmapped regions run all)"
      },
      primary_region: %Schema{
        type: :string,
        nullable: true,
        description: "where the app DB lives (railway.primary_region)"
      },
      primary_region_source: %Schema{
        type: :string,
        enum: ["setting", "this_node"],
        nullable: true,
        description: "setting: stored; this_node: not stored, this replica's region"
      },
      placement: %Schema{
        type: :array,
        description:
          "every Railway region (and any other mapped or running one) with the roles it gets",
        items: %Schema{
          type: :object,
          properties: %{
            region: @str,
            roles: @strs,
            mapped: %Schema{type: :boolean},
            primary: %Schema{type: :boolean},
            nodes: %Schema{type: :integer, description: "Ket nodes running there now"}
          }
        }
      },
      nodes: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            node: @str,
            region: @nstr,
            replica_id: @nstr,
            roles: @strs,
            roles_source: %Schema{
              type: :string,
              nullable: true,
              enum: ["env", "region", "default"],
              description: "env: KET_ROLES; region: railway.region_roles; default: all"
            },
            expected_roles: %Schema{
              type: :array,
              items: @str,
              nullable: true,
              description:
                "the roles a restart would give it (null when KET_ROLES or no region decides)"
            },
            restart_needed: %Schema{type: :boolean},
            self: %Schema{type: :boolean}
          }
        }
      },
      this_node: %Schema{
        type: :object,
        properties: %{
          node: @str,
          region: @nstr,
          roles: @strs,
          source: %Schema{type: :string, enum: ["env", "region", "default"]}
        }
      },
      presets: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            id: @str,
            roles: @str,
            regions: %Schema{type: :array, items: @str, description: "the regions it would map"},
            description: @str
          }
        }
      },
      warnings: %Schema{
        type: :array,
        description: "regions outside the primary one that run jobs or query",
        items: %Schema{
          type: :object,
          properties: %{region: @str, roles: @strs, message: @str}
        }
      }
    }

  @doc false
  def example(map, warnings),
    do: %{
      region_roles: map,
      primary_region: "europe-west4-drams3a",
      primary_region_source: "setting",
      placement: [
        %{
          region: "us-west2",
          roles: String.split(map["us-west2"] || "edge,api,query,ai,scripts,jobs", ","),
          mapped: Map.has_key?(map, "us-west2"),
          primary: false,
          nodes: 2
        },
        %{
          region: "europe-west4-drams3a",
          roles: ["edge", "api", "query", "ai", "scripts", "jobs"],
          mapped: false,
          primary: true,
          nodes: 2
        }
      ],
      nodes: [
        %{
          node: "ket@10.250.0.4",
          region: "europe-west4-drams3a",
          replica_id: "0f1e2d3c-4b5a-4968-8776-655443322110",
          roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
          roles_source: "default",
          expected_roles: ["edge", "api", "query", "ai", "scripts", "jobs"],
          restart_needed: false,
          self: true
        },
        %{
          node: "ket@10.250.1.9",
          region: "us-west2",
          replica_id: "7c6b5a49-3827-4165-9483-726150493827",
          roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
          roles_source: "default",
          expected_roles: String.split(map["us-west2"] || "edge,api,query,ai,scripts,jobs", ","),
          restart_needed: map != %{},
          self: false
        }
      ],
      this_node: %{
        node: "ket@10.250.0.4",
        region: "europe-west4-drams3a",
        roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
        source: "default"
      },
      presets: [
        %{
          id: "edge",
          roles: "edge,api,ai,scripts",
          regions: ["us-west2", "us-east4-eqdc4a", "asia-southeast1-eqsg3a"],
          description: "outside the primary region: the hot paths, no jobs or query"
        }
      ],
      warnings: warnings
    }

  @doc false
  def far_warning,
    do: %{
      region: "us-west2",
      roles: ["query", "jobs"],
      message:
        "us-west2 runs query and jobs outside the primary region europe-west4-drams3a, so they reach the app DB " <>
          "across regions; the edge preset (edge,api,ai,scripts) keeps the hot paths there"
    }
end

defmodule Ket.Ops.Railway.RolesGet do
  @moduledoc "Op `railway_roles.get` (27 §13): region roles, the primary region, placement and far-region warnings."
  alias Ket.Ops.Admin.Input
  alias Ket.Ops.Railway.RolesSchemas
  alias Ket.Railway.Roles

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.RolesSchemas

    OpenApiSpex.schema(%{
      title: "RailwayRolesGetOutput",
      type: :object,
      properties: RolesSchemas.view_properties()
    })
  end

  use Ket.Op,
    name: "railway_roles.get",
    summary: "Railway region roles and the primary region",
    description: """
    Which Ket roles each Railway region runs when Ket's replicas span regions: region_roles (railway.region_roles,
    region → KET_ROLES value; a region not in it runs all), the primary region where the app DB lives (stored, or
    this replica's region until set), placement (every region with its roles, whether it is mapped or primary,
    and how many Ket nodes run there), the nodes with their roles, how they got them (env: KET_ROLES, region: the
    mapping, default: all) and whether a restart would change them, this node, the edge preset
    (edge,api,ai,scripts for regions outside the primary one) and warnings for regions outside the primary one that
    run jobs or query against a far-away database. Read at each replica's start. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/roles"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: RolesSchemas.example(%{}, [RolesSchemas.far_warning()]),
        note:
          "replicas in two regions, nothing mapped yet: us-west2 runs jobs and query far from the database"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, Roles.view()}
end

defmodule Ket.Ops.Railway.RolesUpdate do
  @moduledoc """
  Op `railway_roles.update` (27 §13): changes `railway.region_roles` and `railway.primary_region`, applies the edge
  preset, and restarts Ket's replicas when asked.
  """
  require Logger

  alias Ket.Ops.Railway.RolesSchemas
  alias Ket.Railway.Roles

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayRolesUpdateInput",
      type: :object,
      properties: %{
        org_id: %Schema{
          type: :string,
          description: "Org id (`org_...`) the change is audited under"
        },
        region_roles: %Schema{
          type: :object,
          maxProperties: 32,
          additionalProperties: %Schema{type: :string, nullable: true, maxLength: 128},
          description:
            "merged into the mapping: Railway region → KET_ROLES value (all, or a comma list of edge, api, " <>
              "query, ai, scripts, jobs, state); null or an empty string removes the region (it runs all)"
        },
        primary_region: %Schema{
          type: :string,
          nullable: true,
          maxLength: 64,
          description: "the region the app DB lives in; null goes back to the default"
        },
        preset: %Schema{
          type: :string,
          enum: ["edge"],
          description: "edge: map every region outside the primary one to edge,api,ai,scripts"
        },
        preset_regions: %Schema{
          type: :array,
          maxItems: 32,
          items: %Schema{type: :string, maxLength: 64},
          description: "the regions the preset maps (default: every listed region)"
        },
        restart: %Schema{
          type: :boolean,
          description:
            "restart replicas now: restarts the latest deployment of Ket's service through the Railway " <>
              "connection so every replica starts with its new roles (default false: they apply on the next start)"
        }
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.RolesSchemas
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayRolesUpdateOutput",
      type: :object,
      properties:
        Map.put(RolesSchemas.view_properties(), :restart, %Schema{
          type: :object,
          nullable: true,
          description: "the restart sent after the change committed (null when not asked)",
          properties: %{
            deployment_id: %Schema{type: :string},
            state: %Schema{type: :string, enum: ["requested"]}
          }
        })
    })
  end

  use Ket.Op,
    name: "railway_roles.update",
    summary: "Set Railway region roles and the primary region",
    description: """
    Changes which Ket roles each Railway region runs. region_roles is merged into the mapping (region → KET_ROLES
    value: all, or a comma list of edge, api, query, ai, scripts, jobs, state; null removes a region, which then
    runs all); primary_region sets where the app DB lives (null: back to the default). preset edge maps every
    region outside the primary one (or preset_regions) to edge,api,ai,scripts, the hot paths that need no nearby
    database. Roles apply when each replica starts; restart true restarts Ket's latest deployment through the
    Railway connection right after the change (conflict when not on Railway or not connected). Returns the new
    view with far-region warnings. Nodes with KET_ROLES set keep theirs. Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/orgs/:org_id/admin/railway/roles"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          primary_region: "europe-west4-drams3a",
          preset: "edge",
          restart: true
        },
        output:
          %{"us-west2" => "edge,api,ai,scripts"}
          |> RolesSchemas.example([])
          |> Map.put(:restart, %{
            deployment_id: "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d",
            state: "requested"
          }),
        note: "the edge preset outside Europe, replicas restarted"
      }
    ]

  # the Railway lookup runs before (outside) the Op's transaction; nothing is stored when it fails
  @impl true
  def prepare(_actor, input, opts) do
    if input.restart == true do
      with {:ok, target} <- Roles.restart_target(),
           do: {:ok, Keyword.put(opts, :railway_restart, target)}
    else
      {:ok, opts}
    end
  end

  @impl true
  def run(_actor, input, opts) do
    with {:ok, target} <- target(input, opts),
         {:ok, view, changes} <- Roles.update(attrs(input, opts)) do
      {:ok, Map.put(view, :restart, requested(target)), restart_changes(changes, target)}
    end
  end

  # the restart goes out once the change committed
  defp requested(nil), do: nil

  defp requested(target) do
    Ket.Repo.after_commit(fn -> restart(target) end)
    %{deployment_id: target.deployment_id, state: "requested"}
  end

  defp restart_changes(changes, nil), do: changes
  defp restart_changes(changes, t), do: Map.put(changes, :restart, [nil, t.deployment_id])

  defp target(%{restart: true}, opts) do
    case opts[:railway_restart] do
      nil -> Roles.restart_target()
      t -> {:ok, t}
    end
  end

  defp target(_input, _opts), do: {:ok, nil}

  defp restart(target) do
    case Roles.restart(target) do
      :ok -> :ok
      {:error, e} -> Logger.warning("Railway: replicas not restarted: #{e.message}")
    end
  end

  defp attrs(input, opts) do
    base = %{
      region_roles: input.region_roles,
      preset: input.preset,
      preset_regions: input.preset_regions
    }

    cond do
      input.primary_region != nil -> Map.put(base, :primary_region, input.primary_region)
      :primary_region in (opts[:nulls] || []) -> Map.put(base, :primary_region, nil)
      true -> base
    end
  end
end
