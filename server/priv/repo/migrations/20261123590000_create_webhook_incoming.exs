defmodule Ket.Repo.Migrations.CreateWebhookIncoming do
  use Ecto.Migration
  import Ket.Migration

  # 03 §6.2 incoming webhook endpoints (`POST /i/v1/hooks/<whk_id>` runs `webhooks.receive:<name>`). Secrets are
  # stored unencrypted until Ket.Vault exists (01 §13), like webhook_endpoints; `previous_secret` stays valid until
  # `previous_expires_at` after a rotation.
  def change do
    create table(:webhook_incoming) do
      add :org_id, references(:orgs), null: false
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      enum(:scheme, [:standard_webhooks, :stripe, :github, :hmac, :none], null: false)
      add :secret, :text
      add :previous_secret, :text
      add :previous_expires_at, :utc_datetime_usec
      add :signature_header, :text
      add :description, :text
      add :enabled, :boolean, null: false, default: true
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:webhook_incoming, [:env_id, :name], where: "deleted_at IS NULL")
  end
end
