defmodule Ket.Repo.Migrations.CreateIntegrations do
  use Ecto.Migration
  import Ket.Migration

  # 12 §2.2 (R-30) `Ket.Integrations`: installs at org (project_id NULL), project (env_id NULL) or environment level,
  # credentials as a Ket.Vault envelope, per-env overrides of a project install (or env disables of an org install)
  # and one run row per sync, backfill, health check or test. Names are unique per scope: three partial indexes,
  # since NULLs never collide in a plain unique index. `failures` counts consecutive failed health checks.
  def change do
    create table(:integrations) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects)
      add :env_id, references(:environments)
      add :kind, :text, null: false
      add :name, :text, null: false
      add :provides, :map, null: false
      add :config, :map, null: false
      add :credentials_enc, :binary
      add :kid, :text
      id(:whk_id)
      id(:cnn_id)

      enum(:status, [:unknown, :ok, :degraded, :failing, :disabled],
        null: false,
        default: "unknown"
      )

      add :failures, :integer, null: false, default: 0
      add :last_check_at, :utc_datetime_usec
      add :last_error, :text
      add :cursor, :map, null: false
      add :enabled, :boolean, null: false, default: true
      add :created_by, :text, null: false
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    # default (column) names: libSQL reports a unique violation by its columns, not the index name
    create unique_index(:integrations, [:org_id, :name],
             where: "project_id IS NULL AND deleted_at IS NULL"
           )

    create unique_index(:integrations, [:project_id, :name],
             where: "project_id IS NOT NULL AND env_id IS NULL AND deleted_at IS NULL"
           )

    create unique_index(:integrations, [:env_id, :name],
             where: "env_id IS NOT NULL AND deleted_at IS NULL"
           )

    create index(:integrations, [:whk_id])

    create table(:integration_env_overrides, primary_key: false) do
      add :integration_id, references(:integrations), null: false, primary_key: true
      add :env_id, references(:environments), null: false, primary_key: true
      add :config, :map, null: false
      add :credentials_enc, :binary
      add :kid, :text
      add :disabled, :boolean, null: false, default: false
      timestamps()
    end

    create index(:integration_env_overrides, [:env_id])

    create table(:integration_runs) do
      add :integration_id, references(:integrations), null: false
      add :env_id, references(:environments)
      enum(:kind, [:health, :sync, :backfill, :test], null: false)
      enum(:status, [:running, :ok, :partial, :error, :cancelled], null: false)
      add :params, :map
      add :stats, :map, null: false
      add :error, :text
      add :job_id, :bigint
      add :created_by, :text
      add :started_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
    end

    create index(:integration_runs, [:integration_id, :started_at])
    create index(:integration_runs, [:started_at])
  end
end
