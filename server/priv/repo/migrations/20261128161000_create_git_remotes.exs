defmodule Ket.Repo.Migrations.CreateGitRemotes do
  use Ecto.Migration
  import Ket.Migration

  # 03 §21.3, §21.6: a linked GitHub / GitLab / Gitea repository pull-mirrored into a project's repo. `project_id`
  # and `env_id` (whose value of the `auth_secret` project secret is the token and which holds the webhook
  # endpoint), `kind`, `username`, `canary_percent`, `enabled` and `last_sync_at` are added to the plan's columns.
  def change do
    create table(:git_remotes) do
      add :repo_id, references(:git_repos), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      enum(:kind, [:github, :gitlab, :gitea], null: false)
      add :url, :text, null: false
      add :username, :text
      add :auth_secret, :text
      add :path_prefix, :text, null: false, default: ""
      add :branch_map, :map, null: false
      enum(:auto_deploy, [:off, :canary, :stable], null: false, default: "off")
      add :canary_percent, :integer, null: false, default: 10
      id(:webhook_id)
      add :poll_seconds, :integer, null: false, default: 300
      add :enabled, :boolean, null: false, default: true
      add :state, :map, null: false, default: fragment("'{}'")
      add :last_sync_at, :utc_datetime_usec
      add :created_by, :text, null: false
      timestamps()
    end

    create index(:git_remotes, [:project_id, :inserted_at])
    create index(:git_remotes, [:repo_id])
    create unique_index(:git_remotes, [:webhook_id])
  end
end
