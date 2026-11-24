defmodule Ket.Revenue.Customer do
  @moduledoc """
  A provider customer of a source (`revenue_customers`): the Ket app user it belongs to, when known, and its
  country. `origin` says where the link came from: `metadata` (Stripe `ket_user_id`), `client_reference_id`
  (Stripe Checkout), `app_account_token` (App Store), `obfuscated_account_id` (Play) or `explicit` (Op
  `revenue_customers.map`).
  """
  use Ket.ID.Schema, prefix: "rev"

  @type t :: %__MODULE__{}

  schema "revenue_customers" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :source_id, Ket.ID.Type, prefix: "rev"
    field :customer_id, :string
    field :app_user_id, :string
    field :country, :string
    field :origin, :string
    timestamps()
  end

  @doc false
  # 06 §5.6.2 data classes (DSR coverage: app:revenue)
  def __data_classes__, do: %{app_user_id: [:identifier]}
end
