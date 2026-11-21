defmodule Ket.Ops.ConnectorSettings.Settings do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ConnectorSettings",
    type: :object,
    properties: %{
      model_queries: %Schema{
        type: :boolean,
        description:
          "MCP and the agent may run connectors.query (read-only, 200 rows); default false (OD-70)"
      }
    }
  })
end

defmodule Ket.Ops.ConnectorSettings.Get do
  @moduledoc "Op `connector_settings.get` (OD-70)."

  alias Ket.Ops.ConnectorSettings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorSettingsGetInput",
      type: :object,
      properties: %{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}},
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "connector_settings.get",
    summary: "Get the project's connector settings",
    description:
      "Reads the project's connector settings: model_queries (whether MCP and the agent may run connectors.query; off by default).",
    permission: "connectors:read",
    scope: :project,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/projects/:project_id/connector_settings"},
    risk: :read,
    toolset: :connectors,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{model_queries: false},
        note: "default"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: Ket.Connectors.settings(opts[:target].project_id)
end

defmodule Ket.Ops.ConnectorSettings.Update do
  @moduledoc "Op `connector_settings.update` (OD-70): human-only, models cannot widen their own access."

  alias Ket.Ops.ConnectorSettings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorSettingsUpdateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        model_queries: %Schema{type: :boolean}
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "connector_settings.update",
    summary: "Update the project's connector settings",
    description:
      "Turns model_queries on or off: whether MCP and the agent may run connectors.query on this project's connectors (read-only, at most 200 rows, audited). Customer data then reaches model context.",
    permission: "connectors:admin",
    scope: :project,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/projects/:project_id/connector_settings"},
    risk: :write,
    toolset: :connectors,
    exposure: [:rest],
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", model_queries: true},
        output: %{model_queries: true},
        note: "let the agent query"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:project_id)

    with {:ok, old, new} <- Ket.Connectors.update_settings(opts[:target].project_id, attrs),
         do: {:ok, new, %{model_queries: [old.model_queries, new.model_queries]}}
  end
end
