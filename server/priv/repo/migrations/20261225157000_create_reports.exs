defmodule Ket.Repo.Migrations.CreateReports do
  use Ecto.Migration

  # 02 §10.9 "Reports" (#157): scheduled snapshots of a dashboard or a list of insights (`rpt_`, one env) and their
  # runs (`rpr_`): each run freezes every tile's result into Ket.Storage (kind `report-runs`), delivers a summary
  # through the alert channels and may carry a validated AI narrative and a public share link (token hash only).
  def change do
    create table(:reports) do
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      add :description, :text
      add :source, :map, null: false
      add :schedule, :map, null: false
      add :params, :map, null: false, default: fragment("'{}'")
      add :delivery, :map, null: false, default: fragment("'[]'")
      add :narrative, :boolean, null: false, default: false
      add :enabled, :boolean, null: false, default: true
      add :created_by, :text, null: false
      add :next_run_at, :utc_datetime_usec
      add :last_run_at, :utc_datetime_usec
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create index(:reports, [:env_id])
    create index(:reports, [:next_run_at])

    create table(:report_runs) do
      add :report_id, references(:reports), null: false
      add :env_id, references(:environments), null: false
      add :trigger, :text, null: false, default: "schedule"
      add :status, :text, null: false
      add :ran_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
      add :window_from, :utc_datetime_usec
      add :window_to, :utc_datetime_usec
      add :results_ref, :text
      add :summary, :map, null: false, default: fragment("'{}'")
      add :narrative, :text
      add :narrative_status, :text
      add :deliveries, :map, null: false, default: fragment("'[]'")
      add :error, :map
      add :share_token_hash, :binary
      add :share_expires_at, :utc_datetime_usec
    end

    create index(:report_runs, [:report_id, :ran_at])
    create unique_index(:report_runs, [:share_token_hash])
  end
end
