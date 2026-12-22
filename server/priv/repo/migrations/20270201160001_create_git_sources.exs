defmodule Ket.Repo.Migrations.CreateGitSources do
  use Ecto.Migration
  import Ket.Migration

  # 14 §7 (R-32, #268) `Ket.GitSource`: a project whose primary repository is on a forge. `git_repos.forge_url` set
  # makes Ket's repository a follower (`Ket.Git.Apply` refuses every other write); `git_sources` holds the
  # configuration and sync state, `git_source_refs` what each forge branch and tag was last imported as,
  # `git_forge_writes` the writes Ket sends to the forge (pending, deferred, failed) and `forge_pull_requests` the
  # pull/merge requests they became.
  def change do
    alter table(:git_repos) do
      add :forge_url, :text
    end

    create table(:git_sources) do
      add :project_id, references(:projects), null: false
      enum(:mode, ~w(ket forge), null: false, default: "forge")
      id(:integration_id, null: false)
      add :repository, :text, null: false
      add :clone_url, :text, null: false
      add :web_url, :text
      add :default_branch, :text
      add :path_prefix, :text, null: false, default: ""
      add :branch_map, :map, null: false, default: fragment("'[]'")
      enum(:write_via, ~w(auto push api), null: false, default: "auto")
      enum(:protected, ~w(pull_request refuse), null: false, default: "pull_request")
      add :branch_prefix, :text, null: false, default: "ket/"
      add :poll_seconds, :integer, null: false, default: 60
      add :write_timeout_s, :integer, null: false, default: 60
      add :max_fetch_mib, :integer, null: false, default: 200
      add :fetch_timeout_s, :integer, null: false, default: 600
      add :alert_after, :integer, null: false, default: 3
      add :write_log_days, :integer, null: false, default: 90
      enum(:status, ~w(new ok error), null: false, default: "new")
      add :last_error, :text
      add :failures, :integer, null: false, default: 0
      add :last_trigger, :text
      add :last_sync_at, :utc_datetime_usec
      add :created_by, :text, null: false
      timestamps()
    end

    create unique_index(:git_sources, [:project_id])
    create index(:git_sources, [:integration_id])

    create table(:git_source_refs, primary_key: false) do
      add :source_id, references(:git_sources, on_delete: :delete_all),
        primary_key: true,
        null: false

      add :name, :text, primary_key: true, null: false
      add :local, :text, null: false
      add :sha, :text
      add :commit, :text
      add :error, :text
      add :synced_at, :utc_datetime_usec, null: false
    end

    create table(:git_forge_writes) do
      add :source_id, references(:git_sources, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :local, :text, null: false
      add :commit, :text
      add :forge_sha, :text
      enum(:status, ~w(queued pending done pull_request failed), null: false, default: "pending")
      add :actor_id, :text, null: false
      add :message, :text
      add :changes, :map
      add :error, :text
      timestamps()
    end

    create index(:git_forge_writes, [:source_id, :status, :inserted_at])
    create index(:git_forge_writes, [:source_id, :forge_sha])

    create table(:forge_pull_requests) do
      add :project_id, references(:projects), null: false
      id(:integration_id, null: false)
      add :repository, :text, null: false
      add :number, :integer, null: false
      add :url, :text
      add :title, :text
      add :source_branch, :text, null: false
      add :target_branch, :text, null: false
      add :head_sha, :text
      enum(:state, ~w(open merged closed), null: false, default: "open")
      add :opened_by_ket, :boolean, null: false, default: false
      add :created_by, :text
      add :reason, :text
      timestamps()
    end

    create unique_index(:forge_pull_requests, [:project_id, :integration_id, :repository, :number])

    create index(:forge_pull_requests, [:project_id, :state, :inserted_at])
  end
end
