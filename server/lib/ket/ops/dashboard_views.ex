defmodule Ket.Ops.Dashboards.ViewShape do
  @moduledoc false
  # the effective layout of a view (15 §5.3) and the helpers the `dashboards.view*` Ops share
  require OpenApiSpex
  alias Ket.Insights.{ObsTiles, Saved, Views, Widgets}
  alias Ket.Ops.Dashboards.Dashboard
  alias OpenApiSpex.Schema

  @obs_types ObsTiles.types()

  OpenApiSpex.schema(%{
    title: "DashboardView",
    type: :object,
    properties: %{
      view_key: %Schema{type: :string, description: "the view (`overview`, `web`, `ai`, ...)"},
      name: %Schema{type: :string},
      shape: %Schema{
        type: :string,
        enum: ["page", "band"],
        description: "page: the whole page; band: at most 2 rows of tiles above an area's list"
      },
      source: %Schema{
        type: :string,
        enum: ["personal", "project", "default"],
        description:
          "whose layout this is: the caller's own, the project's shared one, or Ket's default"
      },
      id: %Schema{
        type: :string,
        nullable: true,
        description: "the `dsh_` row (null for the default)"
      },
      tiles: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
      variables: %Schema{type: :object, additionalProperties: true},
      version: %Schema{type: :integer, description: "the version of Ket's default layout"},
      base_version: %Schema{
        type: :integer,
        nullable: true,
        description: "the default version the row was copied from"
      },
      update_available: %Schema{
        type: :boolean,
        description: "Ket ships a newer default than the row was copied from"
      },
      hidden_tiles: %Schema{
        type: :integer,
        description: "tiles left out because the caller may not read their data"
      },
      project_customized: %Schema{
        type: :boolean,
        description: "the project has a shared layout (a reset to default removes it)"
      },
      updated_at: %Schema{type: :string, format: :"date-time", nullable: true},
      default: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "with include_default: Ket's default layout {version, tiles, variables} (visible tiles)"
      }
    }
  })

  @doc false
  def view_key_schema,
    do: %Schema{
      type: :string,
      description:
        "the view: overview, web, ai, ai_spend, revenue (pages); reliability, releases, feedback, experiments, flags (bands)"
    }

  @doc false
  def scope_schema(desc),
    do: %Schema{type: :string, enum: ["personal", "project"], description: desc}

  @doc false
  # the member the caller acts for (an agent or MCP token: the member behind it); nil for keys and scripts
  def member_id(%{kind: :member, id: id}), do: id
  def member_id(%{kind: k, on_behalf_of: m}) when k in [:mcp, :agent], do: m
  def member_id(_actor), do: nil

  @doc false
  def scope("project"), do: :project
  def scope(_), do: :personal

  @doc false
  # the shared row needs insights:admin (15 §5.3); a personal one only the Op's insights:read
  def may_write(_actor, :personal, _target), do: :ok

  def may_write(actor, :project, target) do
    if Ket.Authz.can?(actor, "insights:admin", target),
      do: :ok,
      else:
        {:error,
         Ket.Error.new(:forbidden, "changing the project's shared layout needs insights:admin")}
  end

  @doc false
  # `visible?(tile)`: a widget tile needs one of its widget's permissions; a SQL tile (an inline SQL query or a
  # saved SQL insight) sql:read and pii:read (raw rows, OD-26); every other tile is an insight read, which the Op
  # already checked (15 §5.3)
  def visibility(actor, target) do
    perms = Widgets.all() |> Enum.flat_map(& &1.permissions) |> Enum.uniq()
    missing = Ket.Authz.missing(actor, ["sql:read", "pii:read", "analytics:read" | perms], target)
    sql_hidden? = sql_hidden(actor, missing, target)

    fn t ->
      case perms(t) do
        [] -> t["type"] != "widget" and not sql_hidden?.(t)
        ps -> Enum.any?(ps, &(&1 not in missing))
      end
    end
  end

  # scripts pass on their granted sql:read (they never hold specials, `Ket.Ops.Sql.Schemas.rows_allowed/2`)
  defp sql_hidden(actor, missing, target) do
    if "sql:read" not in missing and (actor.kind == :script or "pii:read" not in missing) do
      fn _ -> false end
    else
      ids = target.project_id |> Saved.list("sql") |> MapSet.new(& &1.id)

      &(match?(%{"type" => "query", "query" => %{"kind" => "sql"}}, &1) or
          MapSet.member?(ids, &1["insight_id"]))
    end
  end

  defp perms(%{"type" => "widget"} = t), do: Widgets.permissions(t["widget"], t["config"] || %{})
  # the observability tiles read telemetry through obs.tile (analytics:read)
  defp perms(%{"type" => t}) when t in @obs_types, do: ["analytics:read"]
  defp perms(_t), do: []

  @doc false
  # `Views.content/1` in an environment: Ket's own web layout shows the Cap block only where Cap data can exist
  def content(layout, target) do
    c = Views.content(layout)
    if layout.row, do: c, else: %{c | tiles: used(c.tiles, target)}
  end

  defp used(tiles, target) do
    if Enum.any?(tiles, &cap?/1) and not Ket.Integrations.any_enabled?(target, ["cap"]),
      do: Enum.reject(tiles, &cap?/1),
      else: tiles
  end

  defp cap?(tile), do: tile["widget"] == "cap.overview"

  @doc false
  def render(layout, actor, target, include_default \\ false) do
    %{tiles: tiles, variables: vars} = content(layout, target)
    d = layout.default
    visible? = visibility(actor, target)
    {shown, hidden} = Enum.split_with(tiles, visible?)
    row = layout.row
    base = row && row.base_version

    out = %{
      view_key: layout.key,
      name: d.name,
      shape: d.shape,
      source: to_string(layout.source),
      id: row && row.id,
      tiles: shown,
      variables: vars,
      version: d.version,
      base_version: base,
      update_available: is_integer(base) and base < d.version,
      hidden_tiles: length(hidden),
      project_customized: layout.project_row != nil,
      updated_at: row && row.updated_at
    }

    if include_default,
      do:
        Map.put(out, :default, %{
          version: d.version,
          tiles: d.tiles |> used(target) |> Enum.filter(visible?),
          variables: d.variables
        }),
      else: out
  end

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          view_key: "overview",
          name: "Overview",
          shape: "page",
          source: "project",
          id: "dsh_01h455vb4pex5vsknk084sn02q",
          tiles: [
            %{
              "id" => "kpis",
              "type" => "widget",
              "widget" => "kpi_strip",
              "config" => %{"metrics" => ["events", "ai_requests", "ai_spend"]},
              "w" => 12,
              "h" => 4
            },
            %{
              "id" => "t1a2b3c4",
              "type" => "insight",
              "insight_id" => "ins_01h455vb4pex5vsknk084sn02q",
              "w" => 6,
              "h" => 3
            }
          ],
          variables: %{"range" => "7d"},
          version: 1,
          base_version: 1,
          update_available: false,
          hidden_tiles: 0,
          project_customized: true,
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        overrides
      )

  @doc false
  def tiles_audit(tiles), do: Enum.map(tiles, &Map.take(&1, ~w(id type widget insight_id w h)))

  @doc false
  def tile_schema, do: Dashboard.tile_schema()
