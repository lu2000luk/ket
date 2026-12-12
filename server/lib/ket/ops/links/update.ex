defmodule Ket.Ops.Links.Update do
  @moduledoc "Op `links.update` (05 §14.2)."

  alias Ket.Growth.Links
  alias Ket.Ops.Links.Item

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksUpdateInput",
      type: :object,
      properties: Map.merge(Item.properties(), Item.id_input()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "links.update",
    summary: "Change a tracked link",
    description: """
    Changes a tracked link's name (null clears it), destination_url, utm (replaced whole) or expires_at (null:
    never expires). The slug never changes. Clicks from then on go to the new target; past clicks keep the UTMs
    they were recorded with.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:patch, "/api/v1/environments/:env_id/links/:id"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "aZ3kQ9x",
          expires_at: "2026-12-31T00:00:00Z"
        },
        output: Item.example(%{expires_at: "2026-12-31T00:00:00.000000Z"}),
        note: "end the link with the year"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id, :id])
      |> Map.merge(Ket.Op.nulls(opts, [:name, :expires_at]))

    with {:ok, {old, new}} <- Links.update(opts[:target].env_id, input.id, attrs) do
      changes = Map.new(attrs, fn {k, _} -> {k, [Map.get(old, k), Map.get(new, k)]} end)
      {:ok, Links.render(new, opts[:target].env.settings), changes}
    end
  end
end
