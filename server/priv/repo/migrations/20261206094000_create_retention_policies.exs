defmodule Ket.Repo.Migrations.CreateRetentionPolicies do
  use Ecto.Migration

  # 06 §5.5.1: one row per (env, data_kind) whose retention differs from the default; no row = the default.
  def change do
    create table(:retention_policies, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      add :data_kind, :text, null: false, primary_key: true
      add :days, :integer, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end
  end
end
