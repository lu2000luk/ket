defmodule Ket.Ops.Offers.ListActive do
  @moduledoc "Op `offers.list_active` (05 §11.7): one user's active grants."

  alias Ket.Growth.Offers
  alias Ket.Ops.Offers.Grant
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersListActiveInput",
      type: :object,
      properties:
        Map.merge(Grant.user_properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          include_redeemed: %Schema{
            type: :boolean,
            description: "also redeemed grants not yet expired"
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersListActiveOutput",
      type: :object,
      properties: %{user_id: %Schema{type: :string}, offers: %Schema{type: :array, items: Grant}},
      required: [:user_id, :offers]
    })
  end

  use Ket.Op,
    name: "offers.list_active",
    summary: "A user's active offers",
    description: """
    Lists one user's active offer grants (app_user_id, or user_id usr_...): granted, not redeemed, not expired,
    in key order (a user holds at most one grant per offer key, so the list is short and not paged).
    include_redeemed=true adds redeemed grants that have not expired. Server SDKs' ket.offers.active(user) and
    scripts' ctx.user.offers.active run this Op; client SDKs read client-visible grants from /f/v1/evaluate with
    include offers.
    """,
    permission: "offers:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/offers/active"},
    risk: :read,
    toolset: :offers,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", app_user_id: "u_42"},
        output: %{user_id: "usr_01h455vb4pex5vsknk084sn02q", offers: [Grant.example()]},
        note: "one active discount"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {usr, grants}} <-
           Offers.active(opts[:target].env_id, Grant.user(input),
             include_redeemed: input.include_redeemed == true
           ),
         do: {:ok, %{user_id: usr, offers: grants}}
  end
end
