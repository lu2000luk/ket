defmodule Ket.Repo.Migrations.CreateConfigVars do
  use Ecto.Migration
  import Ket.Migration

  # 03 §11 config vars: a typed key per project with an optional default and one value per environment. Values
  # (and the default) are stored wrapped as `{"v": <json value>}` so scalars fit a JSON object column on both
  # dialects. Keys are unique per project among live vars (soft delete, the key can be reused).
  def change do
    create table(:config_vars) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      enum(:type, [:string, :number, :boolean, :json], null: false)
      add :description, :text
      add :default_value, :map
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:config_vars, [:project_id, :key], where: "deleted_at IS NULL")

    create table(:config_values, primary_key: false) do
      add :config_var_id, references(:config_vars), null: false, primary_key: true
      add :env_id, references(:environments), null: false, primary_key: true
      add :value, :map, null: false
      add :updated_by, :text, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:config_values, [:env_id])
  end
end
