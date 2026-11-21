defmodule Ket.Repo.Migrations.CreateShardState do
  use Ecto.Migration
  import Ket.Migration

  # Persisted per-key state of Ket.Shard owners (01 §7.3). No foreign key to environments: one row of a removed
  # environment must not fail a whole batched flush.
  def change do
    create table(:shard_state, primary_key: false) do
      id(:env_id, null: false, primary_key: true)
      add :subject, :binary, null: false, primary_key: true
      add :state, :binary, null: false
      add :version, :bigint, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end
  end
end
