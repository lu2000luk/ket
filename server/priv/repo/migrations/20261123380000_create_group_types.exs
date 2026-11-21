defmodule Ket.Repo.Migrations.CreateGroupTypes do
  use Ecto.Migration

  # Group types (02 §2.3): at most 5 per project, each owning one `events.group_<type_index>` column (0..4).
  # Rows are created by ingest on first use and never renumbered, so stored events keep their meaning.
  def change do
    create table(:group_types, primary_key: false) do
      add :project_id, references(:projects), null: false, primary_key: true
      add :type_index, :integer, null: false, primary_key: true
      add :name, :text, null: false
      timestamps(updated_at: false)
    end

    create unique_index(:group_types, [:project_id, :name])
  end
end
