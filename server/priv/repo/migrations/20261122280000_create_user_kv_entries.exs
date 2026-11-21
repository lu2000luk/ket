defmodule Ket.Repo.Migrations.CreateUserKvEntries do
  use Ecto.Migration
  import Ket.Migration

  # User Store rows (02 §9.5), written by the shard flush of the user's KV key (`Ket.UserKV.Store`). No foreign key to
  # environments (one row of a removed environment must not fail a batched flush). `value` is JSON text: a scalar is a
  # valid value, which `jsonb` maps and `Ket.Types.JSON` would not take on both adapters.
  def change do
    create table(:user_kv_entries, primary_key: false) do
      id(:env_id, null: false, primary_key: true)
      id(:user_id, null: false, primary_key: true)
      add :key, :text, null: false, primary_key: true
      add :value, :text, null: false
      add :version, :bigint, null: false
      add :expires_at, :utc_datetime_usec
      add :updated_by, :text, null: false
      timestamps()
    end

    create index(:user_kv_entries, [:expires_at], where: "expires_at IS NOT NULL")
  end
end
