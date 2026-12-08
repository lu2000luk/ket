defmodule Ket.Repo.Migrations.CreateAdSpend do
  use Ecto.Migration
  import Ket.Migration

  # 22 §9, §23.2 (R-41, R-41b, #422) `Ket.AdSpend`: spend sources (`ads_`, env level) and their runs. The runs are
  # `isr_` rows of their own table until the analytics import framework (#243) absorbs them into
  # `integration_runs`; `cursor` there keeps a backfill's next window for resume. `last_synced_day` is the
  # source's import cursor (the restatement window starts `restatement_days` before it); `cursor` holds the
  # sheet ETag/Last-Modified, the sunset warning already sent and similar per-kind state. `script_state_enc` is a
  # Ket.Vault envelope (≤ 16 KiB of JSON a script source keeps between runs).
  def change do
    create table(:ad_spend_sources) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      enum(:kind, ~w(integration upload sheet object_store table script), null: false)
      id(:integration_id)
      add :platform, :text, null: false
      add :accounts, :map, null: false, default: fragment("'[]'")
      enum(:level, ~w(campaign ad_group ad), null: false, default: "campaign")
      add :restatement_days, :integer, null: false, default: 7
      add :schedule_hours, :integer, null: false, default: 6
      add :api_version, :text
      add :conversions, :map, null: false, default: fragment("'{}'")
      add :column_map, :map, null: false, default: fragment("'{}'")
      add :currency, :text
      add :url, :text
      add :script, :text
      add :job, :text
      add :template, :text
      add :file, :map
      add :table_ref, :map
      add :script_state_enc, :binary
      add :kid, :text
      enum(:status, ~w(new ok degraded failing), null: false, default: "new")
      add :status_reason, :text
      add :failures, :integer, null: false, default: 0
      add :enabled, :boolean, null: false, default: true
      add :last_synced_day, :date
      add :cursor, :map, null: false, default: fragment("'{}'")
      add :last_sync_at, :utc_datetime_usec
      add :last_success_at, :utc_datetime_usec
      add :last_error, :text
      add :next_sync_at, :utc_datetime_usec
      add :created_by, :text, null: false
      timestamps()
    end

    create unique_index(:ad_spend_sources, [:env_id, :name])
    create index(:ad_spend_sources, [:next_sync_at])
    create index(:ad_spend_sources, [:integration_id])

    create table(:ad_spend_runs) do
      add :source_id, references(:ad_spend_sources, on_delete: :delete_all), null: false
      add :env_id, references(:environments), null: false
      enum(:kind, ~w(sync backfill upload repin recompute_fx), null: false)
      enum(:status, ~w(running ok partial error cancelled), null: false)
      add :params, :map, null: false, default: fragment("'{}'")
      add :stats, :map, null: false, default: fragment("'{}'")
      add :cursor, :map, null: false, default: fragment("'{}'")
      add :error, :text
      add :job_id, :bigint
      add :created_by, :text, null: false
      add :started_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
    end

    create index(:ad_spend_runs, [:source_id, :started_at])
    create index(:ad_spend_runs, [:started_at])
  end
end
