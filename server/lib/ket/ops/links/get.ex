defmodule Ket.Ops.Links.Get do
  @moduledoc "Op `links.get` (05 §14.2)."

  alias Ket.Growth.Links
  alias Ket.Ops.Links.Item

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksGetInput",
      type: :object,
      properties: Item.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "links.get",
    summary: "Get a tracked link",
    description:
      "One tracked link of this environment by `lnk_` id or slug (archived ones too): short url, destination, " <>
        "UTMs, the redirect target and expiry. Clicks are links.stats.",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:get, "/api/v1/environments/:env_id/links/:id"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "aZ3kQ9x"},
        output: Item.example(),
        note: "by slug"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, l} <- Links.get(opts[:target].env_id, input.id),
         do: {:ok, Links.render(l, opts[:target].env.settings)}
  end
end
