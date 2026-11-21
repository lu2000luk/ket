defmodule Ket.Repo.Migrations.CreateWebhookIncomingDeliveries do
  use Ecto.Migration
  import Ket.Migration

  # 03 §10.1 incoming webhook delivery log: one row per request to a known endpoint (received, duplicate,
  # rejected with its reason), never headers or bodies; the body stays in the job (`job_id`) for replay.
  # Pruned after 30 days (Ket.Webhooks.Maintenance).
  def change do
    create table(:webhook_incoming_deliveries) do
      id(:endpoint_id, null: false)
      add :env_id, references(:environments), null: false
      enum(:status, [:received, :duplicate, :rejected], null: false)
      add :reason, :text
      add :ip, :text
      add :body_bytes, :integer
      add :job_id, :bigint
      id(:replay_of)
      timestamps(updated_at: false)
    end

    create index(:webhook_incoming_deliveries, [:endpoint_id, :inserted_at])
    create index(:webhook_incoming_deliveries, [:inserted_at])
  end
end
