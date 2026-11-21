defmodule Ket.Secrets.Value do
  @moduledoc "One version of a secret's value in one environment (`secret_values`): a `Ket.Vault` envelope."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  @derive {Inspect, except: [:ciphertext]}
  schema "secret_values" do
    field :secret_id, Ket.ID.Type, prefix: "sec"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :version, :integer
    field :ciphertext, :binary, redact: true
    field :kid, :string
    field :fingerprint, :string
    field :created_by, :string
    field :inserted_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
  end
end
