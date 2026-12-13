defmodule Ket.Ops.Links.Stats do
  @moduledoc "Op `links.stats` (05 §14.2): a tracked link's clicks."

  alias Ket.Growth.Links
  alias Ket.Ops.Links.Item
  alias Ket.Ops.Offers.Stats, as: OfferStats
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksStatsInput",
      type: :object,
      properties:
        Map.merge(Item.id_input(), %{
          from: %Schema{type: :string, format: :"date-time", description: "default: 30 days ago"},
          to: %Schema{type: :string, format: :"date-time", description: "default: now"}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksStatsOutput",
      type: :object,
      properties: %{
        link: %Schema{type: :string},
        slug: %Schema{type: :string},
        clicks: %Schema{type: :integer},
        filtered: %Schema{
          type: :integer,
          description: "visits the click filters dropped ($link_click_filtered)"
        },
        visitors: %Schema{
          type: :integer,
          description: "distinct daily visitor ids, summed over days"
        },
        by_day: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              day: %Schema{type: :string, format: :date},
              clicks: %Schema{type: :integer},
              filtered: %Schema{
                type: :integer,
                description: "Visits the click filters dropped that day"
              }
            }
          }
        }
      },
      required: [:link, :slug, :clicks, :filtered, :visitors, :by_day]
    })
  end

  use Ket.Op,
    name: "links.stats",
    summary: "Tracked link clicks",
    description: """
    A tracked link's clicks ($link_click) over [from, to) (default the last 30 days): total, visitors (distinct
    cookieless daily ids, summed per day), filtered (visits the click filters dropped, $link_click_filtered) and
    both per UTC day. What visitors did after landing is in web analytics and campaigns.report through the link's
    UTMs.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/links/:id/stats"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "aZ3kQ9x"},
        output: %{
          link: "lnk_01h455vb4pex5vsknk084sn02q",
          slug: "aZ3kQ9x",
          clicks: 42,
          visitors: 37,
          filtered: 9,
          by_day: [
            %{day: "2026-11-21", clicks: 30, filtered: 7},
            %{day: "2026-11-22", clicks: 12, filtered: 2}
          ]
        },
        note: "two days of clicks"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {from, to}} <- OfferStats.range(input.from, input.to),
         do: Links.stats(opts[:target].env_id, input.id, from, to, Keyword.take(opts, [:conn]))
  end
end
