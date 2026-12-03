defmodule Ket.Repo.Migrations.CreateBackups do
  use Ecto.Migration
  import Ket.Migration

  # 13 §7.1 (#251): the backup catalog (`bkp_`), a cache of what the destinations hold; plans and restore runs come
  # with #252/#253. 13 §4: the object GC hold of a running backup and the deletes it deferred.
  def change do
    create table(:backups) do
      id(:plan_id)
      id(:org_id)
      id(:project_id)
      id(:env_id)
      enum(:scope, ~w(instance org project env), null: false)
      enum(:source, ~w(schedule manual pre_restore cli upload discovered), null: false)

      enum(
        :status,
        ~w(running uploading verifying ok ok_with_warnings failed cancelled expired deleted),
        null: false
      )

      add :destination, :map, null: false
      add :location, :text
      add :processed_bytes, :bigint
      add :raw_bytes, :bigint
      add :processed_sha256, :binary
      add :raw_sha256, :binary
      add :header, :map
      add :consistency, :text
      add :cut_at, :utc_datetime_usec
      add :verified_at, :utc_datetime_usec
      add :verify_level, :text
      add :verify_status, :text
      add :started_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
      add :error, :text
      add :created_by, :text, null: false
    end

    create index(:backups, [:org_id, :started_at])
    create index(:backups, [:status])
    # one backup at a time (13 §4), also across nodes and two concurrent creates
    create unique_index(:backups, [:status],
             where: "status = 'running'",
             name: :backups_one_running
           )

    create table(:storage_gc_holds, primary_key: false) do
      add :holder, :text, primary_key: true
      add :held_at_ms, :bigint, null: false
    end

    create table(:storage_deferred_deletes, primary_key: false) do
      add :key, :text, primary_key: true
      add :deferred_at_ms, :bigint, null: false
    end
  end
end
