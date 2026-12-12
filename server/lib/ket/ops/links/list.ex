defmodule Ket.Ops.Links.List do
  @moduledoc "Op `links.list` (05 §14.2)."

  alias Ket.Growth.Links
  alias Ket.Ops.Links.Item
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          archived: %Schema{type: :boolean, description: "true: include archived links"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksListOutput",
      type: :object,
      properties: %{links: %Schema{type: :array, items: Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "links.list",
    summary: "List tracked links",
    description:
      "Lists this environment's tracked links, newest first (default 50, at most 200; pass `next` as " <>
        "`after`); archived ones only with archived=true.",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/links"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{links: [Item.example()], next: nil},
        note: "one link"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(Ket.Op.params(input), [:archived, :limit, :after])

    with {:ok, {rows, next}} <- Links.list(opts[:target].env_id, filters),
         do:
           {:ok,
            %{links: Enum.map(rows, &Links.render(&1, opts[:target].env.settings)), next: next}}
  end
end
