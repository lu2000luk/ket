defmodule Ket.Ops.BehaviorSpaces.Get do
  @moduledoc "Op `behavior_spaces.get` (02 §9.6, 05 §16)."

  alias Ket.Ops.BehaviorSpaces.Space

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Space

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesGetInput",
      type: :object,
      properties: Space.ref_properties(),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "behavior_spaces.get",
    summary: "Get a behavior space",
    description: """
    Returns a behavior space (by `bsp_` id or key) with its normalized definition and the names of its input dims
    (evt:<event>, hash:<bucket>, sum:<event>.<property>, ses:<metric>, kv:<key>=<value> or kv:<key>), which manual
    policy targets name. behavior_spaces.status shows its models and runs per environment.
    """,
    permission: "experiments:read",
    scope: :project,
    input: Input,
    output: Space,
    http: {:get, "/api/v1/projects/:project_id/behavior_spaces/:id"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "core"},
        output: Space.example(),
        note: "by key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Ket.Behavior.get(opts[:target].project_id, input.id),
         do: {:ok, Space.render(s)}
  end
end
