defmodule Ket.Ops.Offers.Create do
  @moduledoc "Op `offers.create` (05 §11.7): an offer definition of a project."

  alias Ket.Growth.Offers
  alias Ket.Ops.Offers.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersCreateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        key: %Schema{type: :string, pattern: "^[a-z][a-z0-9_-]{0,63}$"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 2000, nullable: true},
        kind: %Schema{type: :string, enum: Offers.kinds()},
        constraints: Item.constraints(),
        client_visible: %Schema{
          type: :boolean,
          description:
            "public keys may read grants (`/f/v1/evaluate` include offers); default false"
        }
      },
      required: [:project_id, :key, :name, :kind],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "offers.create",
    summary: "Create an offer",
    description: """
    Creates an offer definition shared by the project's environments. kind: percent_off (value 0..100),
    amount_off_micros (whole number >= 0), trial_days (1..3650) or custom (a JSON object value). constraints:
    min / max bound the value, default_ttl_ms is a grant's expiry when the grant names none,
    max_active_per_user caps the user's active offers, eligible is a KEX boolean over the flag context
    (user.kv, user.counts, user.props, user.cohorts, user.offers). Grants (offers.grant, scripts'
    ctx.user.offers.grant) are checked against these; the key cannot change later.
    """,
    permission: "offers:write",
    scope: :project,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/projects/:project_id/offers"},
    risk: :write,
    toolset: :offers,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "winback",
          name: "Win-back discount",
          kind: "percent_off",
          constraints: %{max: 30, default_ttl_ms: 604_800_000},
          client_visible: true
        },
        output: Item.example(),
        note: "a percentage discount of at most 30, a week by default"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:project_id)

    with {:ok, o} <- Offers.create(opts[:target].project_id, attrs), do: {:ok, Offers.render(o)}
  end
end