end

defmodule Ket.Ops.Dashboards.Views do
  @moduledoc "Op `dashboards.views` (15 §5.3, §9)."

  alias Ket.Insights.Views
  alias Ket.Ops.Dashboards.ViewShape
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsViewsInput",
      type: :object,
      properties: %{project_id: Dashboard.project_schema()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DashboardsViewsOutput",
      type: :object,
      properties: %{
        views: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              view_key: %Schema{type: :string},
              name: %Schema{type: :string},
              shape: %Schema{type: :string, enum: ["page", "band"]},
              source: %Schema{type: :string, enum: ["personal", "project", "default"]},
              version: %Schema{type: :integer},
              update_available: %Schema{type: :boolean},
              project_customized: %Schema{type: :boolean},
              updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "dashboards.views",
    summary: "List the views",
    description: """
    Lists the project's views (built-in pages whose layout is a dashboard: the Overview, web analytics, AI, AI
    spend and revenue pages, and the bands above the issues, releases, feedback, experiments and flags lists) with
    their `shape` (page or band), whose layout the caller sees (`source`: personal, project or default) and
    whether Ket ships a newer default layout. Read one with dashboards.view.
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/views"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{
          views: [
            %{
              view_key: "overview",
              name: "Overview",
              shape: "page",
              source: "default",
              version: 1,
              update_available: false,
              project_customized: false,
              updated_at: nil
            }
          ]
        },
        note: "the Overview, not customized"
      }
    ]

  @impl true
  def run(actor, _input, opts) do
    t = opts[:target]

    views =
      for key <- Views.keys() do
        {:ok, layout} = Views.resolve(t.project_id, key, ViewShape.member_id(actor))

        layout
        |> ViewShape.render(actor, t)
        |> Map.take([
          :view_key,
          :name,
          :shape,
          :source,
          :version,
          :update_available,
          :project_customized
        ])
        |> Map.put(:updated_at, layout.row && layout.row.updated_at)
      end

    {:ok, %{views: views}}
  end
end

defmodule Ket.Ops.Dashboards.View do
  @moduledoc "Op `dashboards.view` (15 §5.3, §9)."

  alias Ket.Insights.Views
  alias Ket.Ops.Dashboards.ViewShape
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.{Dashboard, ViewShape}

    OpenApiSpex.schema(%{
      title: "DashboardsViewInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        view_key: ViewShape.view_key_schema(),
        include_default: %Schema{
          type: :boolean,
          description: "also return Ket's default layout (to review a newer default)"
        }
      },
      required: [:project_id, :view_key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.view",
    summary: "Get a view's layout",
    description: """
    Returns the layout the caller sees for a view such as the Overview (`overview`): their personal layout, else
    the project's shared one, else Ket's default (`source`). Tiles are dashboard tiles (`widget` tiles draw a
    built-in block from dashboards.widgets, `query` tiles an inline insight query); tiles whose data the caller
    may not read are left out and counted in `hidden_tiles`. A `band` view (shape) holds at most 2 rows of tiles.
    Change it with dashboards.view_save.
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: ViewShape,
    http: {:get, "/api/v1/projects/:project_id/views/:view_key"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", view_key: "overview"},
        output: ViewShape.example(),
        note: "the project's shared Overview"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, layout} <- Views.resolve(t.project_id, input.view_key, ViewShape.member_id(actor)),
         do: {:ok, ViewShape.render(layout, actor, t, input.include_default == true)}
  end
end

defmodule Ket.Ops.Dashboards.ViewSave do
  @moduledoc "Op `dashboards.view_save` (15 §5.3, §5.7, §9)."

  alias Ket.Error
  alias Ket.Insights.{Dashboards, Views}
  alias Ket.Ops.Dashboards.ViewShape
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.{Dashboard, ViewShape}

    OpenApiSpex.schema(%{
      title: "DashboardsViewSaveInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        view_key: ViewShape.view_key_schema(),
        scope:
          ViewShape.scope_schema(
            "personal: the caller's own layout; project: the shared layout everyone sees (insights:admin)"
          ),
        tiles: %Schema{type: :array, maxItems: 50, items: Dashboard.tile_schema()},
        variables: Dashboard.variables_schema(),
        from_dashboard_id: %Schema{
          type: :string,
          description: "copy this dashboard's tiles and variables instead (\"Use as Overview\")"
        },
        restore_id: %Schema{
          type: :string,
          description:
            "the `id` of a layout of this scope that dashboards.view_reset removed: puts it back whole (undo)"
        },
        base_version: %Schema{
          type: :integer,
          minimum: 1,
          description:
            "the default version the layout now follows (after reviewing a newer default)"
        },
        expected_updated_at: %Schema{
          type: :string,
          format: :"date-time",
          description:
            "the updated_at last read of that scope's layout: a newer change fails with conflict"
        }
      },
      required: [:project_id, :view_key, :scope],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.view_save",
    summary: "Save a view's layout",
    description: """
    Saves the tiles (the whole list, in layout order) and variables of a view such as the Overview, for the caller
    (`scope: personal`) or for everyone in the project (`scope: project`, needs insights:admin; it also drops the
    caller's personal layout). `from_dashboard_id` copies a dashboard instead ("Use as Overview"). Tiles the
    caller may not see stay where they were. `restore_id` puts back a layout a reset removed (with the tiles the
    caller could not see). Returns the layout the caller now sees.
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: ViewShape,
    http: {:put, "/api/v1/projects/:project_id/views/:view_key"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          view_key: "overview",
          scope: "project",
          tiles: [
            %{type: "widget", widget: "kpi_strip", id: "kpis", w: 12, h: 4},
            %{type: "insight", insight_id: "ins_01h455vb4pex5vsknk084sn02q"}
          ]
        },
        output: ViewShape.example(),
        note: "the shared Overview with the KPIs and a saved insight"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    scope = ViewShape.scope(input.scope)
    member = ViewShape.member_id(actor)

    owner = if scope == :personal, do: member

    with :ok <- ViewShape.may_write(actor, scope, t),
         {:ok, attrs} <- attrs(t.project_id, input, owner, member),
         visible? = visibility(input, actor, t),
         {:ok, row, before} <-
           Views.save(t.project_id, input.view_key, scope, member, attrs, visible?),
         {:ok, layout} <- Views.resolve(t.project_id, input.view_key, member) do
      {:ok, ViewShape.render(layout, actor, t),
       %{
         scope: [nil, input.scope],
         tiles: [ViewShape.tiles_audit(before), ViewShape.tiles_audit(row.tiles)]
       }}
    end
  end

  # a restored layout is whole: nothing to put back
  defp visibility(%{restore_id: id}, _actor, _target) when is_binary(id), do: fn _ -> true end
  defp visibility(_input, actor, target), do: ViewShape.visibility(actor, target)

  defp attrs(project_id, input, owner, member) do
    case Enum.filter([:tiles, :from_dashboard_id, :restore_id], &Map.get(input, &1)) do
      [:tiles] ->
        {:ok, own(input)}

      [:from_dashboard_id] ->
        copy(project_id, input, member)

      [:restore_id] ->
        restore(project_id, input, owner)

      _ ->
        {:error, Error.new(:invalid_input, "pass one of tiles, from_dashboard_id or restore_id")}
    end
  end

  defp copy(project_id, input, member) do
    with {:ok, d} <- Dashboards.get(project_id, input.from_dashboard_id, member),
         do: {:ok, Map.merge(own(input), %{tiles: d.tiles, variables: d.variables})}
  end

  defp restore(project_id, input, owner) do
    case Dashboards.removed_view_row(project_id, input.view_key, owner, input.restore_id) do
      nil ->
        {:error, Error.new(:not_found, "no removed layout #{input.restore_id} of that scope")}

      row ->
        {:ok,
         Map.merge(own(input), %{
           tiles: row.tiles,
           variables: row.variables,
           base_version: row.base_version || 1
         })}
    end
  end

  defp own(input),
    do:
      input
      |> Ket.Op.params()
      |> Map.take([:tiles, :variables, :base_version, :expected_updated_at])
end

defmodule Ket.Ops.Dashboards.ViewReset do
  @moduledoc "Op `dashboards.view_reset` (15 §5.3, §9)."

  alias Ket.Insights.Views
  alias Ket.Ops.Dashboards.ViewShape

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.{Dashboard, ViewShape}

    OpenApiSpex.schema(%{
      title: "DashboardsViewResetInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        view_key: ViewShape.view_key_schema(),
        scope:
          ViewShape.scope_schema(
            "personal: drop the caller's own layout; project: drop the shared layout (insights:admin)"
          )
      },
      required: [:project_id, :view_key, :scope],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.view_reset",
    summary: "Reset a view's layout",
    description: """
    Resets a view such as the Overview: `scope: personal` drops the caller's own layout (they see the project's
    shared one again), `scope: project` drops the shared layout (needs insights:admin; everyone without a personal
    layout sees Ket's default). Returns the layout the caller now sees.
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: ViewShape,
    http: {:delete, "/api/v1/projects/:project_id/views/:view_key"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          view_key: "overview",
          scope: "personal"
        },
        output: ViewShape.example(),
        note: "back to the project's shared Overview"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    scope = ViewShape.scope(input.scope)
    member = ViewShape.member_id(actor)

    with :ok <- ViewShape.may_write(actor, scope, t),
         {:ok, old} <- Views.reset(t.project_id, input.view_key, scope, member),
         {:ok, layout} <- Views.resolve(t.project_id, input.view_key, member) do
      {:ok, ViewShape.render(layout, actor, t),
       %{
         scope: [nil, input.scope],
         tiles: [old && ViewShape.tiles_audit(old.tiles), nil]
       }}
    end
  end
end

defmodule Ket.Ops.Dashboards.Widgets do
  @moduledoc "Op `dashboards.widgets` (15 §5.1, §9)."

  alias Ket.Insights.Widgets
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsWidgetsInput",
      type: :object,
      properties: %{project_id: Dashboard.project_schema()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DashboardsWidgetsOutput",
      type: :object,
      properties: %{
        widgets: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{type: :string},
              area: %Schema{type: :string},
              w: %Schema{type: :integer, description: "default width in twelfths"},
              h: %Schema{type: :integer, description: "default height in rows"},
              permissions: %Schema{
                type: :array,
                items: %Schema{type: :string},
                description: "a viewer needs one of them"
              },
              config: %Schema{
                type: :object,
                additionalProperties: true,
                description: "JSON schema of the tile's config"
              },
              available: %Schema{type: :boolean, description: "the caller may read its data"}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "dashboards.widgets",
    summary: "List the widget catalog",
    description: """
    Lists the built-in widgets a dashboard or view tile may draw (`{"type": "widget", "widget": key, "config":
    {...}}`): key, area, default size, the permissions a viewer needs (any one), the config schema, and whether
    the caller may read its data.
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/widgets"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{
          widgets: [
            %{
              key: "events.top",
              area: "events",
              w: 6,
              h: 4,
              permissions: ["events:read"],
              config: %{
                "type" => "object",
                "additionalProperties" => false,
                "properties" => %{
                  "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 50}
                },
                "required" => []
              },
              available: true
            }
          ]
        },
        note: "the catalog"
      }
    ]

  @impl true
  def run(actor, _input, opts) do
    all = Widgets.all()

    missing =
      Ket.Authz.missing(
        actor,
        all |> Enum.flat_map(& &1.permissions) |> Enum.uniq(),
        opts[:target]
      )

    {:ok,
     %{
       widgets:
         Enum.map(
           all,
           &Map.put(&1, :available, Enum.any?(&1.permissions, fn p -> p not in missing end))
         )
     }}
  end
end
