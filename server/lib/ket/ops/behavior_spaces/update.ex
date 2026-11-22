defmodule Ket.Ops.BehaviorSpaces.Update do
  @moduledoc "Op `behavior_spaces.update` (02 §9.6, 05 §16)."

  alias Ket.Ops.BehaviorSpaces.Space
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Space

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesUpdateInput",
      type: :object,
      properties:
        Map.merge(Space.ref_properties(), %{
          name: %Schema{type: :string, minLength: 1, maxLength: 200},
          description: %Schema{type: :string, maxLength: 1000},
          definition: Space.definition_schema()
        }),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "behavior_spaces.update",
    summary: "Update a behavior space",
    description: """
    Changes a behavior space's name, description or definition (the key is fixed); fields not passed are kept. A
    changed definition starts a new model version in every environment (a full run is queued now): vectors of the
    new model are not comparable with the old one's, so policies refit on it.
    """,
    permission: "experiments:write",
    scope: :project,
    input: Input,
    output: Space,
    http: {:patch, "/api/v1/projects/:project_id/behavior_spaces/:id"},
    risk: :write,
    toolset: :experiments,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "core", name: "Core behavior"},
        output: Space.example(),
        note: "rename"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    project_id = opts[:target].project_id
    attrs = input |> Ket.Op.params() |> Map.drop([:project_id, :id])

    with {:ok, old} <- Ket.Behavior.get(project_id, input.id),
         {:ok, s} <- Ket.Behavior.update(project_id, input.id, attrs) do
      changes = Map.new(attrs, fn {k, _} -> {k, [Map.get(old, k), Map.get(s, k)]} end)
      {:ok, Space.render(s), changes}
    end
  end
end
