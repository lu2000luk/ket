defmodule Ket.Webhooks.Delivery do
  @moduledoc "One event sent to one endpoint (`webhook_deliveries`, 08 §3.3); its id is the `webhook-id`."
  use Ket.ID.Schema, prefix: "wdl"

  @type t :: %__MODULE__{}

  schema "webhook_deliveries" do
    field :endpoint_id, Ket.ID.Type, prefix: "whk"
    field :event_id, :string
    field :type, :string
    field :body, :string
    field :status, Ecto.Enum, values: [:pending, :succeeded, :failed], default: :pending
    field :attempts, :integer, default: 0
    field :response_status, :integer
    field :response_body, :string
    field :error, :string
    field :last_attempt_at, :utc_datetime_usec
    # the request whose change caused the event (13 §15.5 reverse link)
    field :request_id, :string
    timestamps()
  end
end
