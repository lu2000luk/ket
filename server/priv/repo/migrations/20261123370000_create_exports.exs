defmodule Ket.Repo.Migrations.CreateExports do
  use Ecto.Migration
  import Ket.Migration

  # 02 §12.1 batch exports. Destination credentials are stored unencrypted until Ket.Vault exists (01 §13), like the
  # webhook signing secret. One export_runs row per (destination, window): the unique index is the
  # exactly-once-per-interval guard, and a retry reuses the row (and so its file names).
  def change do
    create table(:export_destinations) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      enum(:kind, [:s3, :file], null: false)
      add :url, :text, null: false
      add :access_key_id, :text
      add :secret_access_key, :text
      add :tables, :map, null: false
      enum(:interval, [:hour, :day], null: false)
      add :description, :text
      add :enabled, :boolean, null: false, default: true
      add :next_window_at, :utc_datetime_usec, null: false
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create index(:export_destinations, [:env_id])

    create table(:export_runs) do
      add :destination_id, references(:export_destinations), null: false
      add :env_id, references(:environments), null: false
      add :window_start, :utc_datetime_usec, null: false
      add :window_end, :utc_datetime_usec, null: false
      enum(:status, [:pending, :running, :succeeded, :failed, :cancelled], null: false)
      add :backfill, :boolean, null: false, default: false
      add :attempts, :integer, null: false, default: 0
      add :tables, :map
      add :error, :text
      add :finished_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:export_runs, [:destination_id, :window_start])
    create index(:export_runs, [:env_id, :inserted_at])
  end
end
