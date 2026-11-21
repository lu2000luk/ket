defmodule Ket.Tenancy.Member do
  @moduledoc false
  use Ket.ID.Schema, prefix: "mem"

  schema "members" do
    field :email, :string
    field :name, :string
    field :password_hash, :string, redact: true
    field :totp_secret, :binary, redact: true
    timestamps()
    field :disabled_at, :utc_datetime_usec
  end
end
