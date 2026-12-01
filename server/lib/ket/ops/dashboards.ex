defmodule Ket.Ops.Dashboards.Dashboard do
  @moduledoc false
  # the saved dashboard (`dsh_`) and the shared schemas of `dashboards.*` (02 §10.9, §15)
  require OpenApiSpex
  alias Ket.Insights.{Dashboards, Views}
  alias Ket.Ops.Dashboards.ViewShape
  alias Ket.Ops.Icon
  alias OpenApiSpex.Schema

  @doc false
  # R-19 `resource_key`: the name of the dashboard `input.id` names (nil when there is none)
  def name_of(input, target) do
    case Dashboards.get(target.project_id, input.id) do
      {:ok, d} -> d.name
      _ -> nil
    end
  end

  @doc false
  def tile_schema,
    do: %Schema{
      type: :object,
      description: """
      a tile: {"id"?, "type": "insight"|"text"|"stat"|"view"|"query"|"widget", "insight_id"?: "ins_…" (insight,
      stat, view), "text"?: markdown (text), "query"?: an insight query (query), "widget"?: a dashboards.widgets
      key and "config"?: {...} (widget), "lock"?: {"range"?, "interval"?}, "title"?, "w"?: 1..12 (twelfths of the
      width), "h"?: 1..8 (rows), "viz"?: {...}}
      """,
      additionalProperties: true
    }

  @doc false
  def variables_schema,
    do: %Schema{
      type: :object,
      additionalProperties: true,
      description: """
      dashboard-level variables every tile gets: "range" (e.g. "7d"), "date_from"/"date_to" (dates), "interval"
      (minute..year), "filters" (list), "params" (SQL insight params by name)
      """
    }

  @doc false
  def id_schema, do: %Schema{type: :string, description: "`dsh_` id"}

  @doc false
  def project_schema, do: %Schema{type: :string, description: "Project id (`prj_...`)"}

  OpenApiSpex.schema(%{
    title: "Dashboard",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`dsh_` id"},
      project_id: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      tiles: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
      hidden_tiles: %Schema{
        type: :integer,
        description: "tiles left out because the caller may not read their data"
      },
      variables: %Schema{type: :object, additionalProperties: true},
      icon: Icon.schema(),
      created_by: %Schema{type: :string, nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @fields [:id, :project_id, :name, :description, :tiles, :variables, :icon, :created_by]

  @doc false
  # tiles whose data the caller may not read are left out and counted (15 §5.3)
  def render(d, actor, target), do: render(d, ViewShape.visibility(actor, target))

  @doc false
  def render(d, visible?) do
    {shown, hidden} = Enum.split_with(d.tiles, visible?)

    d
    |> Map.take(@fields)
    |> Map.merge(%{
      tiles: shown,
      hidden_tiles: length(hidden),
      created_at: d.inserted_at,
      updated_at: d.updated_at
    })
  end

  @doc false
  # a write of the whole tile list keeps the tiles the caller cannot see at their old positions (15 §5.3)
  def keep_hidden(tiles, old_tiles, actor, target),
    do:
      Views.merge_hidden(
        tiles |> Jason.encode!() |> Jason.decode!(),
        old_tiles,
        ViewShape.visibility(actor, target)
      )

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: "dsh_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Growth",
          description: "Weekly growth review",
          tiles: [
            %{
              "id" => "t1a2b3c4d",
              "type" => "insight",
              "insight_id" => "ins_01h455vb4pex5vsknk084sn02q",
              "w" => 6,
              "h" => 3
            },
            %{"id" => "t5e6f7a8b", "type" => "text", "text" => "## Notes", "w" => 6, "h" => 2}
          ],
          hidden_tiles: 0,
          variables: %{"range" => "30d", "interval" => "day"},
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        overrides
      )

  @doc false
  # the audit diff of an update: the changed fields, old → new
  def diff(old, new, fields),
    do: Map.new(fields, fn k -> {k, [Map.get(old, k), Map.get(new, k)]} end)
end

defmodule Ket.Ops.Dashboards.IdInput do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Dashboards.Dashboard

  OpenApiSpex.schema(%{
    title: "DashboardsIdInput",
    type: :object,
    properties: %{project_id: Dashboard.project_schema(), id: Dashboard.id_schema()},
    required: [:project_id, :id],
    additionalProperties: false
  })
end

defmodule Ket.Ops.Dashboards.Create do
  @moduledoc "Op `dashboards.create` (02 §15)."

  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.Dashboard
  alias Ket.Ops.Icon
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsCreateInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 1000},
        tiles: %Schema{type: :array, maxItems: 50, items: Dashboard.tile_schema()},
        variables: Dashboard.variables_schema(),
        icon: Icon.input()
      },
      required: [:project_id, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.create",
    summary: "Create a dashboard",
    description: """
    Creates a dashboard of the project: a name, optional tiles (insight, stat and view tiles name a saved
    insight; text tiles hold markdown; `w` is the width in twelfths, `h` the height in rows) and dashboard-level
    variables (date range, interval, filters, SQL params) that apply to every tile, and an optional icon.
    """,
    permission: "insights:write",
    resource_key: {:dashboard, :name},
    scope: :project,
    input: Input,
    output: Dashboard,
    http: {:post, "/api/v1/projects/:project_id/dashboards"},
    risk: :write,
    toolset: :insights,
    undo: {:inverse, "dashboards.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Growth",
          description: "Weekly growth review",
          tiles: [
            %{type: "insight", insight_id: "ins_01h455vb4pex5vsknk084sn02q"},
            %{type: "text", text: "## Notes"}
          ],
          variables: %{range: "30d", interval: "day"}
        },
        output: Dashboard.example(),
        note: "a dashboard with a chart and a note"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    project_id = opts[:target].project_id

    with {:ok, icon} <- Icon.attrs(input, opts),
         attrs = input |> Ket.Op.params() |> Map.drop([:project_id, :icon]) |> Map.merge(icon),
         {:ok, d} <- Dashboards.create(project_id, attrs, actor.id) do
      {:ok, Dashboard.render(d, actor, opts[:target]), %{name: [nil, d.name]}}
    end
  end
end

defmodule Ket.Ops.Dashboards.Update do
  @moduledoc "Op `dashboards.update` (02 §15)."

  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.Dashboard
  alias Ket.Ops.Icon
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsUpdateInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        id: Dashboard.id_schema(),
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 1000},
        tiles: %Schema{type: :array, maxItems: 50, items: Dashboard.tile_schema()},
        variables: Dashboard.variables_schema(),
        icon: Icon.input(),
        expected_updated_at: %Schema{
          type: :string,
          format: :"date-time",
          description: "the updated_at last read: a dashboard changed since is refused (conflict)"
        }
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.update",
    summary: "Update a dashboard",
    description: """
    Changes a dashboard's name, description, icon (null removes it), tiles (the whole list, in layout order) or
    variables; fields not passed are kept. dashboards.add_tile, dashboards.remove_tile and dashboards.layout_update change one part.
    `expected_updated_at` makes the write conditional: a dashboard changed since that read fails with conflict.
    """,
    permission: "insights:write",
    resource_key: {:dashboard, {Ket.Ops.Dashboards.Dashboard, :name_of}},
    scope: :project,
    input: Input,
    output: Dashboard,
    http: {:patch, "/api/v1/projects/:project_id/dashboards/:id"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "dsh_01h455vb4pex5vsknk084sn02q",
          name: "Growth"
        },
        output: Dashboard.example(),
        note: "rename"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    project_id = opts[:target].project_id

    with {:ok, icon} <- Icon.attrs(input, opts),
         attrs =
           input |> Ket.Op.params() |> Map.drop([:project_id, :id, :icon]) |> Map.merge(icon),
         {:ok, old} <- Dashboards.get(project_id, input.id),
         :ok <- renamable(actor, input.name, opts[:target]),
         attrs = with_hidden(attrs, old, actor, opts[:target]),
         {:ok, d} <- Dashboards.update(project_id, input.id, attrs) do
      {:ok, Dashboard.render(d, actor, opts[:target]),
       Dashboard.diff(old, d, Map.keys(attrs) -- [:expected_updated_at])}
    end
  end

  defp with_hidden(%{tiles: tiles} = attrs, old, actor, target) when is_list(tiles),
    do: %{attrs | tiles: Dashboard.keep_hidden(tiles, old.tiles, actor, target)}

  defp with_hidden(attrs, _old, _actor, _target), do: attrs

  # R-19: a key matched to some names cannot rename a dashboard out of its reach
  defp renamable(_actor, nil, _target), do: :ok

  defp renamable(actor, name, target) do
    if Ket.Authz.key_allowed?(actor, "insights:write", target, {"dashboard", name}),
      do: :ok,
      else: {:error, Ket.Error.new(:forbidden, "the key's grants do not cover name #{name}")}
  end
