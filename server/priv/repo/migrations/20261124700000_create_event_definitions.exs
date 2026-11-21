defmodule Ket.Repo.Migrations.CreateEventDefinitions do
  use Ecto.Migration

  # 02 §13: event and property definitions of a project. `Ket.Events.Jobs.Discover` upserts names, types and volumes
  # from ClickHouse hourly; members edit description, tags, verified, hidden and the pii tag. Keyed by name/key:
  # there is nothing to rename, a definition is the name.
  def change do
    create table(:event_definitions, primary_key: false) do
      add :project_id, references(:projects), null: false, primary_key: true
      add :name, :text, null: false, primary_key: true
      add :description, :text
      add :tags, :map, null: false, default: fragment("'[]'")
      add :verified, :boolean, null: false, default: false
      add :hidden, :boolean, null: false, default: false
      add :first_seen, :utc_datetime_usec
      add :last_seen, :utc_datetime_usec
      add :volume_30d, :bigint, null: false, default: 0
      timestamps()
    end

    create table(:property_definitions, primary_key: false) do
      add :project_id, references(:projects), null: false, primary_key: true
      add :key, :text, null: false, primary_key: true
      add :type, :text
      add :pii, :text
      add :description, :text
      add :tags, :map, null: false, default: fragment("'[]'")
      add :hidden, :boolean, null: false, default: false
      add :first_seen, :utc_datetime_usec
      add :last_seen, :utc_datetime_usec
      timestamps()
    end

    create index(:property_definitions, [:project_id],
             where: "pii IS NOT NULL",
             name: :property_definitions_pii_index
           )
  end
end
