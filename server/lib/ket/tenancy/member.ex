defmodule Ket.Tenancy.Member do
  @moduledoc false
  use Ket.ID.Schema, prefix: "mem"

  schema "members" do
    field :email, :string
    field :name, :string
    field :password_hash, :string, redact: true
    # Ket.Vault envelope of the TOTP key (AAD "ket-totp:<id>"); nil = no 2FA (08 §2.8, #126)
    field :totp_secret, :binary, redact: true
    # the last accepted 30 s TOTP step: a code is accepted once
    field :totp_last_step, :integer
    field :totp_enabled_at, :utc_datetime_usec
    timestamps()
    field :disabled_at, :utc_datetime_usec
  end
end
