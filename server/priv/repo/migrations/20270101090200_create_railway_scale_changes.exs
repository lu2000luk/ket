defmodule Ket.Repo.Migrations.CreateRailwayScaleChanges do
  use Ecto.Migration
  import Ket.Migration

  # 27 §14.1 (#571): one replica layout change of a Railway service, manual or autoscale (#574), with its watch.
  def change do
    create table(:railway_scale_changes) do
      add :integration_id, references(:integrations), null: false
      add :service_id, :text, null: false
      add :environment_id, :text, null: false
      add :before, :map, null: false
      add :after, :map, null: false
      add :set_draining, :boolean, null: false, default: false
      add :actor, :text, null: false
      add :reason, :text
      enum(:state, ~w(pending applying waiting done failed rolled_back), null: false)
      enum(:path, ~w(update staged), null: false)
      add :base_deployment_id, :text
      add :deployment_id, :text
      id(:rollback_of)
      add :warnings, :map
      add :status, :map
      add :redeployed_at, :utc_datetime_usec
      add :error, :text
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      timestamps()
    end

    create index(:railway_scale_changes, [:integration_id, :service_id, :state])

    # one open change per service, also against two concurrent applies (Ket.Railway.Scale.create/3)
    create unique_index(:railway_scale_changes, [:integration_id, :service_id],
             where: "state IN ('pending', 'applying', 'waiting')",
             name: :railway_scale_changes_open_index
           )
  end
end