end

defmodule Ket.Ops.Dashboards.Delete do
  @moduledoc "Op `dashboards.delete` (02 §15)."

  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.{Dashboard, IdInput}

  use Ket.Op,
    name: "dashboards.delete",
    summary: "Delete a dashboard",
    description:
      "Deletes a dashboard. Its insights stay: tiles only point at saved insights, which are not deleted.",
    permission: "insights:write",
    resource_key: {:dashboard, {Ket.Ops.Dashboards.Dashboard, :name_of}},
    scope: :project,
    input: IdInput,
    output: Dashboard,
    http: {:delete, "/api/v1/projects/:project_id/dashboards/:id"},
    risk: :destructive,
    toolset: :insights,
    undo: :soft_delete,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "dsh_01h455vb4pex5vsknk084sn02q"
        },
        output: Dashboard.example(),
        note: "delete"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, d} <- Dashboards.delete(opts[:target].project_id, input.id),
         do: {:ok, Dashboard.render(d, actor, opts[:target]), %{deleted_at: [nil, d.deleted_at]}}
  end
end

defmodule Ket.Ops.Dashboards.Get do
  @moduledoc "Op `dashboards.get` (02 §15)."

  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.{Dashboard, IdInput}

  use Ket.Op,
    name: "dashboards.get",
    summary: "Get a dashboard",
    description: """
    Returns one dashboard of the project with its tiles and variables; run each tile's insight with insights.run.
    Tiles whose data the caller may not read are left out and counted in hidden_tiles.
    """,
    permission: "insights:read",
    resource_key: {:dashboard, {Ket.Ops.Dashboards.Dashboard, :name_of}},
    scope: :project,
    input: IdInput,
    output: Dashboard,
    http: {:get, "/api/v1/projects/:project_id/dashboards/:id"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "dsh_01h455vb4pex5vsknk084sn02q"
        },
        output: Dashboard.example(),
        note: "one dashboard"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, d} <- Dashboards.get(opts[:target].project_id, input.id),
         do: {:ok, Dashboard.render(d, actor, opts[:target])}
  end
