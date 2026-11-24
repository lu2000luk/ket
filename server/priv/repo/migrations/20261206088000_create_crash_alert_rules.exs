defmodule Ket.Repo.Migrations.CreateCrashAlertRules do
  use Ecto.Migration
  import Ket.Migration

  # 06 §2.10, §2.12.2 (#88): env-level crash alert rules (`alr_`). `conditions`, `filters` and `actions` are JSON
  # lists validated by `Ket.Crashes.AlertRules`; `digest` (hour | day | week) turns the rule's email actions into a
  # digest of new issues, `digest_sent_at` is the end of the last digest window sent.
  def change do
    create table(:crash_alert_rules) do
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      enum(:match, [:any, :all], null: false)
      add :conditions, :map, null: false, default: fragment("'[]'")
      add :filters, :map, null: false, default: fragment("'[]'")
      add :actions, :map, null: false, default: fragment("'[]'")
      add :action_interval_s, :integer, null: false, default: 1800
      add :digest, :text
      add :digest_sent_at, :utc_datetime_usec
      add :enabled, :boolean, null: false, default: true
      add :created_by, :text
      timestamps()
    end

    create index(:crash_alert_rules, [:env_id])
  end
end
