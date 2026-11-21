defmodule Ket.Repo.Migrations.CreateScriptSchedules do
  use Ecto.Migration

  # 03 §9.1, §10.1: the cron schedules of the env's `schedules.cron:<name>` handlers, synced from the handler
  # registry by `Ket.Scripts.Jobs.Scheduler`, which fires the due ones every minute. `next_run_at` survives restarts.
  # shortcut: script_id is text (no `scripts` table yet); it becomes a uuid FK with the deploy pipeline (#52).
  def change do
    create table(:script_schedules, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      add :script_id, :text, null: false, primary_key: true
      add :name, :text, null: false, primary_key: true
      add :script, :text, null: false
      add :cron, :text, null: false
      add :timezone, :text, null: false
      add :enabled, :boolean, null: false, default: true
      add :catch_up, :boolean, null: false, default: false
      add :next_run_at, :utc_datetime_usec, null: false
      add :last_run_at, :utc_datetime_usec
      timestamps()
    end

    create index(:script_schedules, [:next_run_at],
             where: "enabled",
             name: :script_schedules_due
           )
  end
end
