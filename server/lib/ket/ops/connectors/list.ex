defmodule Ket.Ops.Connectors.List do
  @moduledoc "Op `connectors.list` (03 §12.1, §18)."

  alias Ket.Ops.Connectors.Connector
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsListInput",
      type: :object,
      properties: Map.merge(Connector.project_property(), Page.input()),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsListOutput",
      type: :object,
      properties: %{connectors: %Schema{type: :array, items: Connector}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "connectors.list",
    summary: "List app-DB connectors",
    description:
      "Lists the project's connectors (name, kind), oldest first, paged with limit/after. Per-environment configs are in connectors.get.",
    permission: "connectors:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/connectors"},
    risk: :read,
    toolset: :connectors,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{connectors: [Connector.example()], next: nil},
        note: "all connectors"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {cs, next}} <- Ket.Connectors.page(opts[:target], Page.opts(input)),
         do: {:ok, %{connectors: Enum.map(cs, &Connector.render/1), next: next}}
  end
end
