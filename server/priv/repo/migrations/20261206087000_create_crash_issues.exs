defmodule Ket.Repo.Migrations.CreateCrashIssues do
  use Ecto.Migration
  import Ket.Migration

  # 06 §2.7, §2.12.2 (#87): releases (project-level) and deploy markers (env-level), the per-project short-number
  # counter, issues keyed by their deterministic UUIDv8 `iss_` id (06 §2.6), the merge map and the activity log.
  # `fingerprint` is the 16-byte fingerprint as 32 lowercase hex chars (text compares the same on both dialects);
  # `merged_into_id` marks an issue merged into another (hidden from lists, its fingerprints routed to the target).
  def change do
    create table(:releases) do
      add :project_id, references(:projects), null: false
      add :version, :text, null: false
      add :semver_sort, :text
      add :first_seen_at, :utc_datetime_usec, null: false
      timestamps()
    end

    create unique_index(:releases, [:project_id, :version])
    create index(:releases, [:project_id, :first_seen_at])

    create table(:release_deploys) do
      add :release_id, references(:releases), null: false
      add :env_id, references(:environments), null: false
      add :deployed_at, :utc_datetime_usec, null: false
      add :url, :text
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:release_deploys, [:env_id, :deployed_at])
    create index(:release_deploys, [:release_id])

    create table(:project_counters, primary_key: false) do
      add :project_id, references(:projects), null: false, primary_key: true
      add :next_issue, :bigint, null: false, default: 1
    end

    create table(:issues) do
      add :env_id, references(:environments), null: false
      add :project_id, references(:projects), null: false
      add :short_number, :bigint, null: false
      add :fingerprint, :text, null: false
      add :grouping_version, :integer, null: false
      add :title, :text, null: false
      add :culprit, :text
      add :platform, :text, null: false
      add :level, :text, null: false
      enum(:status, [:unresolved, :resolved, :ignored], null: false)
      enum(:substatus, [:new, :ongoing, :regressed, :escalating], null: false)
      add :resolution, :map
      add :ignore_condition, :map
      add :priority, :integer, null: false
      add :priority_override, :integer
      add :assignee_member_id, references(:members)
      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
      add :times_seen, :bigint, null: false, default: 0
      add :first_release, :text
      add :last_release, :text
      add :resolved_at, :utc_datetime_usec
      add :regressed_at, :utc_datetime_usec
      add :ignored_at, :utc_datetime_usec
      add :reprocessed, :boolean, null: false, default: false
      add :merged_into_id, references(:issues)
      add :links, :map, null: false, default: fragment("'[]'")
      timestamps()
    end

    create unique_index(:issues, [:project_id, :short_number])
    create index(:issues, [:env_id, :status, :last_seen_at, :id])
    create index(:issues, [:assignee_member_id, :status])

    create table(:issue_fingerprints, primary_key: false) do
      id(:env_id, null: false, primary_key: true)
      add :fingerprint, :text, null: false, primary_key: true
      add :issue_id, references(:issues), null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create table(:issue_activities) do
      add :issue_id, references(:issues), null: false
      add :kind, :text, null: false
      add :actor_kind, :text, null: false
      add :actor_id, :text
      add :data, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:issue_activities, [:issue_id, :inserted_at])
  end
end
