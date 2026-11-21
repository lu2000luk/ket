defmodule Ket.Repo.Migrations.CreateRegistries do
  use Ecto.Migration
  import Ket.Migration

  # 01 §4.8; no CHECK on `key`/`category` beyond `kind`: values are strings, validated by Ket.Tenancy
  def change do
    create table(:registries, primary_key: false) do
      add :project_id, references(:projects), null: false, primary_key: true
      enum(:kind, [:platform, :device_type, :feedback_source], null: false, primary_key: true)
      add :key, :text, null: false, primary_key: true
      add :label, :text, null: false
      add :icon, :text
      add :category, :text
      add :builtin, :boolean, null: false, default: false
      add :archived_at, :utc_datetime_usec
      timestamps()
    end
  end
end
