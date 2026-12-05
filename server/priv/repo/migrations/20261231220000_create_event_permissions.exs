defmodule Ket.Repo.Migrations.CreateEventPermissions do
  use Ecto.Migration

  # Event send permissions (owner feedback 2026-12-05, R-45): per event name or `*` glob of a project, the sender
  # types allowed to send it (null = any), an allowlist of keys, scripts and members, a property schema and a rate
  # limit. The edge compiles them into its env config (`Ket.Ingest.EnvConfig`) and rejects what they deny.
  def change do
    create table(:event_permissions, primary_key: false) do
      add :project_id, references(:projects), null: false, primary_key: true
      add :pattern, :text, null: false, primary_key: true
      add :senders, :map
      add :allow, :map, null: false, default: fragment("'[]'")
      add :schema, :map
      add :rate_limit, :map
      add :enabled, :boolean, null: false, default: true
      add :description, :text
      timestamps()
    end
  end
end
