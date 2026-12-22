defmodule Ket.Peering.Peer do
  @moduledoc """
  The other Ket instance behind a `ket` integration (`ket_peers`, 21 §8.4): its pinned id, the last `peering.hello`
  answer, the kinds this instance cannot read and why the last handshake failed. `seen_instance_id` holds an id
  other than the pinned one until an admin confirms it.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:integration_id, Ket.ID.Type, prefix: "int", autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]
  schema "ket_peers" do
    field :instance_id, :string
    field :pinned_at, :utc_datetime_usec
    field :seen_instance_id, :string
    field :name, :string
    field :hello, Ket.Types.JSON, default: %{}
    field :kinds_unsupported, Ket.Types.JSON, default: []
    field :ops_hash, :string
    field :schemas_at, :utc_datetime_usec
    field :last_handshake_at, :utc_datetime_usec
    field :error_code, :string
    field :error, :string
    timestamps()
  end
end

defmodule Ket.Peering.PeerSchema do
  @moduledoc """
  One cached Op of a peer (`ket_peer_schemas`, 21 §8.4): `spec` as `peering.ops` answered it (input and output JSON
  Schemas, risk, route), its `schema_hash` and the remote's Ket version.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  schema "ket_peer_schemas" do
    field :integration_id, Ket.ID.Type, prefix: "int", primary_key: true
    field :op, :string, primary_key: true
    field :schema_hash, :string
    field :ket_version, :string
    field :spec, Ket.Types.JSON
    timestamps(updated_at: false)
  end
end

defmodule Ket.Peering.Pairing do
  @moduledoc """
  A pairing this instance started (`ket_pairings`, 21 §8.3), keyed by the remote's `kpr_` id. `secrets_enc` is a
  `Ket.Vault` envelope of the X25519 private key and the poll secret, dropped when the pairing ends.
  """
  use Ket.ID.Schema, prefix: "kpr"

  @type t :: %__MODULE__{}

  @statuses [:pending, :connected, :rejected, :expired, :failed]

  @derive {Inspect, except: [:secrets_enc]}
  schema "ket_pairings" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :remote_url, :string
    field :remote_name, :string
    field :remote_instance_id, :string
    field :code, :string
    field :requested, Ket.Types.JSON
    field :secrets_enc, :binary, redact: true
    field :kid, :string
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :error, :string
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :expires_at, :utc_datetime_usec
    field :created_by, :string
    timestamps()
  end

  def statuses, do: @statuses
end
