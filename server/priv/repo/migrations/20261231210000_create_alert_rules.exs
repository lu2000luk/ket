defmodule Ket.Repo.Migrations.CreateAlertRules do
  use Ecto.Migration
  import Ket.Migration

  # 12 §4 (R-30) ops alert rules: threshold and event rules at org (project_id NULL, the instance rules of
  # /admin/alerts), project or env level; incidents of every source (ops rules, crash rules, external alert
  # sources) with one open incident per (org, dedup key); per-scope settings (default routes, quiet hours); and one
  # delivery row per (incident, route, transition), which is also the suppressed/deferred record of quiet hours.
  def change do
    create table(:alert_rules) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects)
      add :env_id, references(:environments)
      add :name, :text, null: false
      enum(:kind, [:threshold, :event], null: false, default: "threshold")
      add :metric, :text, null: false
      add :filters, :map, null: false
      add :aggregation, :text
      add :op, :text
      add :threshold, :float
      add :window_s, :integer, null: false, default: 300
      add :for_s, :integer, null: false, default: 0
      add :resolve_after, :integer, null: false, default: 2
      enum(:no_data, [:keep, :ok, :alert], null: false, default: "keep")
      add :group_by, :map, null: false
      enum(:severity, [:critical, :error, :warning, :info], null: false, default: "warning")
      add :routes, :map, null: false
      add :repeat_interval_s, :integer, null: false, default: 14_400
      add :muted_until, :utc_datetime_usec
      add :enabled, :boolean, null: false, default: true
      add :seeded, :boolean, null: false, default: false
      add :created_by, :text, null: false
      timestamps()
    end

    create index(:alert_rules, [:org_id, :project_id, :env_id])

    create table(:alert_incidents) do
      id(:rule_id)
      add :source, :text, null: false
      id(:integration_id)
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects)
      add :env_id, references(:environments)
      add :dedup_key, :text, null: false
      enum(:state, [:pending, :firing, :resolved], null: false)
      enum(:severity, [:critical, :error, :warning, :info], null: false)
      add :title, :text, null: false
      add :summary, :text
      add :labels, :map, null: false
      add :value, :float
      add :ok_count, :integer, null: false, default: 0
      add :transitions, :map, null: false
      add :flapping, :boolean, null: false, default: false
      add :started_at, :utc_datetime_usec, null: false
      add :firing_at, :utc_datetime_usec
      add :resolved_at, :utc_datetime_usec
      add :last_eval_at, :utc_datetime_usec
      add :last_notified_at, :utc_datetime_usec
      add :acked_by, :text
      add :acked_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:alert_incidents, [:org_id, :dedup_key, :started_at])
    create index(:alert_incidents, [:org_id, :state, :started_at])
    create index(:alert_incidents, [:rule_id, :dedup_key])

    create table(:alert_settings) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects)
      add :env_id, references(:environments)
      add :default_routes, :map, null: false
      add :quiet_hours, :map
      timestamps()
    end

    create unique_index(:alert_settings, [:org_id], where: "project_id IS NULL")

    create unique_index(:alert_settings, [:project_id],
             where: "project_id IS NOT NULL AND env_id IS NULL"
           )

    create unique_index(:alert_settings, [:env_id], where: "env_id IS NOT NULL")

    create table(:alert_deliveries) do
      id(:incident_id, null: false)
      add :org_id, references(:orgs), null: false
      add :integration, :text, null: false
      add :route, :map

      enum(:transition, [:firing, :resolved, :repeat, :summary, :test], null: false)

      enum(:status, [:pending, :sent, :failed, :suppressed, :deferred, :summarized], null: false)

      add :error, :text
      add :attempts, :integer, null: false, default: 0
      add :sent_at, :utc_datetime_usec
      timestamps()
    end

    create index(:alert_deliveries, [:incident_id, :inserted_at])
    create index(:alert_deliveries, [:org_id, :status])
  end
end
