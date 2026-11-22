defmodule Ket.Repo.Migrations.CreateGit do
  use Ecto.Migration
  import Ket.Migration

  # 03 §21.3: one git repository per project as a view over the app DB (objects, refs, ref log), plus the R-19
  # `surfaces` restriction on API keys that git auth checks (01 §4.3, §4.6). `deploy_requests` and `git_remotes`
  # arrive with #159 and #161.
  def change do
    create table(:git_repos) do
      add :project_id, references(:projects), null: false
      add :default_branch, :text, null: false, default: "main"
      add :settings, :map, null: false, default: fragment("'{}'")
      timestamps()
    end

    create unique_index(:git_repos, [:project_id])

    create table(:git_objects, primary_key: false) do
      id(:project_id, null: false, primary_key: true)
      add :sha, :binary, null: false, primary_key: true
      add :type, :integer, null: false
      add :size, :integer, null: false
      add :data, :binary
      add :storage_key, :text
      timestamps(updated_at: false)
    end

    # GC (03 §21.8) scans a project's objects by age
    create index(:git_objects, [:project_id, :inserted_at])

    create table(:git_refs, primary_key: false) do
      add :repo_id, references(:git_repos), null: false, primary_key: true
      add :name, :text, null: false, primary_key: true
      add :sha, :binary, null: false
      add :version, :bigint, null: false
      add :updated_by, :text, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create table(:git_ref_log) do
      add :repo_id, references(:git_repos), null: false
      add :name, :text, null: false
      add :old_sha, :binary
      add :new_sha, :binary
      add :actor, :text, null: false
      enum(:via, [:push, :dashboard, :api, :remote, :system], null: false)
      add :deployment_ids, :map, null: false, default: fragment("'[]'")
      id(:deploy_request_id)
      timestamps(updated_at: false)
    end

    create index(:git_ref_log, [:repo_id, :inserted_at])

    alter table(:api_keys) do
      add :surfaces, :map, null: false, default: fragment("'[\"rest\",\"mcp\",\"git\"]'")
    end
  end
end
