defmodule Ket.Ops.Offers.Update do
  @moduledoc "Op `offers.update` (05 §11.7): change an offer definition."

  alias Ket.Growth.Offers
  alias Ket.Ops.Offers.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersUpdateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        id: %Schema{type: :string, description: "`ofr_` id or key"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 2000, nullable: true},
        constraints: Item.constraints(),
        client_visible: %Schema{type: :boolean}
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "offers.update",
    summary: "Change an offer",
    description: """
    Changes an offer's name, description (null clears it), constraints (replaced whole, same rules as
    offers.create) or client_visible. kind and key are fixed. Existing grants keep their value and expiry; the
    new constraints apply to later grants.
    """,
    permission: "offers:write",
    scope: :project,
    input: Input,
    output: Item,
    http: {:patch, "/api/v1/projects/:project_id/offers/:id"},
    risk: :write,
    toolset: :offers,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "winback",
          client_visible: false
        },
        output: Item.example(%{client_visible: false}),
        note: "hide the grants from client SDKs"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:project_id, :id])
      |> Map.merge(Ket.Op.nulls(opts, [:description]))

    with {:ok, {old, new}} <- Offers.update(opts[:target].project_id, input.id, attrs) do
      changes = Map.new(attrs, fn {k, _} -> {k, [Map.get(old, k), Map.get(new, k)]} end)
      {:ok, Offers.render(new), changes}
    end
  end
end
