defmodule Ket.Ops.Digests.Get do
  @moduledoc "Op `digests.get` (07 §8.3): one weekly digest."

  alias Ket.Agent.Digests
  alias Ket.Ops.Digests.{Item, Reach}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DigestsGetInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        id: %Schema{type: :string, description: "`dig_` id"}
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "digests.get",
    summary: "Get a weekly digest",
    description: """
    Returns one weekly digest: its period, the full fact sheet, the narrative, the number validator result (source
    model or template, numbers checked, unmatched tokens) and the delivery results per channel.
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: Item,
    http: {:get, "/api/v1/projects/:project_id/digests/:id"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "dig_01h455vb4pex5vsknk084sn02q"
        },
        output: Item.example(),
        note: "last week's digest"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- Reach.check(actor, "insights:read", opts[:target]),
         {:ok, d} <- Digests.get(opts[:target].project_id, input.id),
         do: {:ok, Digests.view(d)}
  end
end
