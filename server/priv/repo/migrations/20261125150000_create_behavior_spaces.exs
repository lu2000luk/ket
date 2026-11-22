defmodule Ket.Repo.Migrations.CreateBehaviorSpaces do
  use Ecto.Migration

  # 02 §9.6 (R-16). A behavior space is project level; each env computes its own model versions (frozen
  # normalization, optional PCA and clusters) into `behavior_space_models`, and the vectors go to ClickHouse
  # `user_behavior_vectors`. `behavior_space_states` (added) tracks the latest runs per env for `status`.
  def change do
    create table(:behavior_spaces) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :description, :text
      add :definition, :map, null: false
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:behavior_spaces, [:project_id, :key], where: "deleted_at IS NULL")

    create table(:behavior_space_models, primary_key: false) do
      add :space_id, references(:behavior_spaces), null: false, primary_key: true
      add :env_id, references(:environments), null: false, primary_key: true
      add :model_version, :integer, null: false, primary_key: true
      add :stats, :map, null: false
      add :users, :bigint, null: false
      add :computed_at, :utc_datetime_usec, null: false
    end

    create table(:behavior_space_states, primary_key: false) do
      add :space_id, references(:behavior_spaces), null: false, primary_key: true
      add :env_id, references(:environments), null: false, primary_key: true
      add :model_version, :integer, null: false
      add :users, :bigint, null: false
      add :incremental_users, :bigint, null: false
      add :last_full_at, :utc_datetime_usec
      add :last_incremental_at, :utc_datetime_usec
      add :attempted_at, :utc_datetime_usec, null: false
      add :last_mode, :text
      add :last_error, :text
    end
  end
end
