defmodule Ket.Repo.Migrations.WebhookDeliveriesIndexes do
  use Ecto.Migration

  # Ket.Webhooks.Maintenance (prune by inserted_at, stuck scan by status/updated_at) and the per-endpoint
  # failure streak / health queries (by last_attempt_at)
  def change do
    create index(:webhook_deliveries, [:inserted_at])
    create index(:webhook_deliveries, [:status, :updated_at])
    create index(:webhook_deliveries, [:endpoint_id, :last_attempt_at])
  end
end
