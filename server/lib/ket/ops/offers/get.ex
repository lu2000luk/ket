defmodule Ket.Ops.Offers.Get do
  @moduledoc "Op `offers.get` (05 §11.7): one offer definition."

  alias Ket.Growth.Offers
  alias Ket.Ops.Offers.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersGetInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        id: %Schema{type: :string, description: "`ofr_` id or key"}
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "offers.get",
    summary: "Get an offer",
    description:
      "One offer definition of the project by `ofr_` id or key (archived ones too): kind, constraints, " <>
        "client_visible. A user's grants are offers.list_active.",
    permission: "offers:read",
    scope: :project,
    input: Input,
    output: Item,
    http: {:get, "/api/v1/projects/:project_id/offers/:id"},
    risk: :read,
    toolset: :offers,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "winback"},
        output: Item.example(),
        note: "by key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, o} <- Offers.get(opts[:target].project_id, input.id), do: {:ok, Offers.render(o)}
  end
end
