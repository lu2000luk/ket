defmodule Ket.Ops.BehaviorSpaces.List do
  @moduledoc "Op `behavior_spaces.list` (02 §9.6, 05 §16)."

  alias Ket.Ops.BehaviorSpaces.Space
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesListInput",
      type: :object,
      properties:
        Map.put(Page.input(), :project_id, %Schema{
          type: :string,
          description: "Project id (`prj_...`)"
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Space
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesListOutput",
      type: :object,
      properties: %{behavior_spaces: %Schema{type: :array, items: Space}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "behavior_spaces.list",
    summary: "List behavior spaces",
    description: """
    Lists the project's behavior spaces, oldest first, `limit` per page (default 50); pass `next` as `after` for
    the following page.
    """,
    permission: "experiments:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/behavior_spaces"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{behavior_spaces: [Space.example()], next: nil},
        note: "all spaces"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {spaces, next}} <- Ket.Behavior.page(opts[:target].project_id, Page.opts(input)),
         do: {:ok, %{behavior_spaces: Enum.map(spaces, &Space.render/1), next: next}}
  end
end
