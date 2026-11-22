defmodule Ket.Repo.Migrations.CreatePolicies do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.5 / §8.6: behavior policies (env level) and their fitted delta models. Added: policies.project_id (every
  # env-level table carries it) and policies.fitted_at (the last fit attempt, for the daily cron).
  def change do
    create table(:policies) do
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :definition, :map, null: false
      add :salt, :text, null: false
      enum(:status, [:draft, :learning, :active, :paused, :halted], null: false)
      add :experiment_id, references(:experiments)
      add :current_model, :integer
      add :halt_reason, :map
      add :fitted_at, :utc_datetime_usec
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:policies, [:env_id, :key], where: "deleted_at IS NULL")
    create index(:policies, [:env_id, :status])

    create table(:policy_models) do
      add :policy_id, references(:policies, on_delete: :delete_all), null: false
      add :version, :integer, null: false
      add :space_model_version, :integer, null: false
      enum(:delta_source, [:randomized, :observational], null: false)
      add :biased, :boolean, null: false
      add :deltas, :map, null: false
      add :scorers, :map, null: false
      add :diagnostics, :map, null: false
      add :fitted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:policy_models, [:policy_id, :version])
  end
end
