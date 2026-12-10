defmodule Ket.Ops.Dashboards.Templates do
  @moduledoc "Op `dashboards.templates` (21 §7, #410): the shipped dashboard templates."

  alias Ket.Insights.Templates
  alias Ket.Ops.Dashboards.Dashboard
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsTemplatesInput",
      type: :object,
      properties: %{project_id: Dashboard.project_schema()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsTemplatesOutput",
      type: :object,
      properties: %{
        templates: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{type: :string},
              name: %Schema{type: :string},
              description: %Schema{type: :string},
              category: %Schema{type: :string},
              params: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  properties: %{
                    name: %Schema{type: :string},
                    label: %Schema{type: :string},
                    default: %Schema{type: :string},
                    source: %Schema{
                      type: :object,
                      additionalProperties: true,
                      description:
                        "where the param's values come from: {kind: krm_monitor | krm_label, metric?, " <>
                          "label?, multi?}"
                    }
                  }
                },
                description:
                  "values dashboards.create_from_template takes; tiles read them as ${name}"
              },
              variables: Dashboard.variables_schema(),
              live: %Schema{
                type: :object,
                nullable: true,
                additionalProperties: false,
                properties: %{step: %Schema{type: :integer}, window_s: %Schema{type: :integer}},
                description:
                  "a live board: its dashboards are created live with this step and window"
              },
              tiles: %Schema{type: :array, items: Dashboard.tile_schema()}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "dashboards.templates",
    summary: "List the dashboard templates",
    description: """
    Lists the dashboard templates Ket ships (Service overview, Web performance, Mobile performance, Logs
    overview, Ket request traces, AI latency and cost, Collector forwarding health, and the node boards: Fleet,
    Node overview, Containers, GPUs, one per language runtime, Health checks, Ket self): key, name,
    description, category, params (with defaults and, for node boards, where their values come from: monitors
    or label values), the dashboard variables, live (node boards stream) and the tiles.
    dashboards.create_from_template makes a dashboard of one.
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/dashboards/templates"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{
          templates: [
            %{
              key: "logs_overview",
              name: "Logs overview",
              description: "Log volume by severity and service, and the latest errors",
              category: "logs",
              params: [%{name: "service", label: "Service", default: ""}],
              variables: %{"range" => "24h"},
              tiles: [
                %{
                  "type" => "log_volume",
                  "title" => "Volume by severity",
                  "config" => %{"service" => "${service}", "breakdown" => "severity"},
                  "w" => 12,
                  "h" => 3
                }
              ]
            }
          ]
        },
        note: "one template, shortened"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, %{templates: Enum.map(Templates.list(), &view/1)}}

  @doc false
  def view(t),
    do: %{
      key: t["key"],
      name: t["name"],
      description: t["description"],
      category: t["category"],
      params:
        Enum.map(t["params"], &Map.new(&1, fn {k, v} -> {String.to_existing_atom(k), v} end)),
      variables: t["variables"] || %{},
      live: t["live"] && %{step: t["live"]["step"], window_s: t["live"]["window_s"]},
      tiles: t["tiles"]
    }
end

defmodule Ket.Ops.Dashboards.CreateFromTemplate do
  @moduledoc "Op `dashboards.create_from_template` (21 §7, #410)."

  alias Ket.Insights.Templates
  alias Ket.Ops.Dashboards.Dashboard
  alias Ket.Ops.Icon
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsCreateFromTemplateInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        template: %Schema{type: :string, maxLength: 64, description: "a dashboards.templates key"},
        params: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string, maxLength: 1024},
          description:
            "values of the template's params by name (default: the template's defaults)"
        },
        name: %Schema{
          type: :string,
          maxLength: 200,
          description: "the dashboard's name (default: the template's)"
        },
        icon: Icon.input(),
        private: Dashboard.private_schema()
      },
      required: [:project_id, :template],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.create_from_template",
    summary: "Create a dashboard from a template",
    description: """
    Creates a normal dashboard of the project from a shipped template (dashboards.templates): its tiles and
    variables, with the template's params (a service, a page path) stored in the dashboard's variables.params,
    where its tiles read them as ${name}; change them later with dashboards.variables_update. `name` replaces the
    template's name; `private: true` keeps it to the caller.
    """,
    permission: "insights:write",
    scope: :project,
    input: Input,
    output: Dashboard,
    http: {:post, "/api/v1/projects/:project_id/dashboards/templates"},
    risk: :write,
    toolset: :insights,
    undo: {:inverse, "dashboards.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          template: "logs_overview",
          params: %{service: "checkout"}
        },
        output:
          Dashboard.example(%{
            name: "Logs overview",
            description: "Log volume by severity and service, and the latest errors",
            tiles: [
              %{
                "id" => "t1a2b3c4d",
                "type" => "log_volume",
                "title" => "Volume by severity",
                "config" => %{"service" => "${service}", "breakdown" => "severity"},
                "w" => 12,
                "h" => 3
              }
            ],
            variables: %{"range" => "24h", "params" => %{"service" => "checkout"}}
          }),
        note: "logs of one service"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    project_id = opts[:target].project_id

    with {:ok, icon} <- Icon.attrs(input, opts),
         attrs =
           input
           |> Ket.Op.params()
           |> Map.drop([:project_id, :icon, :template])
           |> Map.merge(icon),
         {:ok, attrs} <- Dashboard.ownership(attrs, nil, actor, opts[:target]),
         {:ok, d} <- Templates.create(project_id, input.template, attrs, actor.id) do
      {:ok, Dashboard.render(d, actor, opts[:target]),
       %{name: [nil, d.name], template: [nil, input.template]}}
    end
  end
end
