defmodule Ket.Ops.Links.Create do
  @moduledoc "Op `links.create` (05 §14.2): a tracked short link."

  alias Ket.Growth.Links
  alias Ket.Ops.Links.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksCreateInput",
      type: :object,
      properties:
        Map.merge(Item.properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          slug: %Schema{
            type: :string,
            pattern: "^[A-Za-z0-9_-]{3,64}$",
            description: "custom slug (default: 7 random characters)"
          }
        }),
      required: [:env_id, :destination_url],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "links.create",
    summary: "Create a tracked link",
    description: """
    Creates a tracked short link: url (<KET_PUBLIC_URL>/l/<slug>, slug 7 random characters unless given;
    slugs are unique across the install) redirects (302) to destination_url with utm (source, medium,
    campaign, term, content, id) added as utm_* parameters, until expires_at or links.archive. Every click
    records $link_click (link, slug, UTMs; a cookieless daily visitor id), counted by links.stats; the UTMs
    show in web analytics and campaigns.report once the visitor lands.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/links"},
    risk: :write,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "Spring newsletter",
          destination_url: "https://example.com/pricing",
          utm: %{source: "newsletter", campaign: "spring"}
        },
        output: Item.example(),
        note: "a link for the spring newsletter"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:env_id)

    with {:ok, l} <- Links.create(opts[:target].env_id, attrs, to_string(actor.id)),
         do: {:ok, Links.render(l, opts[:target].env.settings)}
  end
end
