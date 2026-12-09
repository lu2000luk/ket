defmodule Ket.Repo.Migrations.CreateForgeSources do
  use Ecto.Migration
  import Ket.Migration

  # 14 §5–§6 (R-32, #265–#267) `Ket.Forges`: a project's release source and debug artifact source on a forge
  # integration (`fsr_`, one of each per project), the commits of each forge release (`release_commits`, from the
  # compare APIs, newest first by `position`), the forge fields of `releases`, the suspect commits of crash issues
  # (`paths` of the in-app frames recorded by the issue writer, `commits` ranked once the release has commits) and
  # the checksum and origin of debug artifact uploads (dedupe of forge files).
  def change do
    create table(:forge_sources) do
      add :project_id, references(:projects), null: false
      enum(:type, ~w(release artifact), null: false)
      id(:integration_id, null: false)
      add :repository, :text, null: false
      add :config, :map, null: false, default: fragment("'{}'")
      add :cursor, :map, null: false, default: fragment("'{}'")
      add :enabled, :boolean, null: false, default: true
      enum(:status, ~w(new ok error), null: false, default: "new")
      add :last_error, :text
      add :stats, :map, null: false, default: fragment("'{}'")
      add :last_sync_at, :utc_datetime_usec
      add :next_sync_at, :utc_datetime_usec
      add :created_by, :text, null: false
      timestamps()
    end

    create unique_index(:forge_sources, [:project_id, :type])
    create index(:forge_sources, [:integration_id])
    create index(:forge_sources, [:next_sync_at])

    create table(:release_commits) do
      add :release_id, references(:releases, on_delete: :delete_all), null: false
      add :position, :integer, null: false
      add :sha, :text, null: false
      add :parent_sha, :text
      add :author_name, :text
      add :author_email, :text
      add :authored_at, :utc_datetime_usec
      add :message, :text
      add :url, :text
      add :files, :map, null: false, default: fragment("'[]'")
    end

    create unique_index(:release_commits, [:release_id, :position])

    alter table(:releases) do
      add :source, :text, null: false, default: "sdk"
      id(:integration_id)
      add :external_url, :text
      add :commit_sha, :text
      add :notes, :text
      add :released_at, :utc_datetime_usec
      add :prerelease, :boolean, null: false, default: false
      add :commits_truncated, :boolean, null: false, default: false
    end

    create index(:releases, [:project_id, :commit_sha])

    alter table(:issues) do
      add :suspect_commits, :map
    end

    alter table(:debug_artifact_uploads) do
      add :sha256, :text
      add :source, :text, null: false, default: "api"
    end

    create index(:debug_artifact_uploads, [:project_id, :sha256])
  end
end
