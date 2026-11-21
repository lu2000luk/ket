defmodule Ket.Repo.Migrations.CreateFlags do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.1: definition (project) + state (one row per flag × env) + revision log. Target sets, scheduled changes,
  # rollout plans and code refs come with their roadmap steps.
  def change do
    create table(:flags) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :description, :text

      enum(:value_type, [:boolean, :string, :number, :integer, :enum, :json, :branch],
        null: false
      )

      add :variants, :map, null: false
      add :value_schema, :map
      add :enum_values, :map
      add :branch_scope, :map
      add :branch_priority, :integer
      add :salt, :text, null: false
      enum(:lifecycle, [:temporary, :permanent], null: false, default: "temporary")
      add :owner_member_id, references(:members)
      add :tags, :map, null: false, default: fragment("'[]'")
      add :expires_on, :date
      add :client_visible, :boolean, null: false, default: true
      add :archived_at, :utc_datetime_usec
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:flags, [:project_id, :key])

    create table(:flag_env_states, primary_key: false) do
      add :flag_id, references(:flags), null: false, primary_key: true
      add :env_id, references(:environments), null: false, primary_key: true
      add :version, :integer, null: false, default: 1
      add :enabled, :boolean, null: false, default: false
      add :off_variant, :text, null: false
      add :default_serve, :map, null: false
      add :rules, :map, null: false, default: fragment("'[]'")
      add :targets, :map, null: false, default: fragment("'{}'")
      add :prerequisites, :map, null: false, default: fragment("'[]'")
      add :bucket_by, :text, null: false, default: "user"
      add :track_exposures, :boolean, null: false, default: true
      add :hook_enabled, :boolean, null: false, default: false
      add :allow_user_overrides, :boolean, null: false, default: false
      add :allow_script_control, :boolean, null: false, default: false
      enum(:locality, [:local, :server], null: false)
      add :updated_by, :text
      timestamps()
    end

    create index(:flag_env_states, [:env_id])

    # env_id null = definition revision
    create table(:flag_revisions) do
      id(:flag_id, null: false)
      id(:env_id)
      add :version, :integer, null: false
      add :state, :map, null: false
      add :actor_kind, :text, null: false
      add :actor_id, :text, null: false
      add :comment, :text
      timestamps(updated_at: false)
    end

    create unique_index(:flag_revisions, [:flag_id, :env_id, :version])
  end
end
