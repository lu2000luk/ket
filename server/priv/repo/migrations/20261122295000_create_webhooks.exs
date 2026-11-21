defmodule Ket.Repo.Migrations.CreateWebhooks do
  use Ecto.Migration
  import Ket.Migration

  # 08 §3.3. An endpoint is org-level when env_id is null. `secret` is stored unencrypted until Ket.Vault exists
  # (01 §13). A delivery keeps its body so every retry sends the same bytes under the same webhook-id.
  def change do
    create table(:webhook_endpoints) do
      add :org_id, references(:orgs), null: false
      add :env_id, references(:environments)
      add :url, :text, null: false
      add :events, :map, null: false
      add :description, :text
      add :secret, :text, null: false
      add :enabled, :boolean, null: false, default: true
      add :disabled_reason, :text
      add :failing_since, :utc_datetime_usec
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create index(:webhook_endpoints, [:org_id])

    create table(:webhook_deliveries) do
      add :endpoint_id, references(:webhook_endpoints), null: false
      add :event_id, :text, null: false
      add :type, :text, null: false
      add :body, :text, null: false
      enum(:status, [:pending, :succeeded, :failed], null: false)
      add :attempts, :integer, null: false, default: 0
      add :response_status, :integer
      add :response_body, :text
      add :error, :text
      add :last_attempt_at, :utc_datetime_usec
      timestamps()
    end

    # a re-run fan-out job does not deliver the same event twice
    create unique_index(:webhook_deliveries, [:endpoint_id, :event_id])
  end
end
