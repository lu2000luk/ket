defmodule Ket.Repo.Migrations.EncryptConnectorCredentials do
  use Ecto.Migration

  # 03 §12.4, 01 §13 (#53): connector credentials become Ket.Vault envelopes. The old plaintext `credentials`
  # column stays readable for rows written before this; the vault.rewrap job seals them and clears it.
  def change do
    alter table(:connector_env_configs) do
      add :credentials_enc, :binary
      add :kid, :text
    end
  end
end
