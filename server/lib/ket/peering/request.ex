defmodule Ket.Peering.Request do
  @moduledoc """
  A pairing request another instance made (`peering_requests`, `kpr_`, 21 §8.3): `pending` until an admin decides,
  `approved` while its sealed key waits, `claimed` after the peer's first handshake, `rejected` or `expired`. The
  code and the poll secret are stored as SHA-256. `org_id` is the org that decided.
  """
  use Ket.ID.Schema, prefix: "kpr"

  @type t :: %__MODULE__{}

  @statuses [:pending, :approved, :rejected, :expired, :claimed]

  @derive {Inspect, only: [:id, :status, :requester_name, :requester_url]}
  schema "peering_requests" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :requester_instance_id, :string
    field :requester_name, :string
    field :requester_url, :string
    field :requester_version, :string
    field :requester_ip, :string
    field :public_key, :binary
    field :nonce, :binary
    field :code_hash, :binary
    field :poll_secret_hash, :binary
    field :requested, Ket.Types.JSON
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :reason, :string
    field :share_id, Ket.ID.Type, prefix: "ksh"
    field :sealed, Ket.Types.JSON
    field :expires_at, :utc_datetime_usec
    field :decided_at, :utc_datetime_usec
    field :decided_by, :string
    timestamps()
  end

  def statuses, do: @statuses
end