end

defmodule Ket.Ops.Dashboards.List do
  @moduledoc "Op `dashboards.list` (02 §15)."

  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.{Dashboard, ViewShape}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "DashboardsListInput",
      type: :object,
      properties:
        Map.put(Page.search_input("name or description"), :project_id, Dashboard.project_schema()),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "DashboardsListOutput",
      type: :object,
      properties: %{
        dashboards: %Schema{type: :array, items: Dashboard},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "dashboards.list",
    summary: "List dashboards",
    description: """
    Lists the project's dashboards with their tiles, newest first, `limit` per page (default 50); pass `next` as
    `after` for the following page. `q` searches name and description; `total` counts the matches.
    """,
    permission: "insights:read",
    resource_key: {:dashboard, :list},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/dashboards"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{dashboards: [Dashboard.example()], next: nil, total: 1},
        note: "the project's dashboards"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, {rows, next, total}} <- Dashboards.page(t.project_id, Page.opts(input)) do
      # R-19: a key whose grants match dashboard names sees only those
      rows = Ket.Authz.filter_keys(actor, "insights:read", t, "dashboard", rows, & &1.name)
      visible? = ViewShape.visibility(actor, t)

      {:ok,
       %{
         dashboards: Enum.map(rows, &Dashboard.render(&1, visible?)),
         next: next,
         total: Page.total(actor, total)
       }}
    end
  end
end

defmodule Ket.Ops.Dashboards.AddTile do
  @moduledoc "Op `dashboards.add_tile` (02 §15)."

  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.Dashboard
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsAddTileInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        id: Dashboard.id_schema(),
        tile: Dashboard.tile_schema(),
        index: %Schema{
          type: :integer,
          minimum: 0,
          description: "position in the layout (default: the end)"
        }
      },
      required: [:project_id, :id, :tile],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.add_tile",
    summary: "Add a tile to a dashboard",
    description: """
    Adds one tile to a dashboard, at the end or at `index`: an insight, stat or view tile naming a saved insight
    of the project, or a markdown text tile. A tile without `id` gets one.
    """,
    permission: "insights:write",
    resource_key: {:dashboard, {Ket.Ops.Dashboards.Dashboard, :name_of}},
    scope: :project,
    input: Input,
    output: Dashboard,
    http: {:post, "/api/v1/projects/:project_id/dashboards/:id/tiles"},
    risk: :write,
    toolset: :insights,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "dsh_01h455vb4pex5vsknk084sn02q",
          tile: %{type: "text", text: "## Notes"}
        },
        output: Dashboard.example(),
        note: "add a note"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, d, tile} <-
           Dashboards.add_tile(opts[:target].project_id, input.id, input.tile, input.index),
         do: {:ok, Dashboard.render(d, actor, opts[:target]), %{tile: [nil, tile]}}
  end
end

