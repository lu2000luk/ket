defmodule Ket.Repo.Migrations.AddFlagGuardsAndScheduledChanges do
  use Ecto.Migration
  import Ket.Migration

  # 05 §5.2 / §5.3 (#70): guard state of rollout plans (`started_at` opens the guard comparison window, the last
  # check's evidence in `guard_results`) and scheduled flag changes, applied by the per-minute tick.
  def change do
    alter table(:flag_rollout_plans) do
      add :started_at, :utc_datetime_usec
      add :guards_checked_at, :utc_datetime_usec
      add :guard_results, :map
    end

    create table(:flag_scheduled_changes) do
      add :flag_id, references(:flags), null: false
      add :env_id, references(:environments), null: false
      add :run_at, :utc_datetime_usec, null: false
      add :patch, :map, null: false
      enum(:status, [:pending, :applied, :failed, :cancelled], null: false)
      add :comment, :text
      add :created_by, :text, null: false
      add :applied_at, :utc_datetime_usec
      add :applied_version, :integer
      add :error, :text
      add :cancelled_by, :text
      timestamps()
    end

    create index(:flag_scheduled_changes, [:status, :run_at])
    create index(:flag_scheduled_changes, [:env_id, :flag_id])
  end
end
