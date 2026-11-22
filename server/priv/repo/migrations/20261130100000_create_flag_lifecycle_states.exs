defmodule Ket.Repo.Migrations.CreateFlagLifecycleStates do
  use Ecto.Migration

  # 05 §7.2 (#71): what the lifecycle job last computed per flag (the list badge), when it became stale, when its
  # code references disappeared and which notifications went out; `archive_ended_for` = the `archived_at` whose
  # 30-day grace (OD-49) already ended, so the payloads were rebuilt once without it.
  def change do
    create table(:flag_lifecycle_states, primary_key: false) do
      add :flag_id, references(:flags), null: false, primary_key: true
      add :project_id, references(:projects), null: false
      add :status, :text
      add :checked_at, :utc_datetime_usec
      add :stale_since, :utc_datetime_usec
      add :refs_removed_at, :utc_datetime_usec
      add :refs_notified_at, :utc_datetime_usec
      add :archive_ended_for, :utc_datetime_usec
      timestamps()
    end

    create index(:flag_lifecycle_states, [:project_id])
  end
end
