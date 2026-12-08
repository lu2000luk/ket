defmodule Ket.Ops.Offers.Revoke do
  @moduledoc "Op `offers.revoke` (05 §11.7): removes a user's grant; the write runs in `prepare/3`."

  alias Ket.Growth.Offers
  alias Ket.Ops.Offers.Grant
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersRevokeInput",
      type: :object,
      properties:
        Map.merge(Grant.user_properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: %Schema{type: :string, description: "the offer key"}
        }),
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersRevokeOutput",
      type: :object,
      properties: %{
        revoked: %Schema{type: :boolean, description: "false: the user had no grant of this key"},
        user_id: %Schema{type: :string},
        key: %Schema{type: :string}
      },
      required: [:revoked, :user_id, :key]
    })
  end

  use Ket.Op,
    name: "offers.revoke",
    summary: "Revoke a user's offer",
    description: """
    Deletes one user's grant of offer `key` (app_user_id, or user_id usr_...) from their User Store, redeemed or
    not; revoked=false when there was none. Emits $offer_revoked when the user has an app user id. Scripts'
    ctx.user.offers.revoke runs this Op.
    """,
    permission: "offers:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/environments/:env_id/offers/:key/grants"},
    risk: :write,
    toolset: :offers,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "winback", app_user_id: "u_42"},
        output: %{revoked: true, user_id: "usr_01h455vb4pex5vsknk084sn02q", key: "winback"},
        note: "take the discount back"
      }
    ]

  @impl true
  def prepare(_actor, input, opts),
    do: with({:ok, w} <- write(input, opts), do: {:ok, Keyword.put(opts, :written, w)})

  @impl true
  def run(actor, input, opts) do
    with {:ok, out} <- written(input, opts) do
      if out.revoked do
        Grant.sync_after_commit(actor, opts[:target].env_id, out.user_id)
        {:ok, out, %{key: input.key, user_id: [out.user_id, nil]}}
      else
        {:ok, out, :unchanged}
      end
    end
  end

  defp written(input, opts) do
    case Keyword.fetch(opts, :written) do
      {:ok, w} -> {:ok, w}
      :error -> write(input, opts)
    end
  end

  defp write(input, opts),
    do: Offers.revoke(opts[:target].env_id, Grant.user(input), input.key, timeout: opts[:timeout])
end
