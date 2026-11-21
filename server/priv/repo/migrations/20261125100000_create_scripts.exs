defmodule Ket.Repo.Migrations.CreateScripts do
  use Ecto.Migration
  import Ket.Migration

  # 03 §9.1: scripts, their immutable built versions, the denormalized hook manifest, deployments per env and track,
  # and the schedules materialized from the deployed manifest.
  def change do
    create table(:scripts) do
      add :project_id, references(:projects), null: false
      add :slug, :text, null: false
      add :name, :text, null: false
      add :description, :text
      enum(:runtime, [:js, :elixir], null: false, default: "js")
      enum(:origin, [:dashboard, :cli, :agent, :template, :git], null: false)
      add :created_by, :text, null: false
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    # As built: unique among live scripts, so a deleted slug can be reused
    create unique_index(:scripts, [:project_id, :slug],
             where: "deleted_at IS NULL",
             name: :scripts_project_id_slug_index
           )

    create table(:script_versions) do
      add :script_id, references(:scripts), null: false
      id(:project_id, null: false)
      add :number, :integer, null: false
      enum(:status, [:building, :ready, :failed], null: false)
      add :api_version, :text, null: false
      add :compat_date, :text, null: false
      add :bundle_sha256, :binary
      add :bundle_bytes, :integer
      add :source_sha256, :binary
      add :sourcemap_sha256, :binary
      add :manifest, :map, null: false, default: fragment("'{}'")
      add :deps, :map, null: false, default: fragment("'{}'")
      add :diagnostics, :map, null: false, default: fragment("'[]'")
      add :message, :text
      add :git_sha, :text
      add :tree_sha, :binary
      add :elixir_module, :text
      add :build_ms, :integer
      add :created_by, :text, null: false
      timestamps(updated_at: false)
    end

    create unique_index(:script_versions, [:script_id, :number])

    create table(:script_hooks, primary_key: false) do
      add :script_version_id, references(:script_versions), null: false, primary_key: true
      add :hook_id, :text, null: false, primary_key: true
      add :durable, :boolean, null: false, default: false
      add :timeout_ms, :integer, null: false
      add :priority, :integer, null: false, default: 100
      add :options, :map, null: false, default: fragment("'{}'")
    end

    create table(:script_deployments) do
      add :env_id, references(:environments), null: false
      add :script_id, references(:scripts), null: false
      add :script_version_id, references(:script_versions), null: false
      enum(:track, [:stable, :canary], null: false)
      add :branch, :text, null: false, default: ""
      # inline CHECK (SQLite cannot add one later), as Ket.Migration.enum/3 does
      if Ket.Repo.dialect(repo()) == :postgres,
        do:
          add(:rollout_bp, :"integer CHECK (rollout_bp BETWEEN 0 AND 10000)",
            null: false,
            default: 10_000
          ),
        else:
          add(:rollout_bp, :integer,
            null: false,
            default: 10_000,
            check: "rollout_bp BETWEEN 0 AND 10000"
          )

      enum(:status, [:active, :paused, :superseded, :rolled_back, :quarantined], null: false)
      add :granted_caps, :map, null: false
      add :auto_rollback, :map, null: false, default: fragment("'{}'")
      id(:previous_id)
      add :reason, :text
      add :created_by, :text, null: false
      add :approved_by, :text
      timestamps(updated_at: false)
      add :ended_at, :utc_datetime_usec
    end

    # As built: quarantined rows also hold the slot (they are paused by the watchdog, 03 §3.4)
    create unique_index(:script_deployments, [:env_id, :script_id, :track, :branch],
             where: "status IN ('active','paused','quarantined')",
             name: :script_deployments_one_active
           )

    create index(:script_deployments, [:env_id, :inserted_at])

    create table(:script_schedules, primary_key: false) do
      id(:env_id, null: false, primary_key: true)
      id(:script_id, null: false, primary_key: true)
      add :name, :text, null: false, primary_key: true
      add :cron, :text, null: false
      add :timezone, :text, null: false
      add :enabled, :boolean, null: false, default: true
      add :catch_up, :boolean, null: false, default: false
      add :next_run_at, :utc_datetime_usec, null: false
      add :last_run_at, :utc_datetime_usec
    end

    create index(:script_schedules, [:next_run_at],
             where: "enabled",
             name: :script_schedules_due
           )
  end
end
