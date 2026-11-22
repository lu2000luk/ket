defmodule Ket.Repo.Migrations.CreateDebugArtifacts do
  use Ecto.Migration

  # 06 §2.5.4, §2.12.2 (#86): processed debug artifacts (project-level symbolication caches) and their uploads.
  # `debug_id` is text (a lowercase UUID, Breakpad age appended) so both dialects compare it the same way.
  def change do
    create table(:debug_artifact_uploads) do
      add :project_id, references(:projects), null: false
      add :type, :text, null: false
      add :name, :text
      add :release, :text
      add :dist, :text
      add :storage_key, :text, null: false
      add :max_bytes, :bigint, null: false
      add :size_bytes, :bigint
      add :status, :text, null: false, default: "pending"
      add :error, :text
      add :artifact_count, :integer, null: false, default: 0
      add :created_by, :text
      timestamps()
    end

    create index(:debug_artifact_uploads, [:project_id, :inserted_at])

    create table(:debug_artifacts) do
      add :project_id, references(:projects), null: false
      add :upload_id, references(:debug_artifact_uploads), null: false
      add :kind, :text, null: false
      add :debug_id, :text
      add :code_id, :text
      add :arch, :text
      add :release, :text
      add :dist, :text
      add :path, :text
      add :code_file, :text
      add :storage_key, :text, null: false
      add :cache_key, :text
      add :cache_format, :integer
      add :size_bytes, :bigint, null: false
      add :features, :map, null: false, default: fragment("'[]'")
      add :last_used_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :deleted_at, :utc_datetime_usec
    end

    create index(:debug_artifacts, [:project_id, :debug_id])
    create index(:debug_artifacts, [:project_id, :release, :path, :dist])
    create index(:debug_artifacts, [:upload_id])
  end
end
