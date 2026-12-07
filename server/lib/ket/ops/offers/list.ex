defmodule Ket.Ops.Offers.List do
  @moduledoc "Op `offers.list` (05 §11.7): a project's offer definitions."

  alias Ket.Growth.Offers
  alias Ket.Ops.Offers.Item
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          archived: %Schema{type: :boolean, description: "true: list archived offers instead"}
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersListOutput",
      type: :object,
      properties: %{offers: %Schema{type: :array, items: Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "offers.list",
    summary: "List offers",
    description: """
    Lists the project's offer definitions, newest first (default 50, at most 200; pass `next` as `after`);
    archived ones only with archived=true. Users' grants live in their User Store under `$offer.<key>`
    (offers.list_active per user).
    """,
    permission: "offers:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/offers"},
    risk: :read,
    toolset: :offers,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{offers: [Item.example()], next: nil},
        note: "a project with one offer"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(Ket.Op.params(input), [:archived, :limit, :after])

    with {:ok, {rows, next}} <- Offers.list(opts[:target].project_id, filters),
         do: {:ok, %{offers: Enum.map(rows, &Offers.render/1), next: next}}
  end
end
