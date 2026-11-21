defmodule Ket.Ops.Connectors.Update do
  @moduledoc "Op `connectors.update` (03 §12.1, §18)."

  alias Ket.Ops.Connectors.Connector
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsUpdateInput",
      type: :object,
      properties:
        Connector.project_property()
        |> Map.merge(Connector.id_property())
        |> Map.merge(%{
          name: %Schema{type: :string, maxLength: 63},
          description: %Schema{type: :string, maxLength: 1000, nullable: true}
        }),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "connectors.update",
    summary: "Rename an app-DB connector",
    description:
      "Changes a connector's name or description (the kind is fixed). Scripts that call the old name stop finding it.",
    permission: "connectors:write",
    scope: :project,
    input: Input,
    output: Connector,
    http: {:patch, "/api/v1/projects/:project_id/connectors/:id"},
    risk: :write,
    toolset: :connectors,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "main",
          description: "orders DB"
        },
        output: Connector.example(%{description: "orders DB"}),
        note: "describe"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.drop([:project_id, :id])

    with {:ok, old} <- Ket.Connectors.get(opts[:target], input.id),
         {:ok, c} <- Ket.Connectors.update(opts[:target], old.id, attrs),
         do: {:ok, Connector.render(c), Connector.changes(old, c, Map.keys(attrs))}
  end
end
