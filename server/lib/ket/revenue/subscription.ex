defmodule Ket.Revenue.Subscription do
  @moduledoc """
  The last known state of one App Store / Play purchase (`revenue_subscriptions`). `key` is the App Store
  `originalTransactionId` or the Play purchase token; `root` is the subscription id the events carry (a Play
  upgrade's new token keeps the root of the token it replaced, so MRR moves within one subscription). `last_ts`
  orders updates: an older notification delivered late never overwrites a newer state. `charges` (Play: ms string
  => micros, the latest 24) is merged from every notification whatever its order, so a void is priced as of its
  own time.
  """
  use Ket.ID.Schema, prefix: "rev"

  @type t :: %__MODULE__{}

  schema "revenue_subscriptions" do
    field :source_id, Ket.ID.Type, prefix: "rev"
    field :key, :string
    field :root, :string
    field :customer_id, :string
    field :app_user_id, :string
    field :product, :string
    field :plan, :string
    field :currency, :string
    field :mrr_micros, :integer, default: 0
    field :last_amount_micros, :integer, default: 0
    field :charges, :map, default: %{}
    field :is_trial, :boolean, default: false
    field :status, :string
    field :last_ts, :integer, default: 0
    timestamps()
  end

  @doc false
  # 06 §5.6.2 data classes (DSR coverage: app:revenue)
  def __data_classes__, do: %{app_user_id: [:identifier]}
end
