defmodule Ket.Repo.Migrations.AdSpendSourceCredentials do
  use Ecto.Migration

  # 22 §9.6 (R-41b, #542): an object-store source's credentials (access key and secret, GCS HMAC keys, or the Azure
  # account key) as a Ket.Vault envelope under the source, never returned; `credentials_kid` names its key.
  def change do
    alter table(:ad_spend_sources) do
      add :credentials_enc, :binary
      add :credentials_kid, :text
    end
  end
end
