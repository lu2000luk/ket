defmodule Ket.Repo.Migrations.CreateElixirHookVersions do
  use Ecto.Migration

  # 03 §13: built Elixir hook versions (`scv_` ids, runtime elixir) and whether every node loads them. The compiled
  # archive lives in Ket.Storage at script-bundles/<bundle_sha256>.
  def change do
    create table(:elixir_hook_versions) do
      add :project_id, references(:projects), null: false
      add :slug, :text, null: false
      add :number, :integer, null: false
      add :status, :text, null: false
      add :elixir_module, :text
      add :bundle_sha256, :text
      add :bundle_bytes, :integer
      add :source_sha256, :text, null: false
      add :manifest, :map, null: false, default: fragment("'{}'")
      add :diagnostics, :map, null: false, default: fragment("'[]'")
      add :message, :text
      add :loaded, :boolean, null: false, default: false
      add :created_by, :text, null: false
      timestamps()
    end

    create unique_index(:elixir_hook_versions, [:project_id, :slug, :number])
  end
end