defmodule Ket.Ops.Dashboards.RemoveTile do
  @moduledoc "Op `dashboards.remove_tile` (02 §15)."

  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.Dashboard
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsRemoveTileInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        id: Dashboard.id_schema(),
        tile_id: %Schema{type: :string, maxLength: 32, description: "the tile's `id`"}
      },
      required: [:project_id, :id, :tile_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.remove_tile",
    summary: "Remove a tile from a dashboard",
    description:
      "Removes one tile from a dashboard; the insight it showed stays saved. Undo with dashboards.add_tile.",
    permission: "insights:write",
    resource_key: {:dashboard, {Ket.Ops.Dashboards.Dashboard, :name_of}},
    scope: :project,
    input: Input,
    output: Dashboard,
    http: {:delete, "/api/v1/projects/:project_id/dashboards/:id/tiles/:tile_id"},
    risk: :write,
    toolset: :insights,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "dsh_01h455vb4pex5vsknk084sn02q",
          tile_id: "t9c0d1e2f"
        },
        output: Dashboard.example(),
        note: "remove a tile"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    project_id = opts[:target].project_id

    with {:ok, old} <- Dashboards.get(project_id, input.id),
         {:ok, d} <- Dashboards.remove_tile(project_id, input.id, input.tile_id) do
      {:ok, Dashboard.render(d, actor, opts[:target]),
       %{tile: [Enum.find(old.tiles, &(&1["id"] == input.tile_id)), nil]}}
    end
  end
end

defmodule Ket.Ops.Dashboards.LayoutUpdate do
  @moduledoc "Op `dashboards.layout_update` (02 §15)."

  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.Dashboard
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsLayoutUpdateInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        id: Dashboard.id_schema(),
        layout: %Schema{
          type: :array,
          maxItems: 50,
          description: "every tile once, in the new order: [{id, w?, h?}]",
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              w: %Schema{type: :integer, minimum: 1, maximum: 12},
              h: %Schema{type: :integer, minimum: 1, maximum: 8}
            },
            required: [:id]
          }
        }
      },
      required: [:project_id, :id, :layout],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.layout_update",
    summary: "Reorder and resize a dashboard's tiles",
    description: """
    Sets the layout of a dashboard: `layout` names every tile once, in the new order, with an optional new width
    (`w`, twelfths) and height (`h`, rows). Tile contents are unchanged; tiles the caller may not see (left out of
    dashboards.get) keep their place.
    """,
    permission: "insights:write",
    resource_key: {:dashboard, {Ket.Ops.Dashboards.Dashboard, :name_of}},
    scope: :project,
    input: Input,
    output: Dashboard,
    http: {:put, "/api/v1/projects/:project_id/dashboards/:id/layout"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "dsh_01h455vb4pex5vsknk084sn02q",
          layout: [%{id: "t1a2b3c4d", w: 6}, %{id: "t5e6f7a8b"}]
        },
        output: Dashboard.example(),
        note: "resize the first tile"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    project_id = opts[:target].project_id

    with {:ok, old} <- Dashboards.get(project_id, input.id),
         layout =
           input.layout
           |> Dashboard.keep_hidden(old.tiles, actor, opts[:target])
           |> Enum.map(&Map.take(&1, ~w(id w h))),
         {:ok, d} <- Dashboards.layout(project_id, input.id, layout) do
      {:ok, Dashboard.render(d, actor, opts[:target]), Dashboard.diff(old, d, [:tiles])}
    end
  end
end

defmodule Ket.Ops.Dashboards.VariablesUpdate do
  @moduledoc "Op `dashboards.variables_update` (02 §10.9, §15)."

  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.Dashboard

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsVariablesUpdateInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        id: Dashboard.id_schema(),
        variables: Dashboard.variables_schema()
      },
      required: [:project_id, :id, :variables],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.variables_update",
    summary: "Set a dashboard's variables",
    description: """
    Replaces a dashboard's saved variables, the defaults every viewer starts from: `range` or `date_from`/
    `date_to`, `interval`, `filters` and SQL `params`. AST tiles take the date range and interval; SQL tiles get
    them as {date_from}, {date_to}, {interval}, {filters} and their declared params.
    """,
    permission: "insights:write",
    resource_key: {:dashboard, {Ket.Ops.Dashboards.Dashboard, :name_of}},
    scope: :project,
    input: Input,
    output: Dashboard,
    http: {:put, "/api/v1/projects/:project_id/dashboards/:id/variables"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "dsh_01h455vb4pex5vsknk084sn02q",
          variables: %{range: "30d", interval: "day"}
        },
        output: Dashboard.example(),
        note: "last 30 days by day"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    project_id = opts[:target].project_id

    with {:ok, old} <- Dashboards.get(project_id, input.id),
         {:ok, d} <- Dashboards.variables(project_id, input.id, input.variables) do
      {:ok, Dashboard.render(d, actor, opts[:target]), Dashboard.diff(old, d, [:variables])}
    end
  end
end
