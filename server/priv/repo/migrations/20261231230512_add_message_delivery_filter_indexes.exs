defmodule Ket.Repo.Migrations.AddMessageDeliveryFilterIndexes do
  use Ecto.Migration

  # Review #216: the template and broadcast pages filter deliveries by template/journey, newest first.
  def change do
    create index(:message_deliveries, [:env_id, :template_id, :inserted_at])
    create index(:message_deliveries, [:env_id, :journey_id, :inserted_at])
  end
end
