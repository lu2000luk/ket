defmodule Ket.Ops.Connectors.Delete do
  @moduledoc "Op `connectors.delete` (03 §12.1, §18)."

  alias Ket.Ops.Connectors.Connector

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsDeleteInput",
      type: :object,
      properties: Map.merge(Connector.project_property(), Connector.id_property()),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "connectors.delete",
    summary: "Delete an app-DB connector",
    description:
      "Deletes a connector (soft delete) and its config and credentials in every environment; open pools drain. Scripts using its name get not_found.",
    permission: "connectors:write",
    scope: :project,
    input: Input,
    output: Connector,
    http: {:delete, "/api/v1/projects/:project_id/connectors/:id"},
    risk: :destructive,
    toolset: :connectors,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "main"},
        output: Connector.example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, c} <- Ket.Connectors.delete(opts[:target], input.id),
         do: {:ok, Connector.render(c), %{deleted: [false, true], name: [c.name, nil]}}
  end
end
