defmodule Ket.Repo.Migrations.CreateCohortSizeHistory do
  use Ecto.Migration

  # 02 §10.6 (added): one row per successful cohort materialization per env, so the cohort page can chart its size.
  # Pruned to 400 days by Ket.Cohorts at each run.
  def change do
    create table(:cohort_size_history, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      add :cohort_id, references(:cohorts), null: false, primary_key: true
      add :version, :bigint, null: false, primary_key: true
      add :size, :bigint, null: false
      add :materialized_at, :utc_datetime_usec, null: false
    end

    create index(:cohort_size_history, [:env_id, :cohort_id, :materialized_at])
  end
end
