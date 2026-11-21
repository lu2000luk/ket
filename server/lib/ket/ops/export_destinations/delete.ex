defmodule Ket.Ops.ExportDestinations.Delete do
  @moduledoc "Op `export_destinations.delete` (02 §12.1, §15)."

  alias Ket.Ops.ExportDestinations.Destination
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsDeleteInput",
      type: :object,
      properties: Map.put(Destination.env_property(), :id, %Schema{type: :string}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "export_destinations.delete",
    summary: "Delete a batch export",
    description:
      "Deletes a batch export (soft delete): no new windows, pending runs are cancelled. Files already written stay.",
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:delete, "/api/v1/environments/:env_id/export_destinations/:id"},
    risk: :destructive,
    toolset: :exports,
    undo: :soft_delete,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "whk_01h455vb4pex5vsknk084sn02q"},
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Ket.Pipelines.delete_destination(opts[:target], input.id),
         do: {:ok, Destination.render(d), %{deleted: [false, true]}}
  end
end
