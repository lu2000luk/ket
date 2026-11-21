defmodule Ket.Webhooks.IncomingDelivery do
  @moduledoc """
  One request to an incoming webhook endpoint (`webhook_incoming_deliveries`, 03 §10.1): `received` (a job was
  queued, `job_id`), `duplicate` (a replayed or redelivered request inside the scheme's window: acknowledged, no
  job) or `rejected` with `reason` (`source_ip`, `missing_signature`, `stale_timestamp`, `bad_signature`,
  `payload_too_large`, `invalid_body`). Never headers or bodies; the body of a received request stays in its job
  for replay. `replay_of` names the delivery a replay re-ran.
  """
  use Ket.ID.Schema, prefix: "wdl"

  @type t :: %__MODULE__{}

  schema "webhook_incoming_deliveries" do
    field :endpoint_id, Ket.ID.Type, prefix: "whk"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :status, Ecto.Enum, values: [:received, :duplicate, :rejected]
    field :reason, :string
    field :ip, :string
    field :body_bytes, :integer
    field :job_id, :integer
    field :replay_of, Ket.ID.Type, prefix: "wdl"
    timestamps(updated_at: false)
  end
end
