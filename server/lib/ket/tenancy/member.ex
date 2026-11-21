defmodule Ket.Tenancy.Member do
  @moduledoc false
  use Ket.ID.Schema, prefix: "mem"

  @derive {Inspect, except: [:password_hash, :totp_secret]}
  schema "members" do
    field :email, :string
    field :name, :string
    field :password_hash, :string
    field :totp_secret, :binary
    timestamps()
    field :disabled_at, :utc_datetime_usec
  end
end
