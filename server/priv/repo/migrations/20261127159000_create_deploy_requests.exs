defmodule Ket.Repo.Migrations.CreateDeployRequests do
  use Ecto.Migration
  import Ket.Migration

  # 03 §21.3: a deploy waiting for an environment's approval gate (01 §4.5), written by a push to `env/<env>`, a
  # dashboard deploy to a protected env, or a branch deployment (#160). At most one pending per (env, branch).
  def change do
    create table(:deploy_requests) do
      add :env_id, references(:environments), null: false
      add :repo_id, references(:git_repos), null: false
      add :branch, :text, null: false
      add :commit_sha, :binary, null: false
      add :changes, :map, null: false
      add :cap_diff, :map, null: false, default: fragment("'{}'")
      enum(:source, [:push, :dashboard, :api, :remote, :flag], null: false)
      enum(:status, [:pending, :applied, :rejected, :superseded, :failed], null: false)
      add :reason, :text
      add :message, :text
      add :created_by, :text, null: false
      add :decided_by, :text
      timestamps()
    end

    create unique_index(:deploy_requests, [:env_id, :branch],
             where: "status = 'pending'",
             name: :deploy_requests_one_pending
           )

    create index(:deploy_requests, [:env_id, :inserted_at])
  end
end
