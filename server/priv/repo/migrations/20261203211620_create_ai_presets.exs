defmodule Ket.Repo.Migrations.CreateAiPresets do
  use Ecto.Migration

  # 04 §25.1: request presets (project-level, `pst_`), immutable versions, and per-env labels that pin a version.
  # Names are unique among live presets only (soft delete).
  def change do
    create table(:ai_presets) do
      add :project_id, references(:projects), null: false
      add :name, :text, null: false
      add :description, :text
      add :latest_version, :integer, null: false, default: 1
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:ai_presets, [:project_id, :name], where: "deleted_at IS NULL")

    create table(:ai_preset_versions, primary_key: false) do
      add :preset_id, references(:ai_presets), null: false, primary_key: true
      add :version, :integer, null: false, primary_key: true
      add :template, :map, null: false, default: %{}
      add :note, :text
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create table(:ai_preset_labels, primary_key: false) do
      add :preset_id, references(:ai_presets), null: false, primary_key: true
      add :env_id, references(:environments), null: false, primary_key: true
      add :label, :text, null: false, primary_key: true
      add :version, :integer, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:ai_preset_labels, [:env_id])
  end
end
