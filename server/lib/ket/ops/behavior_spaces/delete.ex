defmodule Ket.Ops.BehaviorSpaces.Delete do
  @moduledoc "Op `behavior_spaces.delete` (02 §9.6, 05 §16)."

  alias Ket.Ops.BehaviorSpaces.Space

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Space

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesDeleteInput",
      type: :object,
      properties: Space.ref_properties(),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "behavior_spaces.delete",
    summary: "Delete a behavior space",
    description: """
    Deletes a behavior space; its vectors are removed from every environment in the background and its runs stop.
    The key can be reused afterwards.
    """,
    permission: "experiments:write",
    scope: :project,
    input: Input,
    output: Space,
    http: {:delete, "/api/v1/projects/:project_id/behavior_spaces/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :experiments,
    undo: :soft_delete,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "core"},
        output: Space.example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Ket.Behavior.delete(opts[:target].project_id, input.id),
         do: {:ok, Space.render(s), %{deleted_at: [nil, s.deleted_at]}}
  end
end
