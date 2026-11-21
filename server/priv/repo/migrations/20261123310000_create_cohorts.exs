defmodule Ket.Repo.Migrations.CreateCohorts do
  use Ecto.Migration
  import Ket.Migration

  # 02 §10.6. A cohort is project level; `definition` is the rule set (dynamic) or the id list (static). Its members
  # live in ClickHouse `cohort_members`, one materialization per environment, tracked in `cohort_materializations`.
  def change do
    create table(:cohorts) do
      add :project_id, references(:projects), null: false
      add :name, :text, null: false
      add :description, :text
      enum(:kind, [:dynamic, :static], null: false)
      add :definition, :map, null: false
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create index(:cohorts, [:project_id])

    # `version` is the `cohort_members` version readers see; a failed run only sets `attempted_at`/`last_error`
    create table(:cohort_materializations, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      add :cohort_id, references(:cohorts), null: false, primary_key: true
      add :version, :bigint, null: false
      add :size, :bigint, null: false
      add :materialized_at, :utc_datetime_usec
      add :attempted_at, :utc_datetime_usec, null: false
      add :last_error, :text
    end
  end
end
