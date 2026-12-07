defmodule Ket.Messaging.Delivery do
  @moduledoc """
  One message to one recipient (`message_deliveries`, `dlv_`, 05 §11.3): the pipeline's dedupe key
  (`idempotency_key`, unique per env), the rendered `message` until the provider took it (then cleared), the
  provider's message id callbacks look up, the current `status` and `reason`, and `history` (`[{status, reason,
  at}]`, newest last, at most 50). Statuses: queued, deferred, suppressed, sent, failed, delivered, opened,
  clicked, bounced, complained, unsubscribed. Broadcast runs (#418) set `run_id` (`bcr_`) and the recipient's
  `variant`.
  """
  use Ket.ID.Schema, prefix: "dlv"

  @type t :: %__MODULE__{}

  schema "message_deliveries" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :user_id, Ket.ID.Type, prefix: "usr"
    field :channel, :string
    field :connection_id, Ket.ID.Type, prefix: "chn"
    field :provider, :string
    field :category, :string
    field :topic, :string
    field :template_id, Ket.ID.Type, prefix: "tpl"
    field :template_version, :integer
    field :journey_id, Ket.ID.Type, prefix: "jrn"
    field :journey_version, :integer
    field :node_id, :string
    field :run_id, Ket.ID.Type, prefix: "bcr"
    field :variant, :string
    field :source, :string
    field :status, :string
    field :reason, :string
    field :idempotency_key, :string
    field :provider_message_id, :string
    field :address_hash, :binary
    field :message, Ket.Types.JSON, redact: true
    field :history, Ket.Types.JSON, default: []
    field :attempts, :integer, default: 0
    field :cost_micros, :integer
    field :sent_at, :utc_datetime_usec
    timestamps()
  end
end
