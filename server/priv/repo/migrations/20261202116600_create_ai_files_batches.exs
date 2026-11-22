defmodule Ket.Repo.Migrations.CreateAiFilesBatches do
  use Ecto.Migration
  import Ket.Migration

  @statuses [
    :validating,
    :in_progress,
    :finalizing,
    :completed,
    :failed,
    :expired,
    :cancelling,
    :cancelled
  ]

  # 04 §25.6 (#166): the Files API (`file_`, bytes in Ket.Storage under ai-files/) and the Batch API (`batch_`, one
  # row per batch; items live in the input file, results in the output and error files)
  def change do
    create table(:ai_files) do
      add :env_id, references(:environments), null: false
      id(:key_id)
      add :owner, :text, null: false
      add :purpose, :text, null: false
      add :filename, :text, null: false
      add :bytes, :bigint, null: false
      add :mime, :text, null: false
      add :sha256, :text, null: false
      add :storage_key, :text, null: false
      add :lines, :integer
      add :expires_at, :utc_datetime_usec
      timestamps()
    end

    create index(:ai_files, [:env_id, :id])
    create index(:ai_files, [:expires_at])

    create table(:ai_batches) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      id(:key_id)
      add :owner, :text, null: false
      add :provider_id, references(:ai_providers), null: false
      id(:alias_id)
      add :model, :text, null: false
      add :upstream_model, :text, null: false
      add :endpoint, :text, null: false
      enum(:mode, [:native, :emulated], null: false)
      enum(:status, @statuses, null: false)
      add :upstream_id, :text
      id(:input_file_id, null: false)
      id(:output_file_id)
      id(:error_file_id)
      add :completion_window, :text, null: false
      add :request_counts, :map, null: false, default: %{}
      add :metadata, :map, null: false, default: %{}
      add :errors, :map, null: false, default: fragment("'[]'")
      add :times, :map, null: false, default: %{}
      add :usage, :map, null: false, default: %{}
      add :est_cost_micros, :bigint, null: false, default: 0
      add :cost_micros, :bigint
      add :cursor, :integer, null: false, default: 0
      add :polls, :integer, null: false, default: 0
      add :expires_at, :utc_datetime_usec, null: false
      timestamps()
    end

    create index(:ai_batches, [:env_id, :id])
  end
end
