defmodule Ket.Repo.Migrations.CreateCrmSync do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.3, §14.3 (R-28, roadmap #120): CRM sync. `sync_destinations` (`sdn_`): one connected CRM or signed webhook
  # of an env; `audience_syncs` (`asy_`): one cohort and a property set to one destination. As built: the last synced
  # state per (sync, user) is the app-DB table `audience_sync_members` (not the CH `audience_sync_members` the plan
  # sketched): it carries the remote record id and `ket_created` the write path updates per accepted record, and it
  # works on every analytics backend; `dsr` marks a row a data subject request erased, to be removed remotely.
  def change do
    create table(:sync_destinations) do
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      enum(:kind, [:webhook, :hubspot, :salesforce, :intercom, :twenty], null: false)
      add :config, :map, null: false
      add :secret_ct, :binary, null: false
      add :verified_at, :utc_datetime_usec
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create index(:sync_destinations, [:env_id])
    create unique_index(:sync_destinations, [:env_id, :name], where: "deleted_at IS NULL")

    create table(:audience_syncs) do
      add :env_id, references(:environments), null: false
      add :destination_id, references(:sync_destinations), null: false
      enum(:kind, [:crm, :ad_audience], null: false)
      add :cohort_id, references(:cohorts), null: false
      add :membership, :map, null: false
      add :properties, :map, null: false
      enum(:match_on, [:email, :app_user_id], null: false, default: "email")
      enum(:on_exit, [:unset, :delete, :keep], null: false, default: "unset")
      add :destination_ref, :text

      enum(:schedule, [:every_15m, :every_1h, :every_6h, :daily, :manual],
        null: false,
        default: "every_1h"
      )

      enum(:status, [:active, :paused, :failing], null: false)
      add :failure_streak, :integer, null: false, default: 0
      add :last_synced_at, :utc_datetime_usec
      add :last_result, :map
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create index(:audience_syncs, [:env_id])
    create index(:audience_syncs, [:destination_id])

    create table(:audience_sync_members, primary_key: false) do
      add :sync_id, references(:audience_syncs, on_delete: :delete_all),
        null: false,
        primary_key: true

      id(:user_id, null: false, primary_key: true)
      add :env_id, references(:environments), null: false
      add :id_hash, :text, null: false
      add :props_hash, :bigint, null: false
      add :remote_id, :text
      add :ket_created, :boolean, null: false, default: false
      add :dsr, :boolean, null: false, default: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:audience_sync_members, [:env_id, :user_id])
  end
end
