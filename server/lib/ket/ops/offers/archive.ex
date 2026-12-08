defmodule Ket.Ops.Offers.Archive do
  @moduledoc "Op `offers.archive` (05 §11.7): stop granting an offer."

  alias Ket.Growth.Offers
  alias Ket.Ops.Offers.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersArchiveInput",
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
    name: "offers.archive",
    summary: "Archive an offer",
    description: """
    Archives an offer: new grants are refused (not_found); users' existing grants stay readable and redeemable
    until they expire or are revoked (offers.revoke). The key stays taken. Archiving twice is a no-op.
    """,
    permission: "offers:write",
    scope: :project,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/projects/:project_id/offers/:id/archive"},
    risk: :write,
    toolset: :offers,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "winback"},
        output: Item.example(%{archived: true}),
        note: "end the win-back campaign"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    project_id = opts[:target].project_id

    with {:ok, old} <- Offers.get(project_id, input.id),
         {:ok, o} <- Offers.archive(project_id, input.id) do
      if old.deleted_at,
        do: {:ok, Offers.render(o), :unchanged},
        else: {:ok, Offers.render(o), %{key: o.key, archived: [false, true]}}
    end
  end
end
