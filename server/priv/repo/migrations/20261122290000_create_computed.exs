defmodule Ket.Repo.Migrations.CreateComputed do
  use Ecto.Migration
  import Ket.Migration

  # 02 §11.1. `value` is JSON text (a scalar is a valid value, as in `user_kv_entries`). A delete keeps the row as a
  # tombstone (`value` 'null', `expires_at` = delete time) so `version` stays monotonic and an old ETag never matches
  # a later value.
  def change do
    create table(:computed_definitions) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      enum(:scope, [:global, :user], null: false)
      enum(:visibility, [:secret, :public_verified, :public], null: false)
      add :ttl_seconds, :integer
      add :value_schema, :map
      add :description, :text
      add :webhook, :boolean, null: false, default: false
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:computed_definitions, [:project_id, :key])

    create table(:computed_values, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      add :definition_id, references(:computed_definitions), null: false, primary_key: true
      add :subject, :text, null: false, default: "", primary_key: true
      add :value, :text, null: false
      add :version, :bigint, null: false
      add :computed_by, :text, null: false
      add :expires_at, :utc_datetime_usec
      add :updated_at, :utc_datetime_usec, null: false
    end
  end
end
