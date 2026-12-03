defmodule Ket.Repo.Migrations.CreateRestoreRuns do
  use Ecto.Migration
  import Ket.Migration

  # 13 §7.1, §8 (#253): restore runs (`rst_`), with the source, the target scope, the mode and the report
  def change do
    create table(:restore_runs) do
      id(:backup_id)
      # nil for an instance restore from the CLI
      id(:org_id)
      add :source, :map, null: false
      add :target_scope, :map, null: false
      enum(:mode, ~w(dry_run empty replace), null: false)
      enum(:status, ~w(validating running verifying ok failed cancelled), null: false)
      add :stats, :map, null: false, default: fragment("'{}'")
      add :report, :map
      add :started_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
      add :error, :text
      add :created_by, :text, null: false
    end

    create index(:restore_runs, [:org_id, :started_at])
    create index(:restore_runs, [:status])
  end
end
