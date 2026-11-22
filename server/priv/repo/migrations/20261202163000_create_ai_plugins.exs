defmodule Ket.Repo.Migrations.CreateAiPlugins do
  use Ecto.Migration
  import Ket.Migration

  # 04 §25.2 (#163): the search-provider registry of the `web` plugin (project-level, keyed by slug; the apiKey is a
  # project secret with a value per environment) and the `file-parser` cache (text parsed from a file, keyed by the
  # file's sha256 and the engine, kept 7 days by `Ket.AI.Jobs.FileParsePrune`).
  def change do
    create table(:ai_search_providers, primary_key: false) do
      add :project_id, references(:projects), null: false, primary_key: true
      add :slug, :text, null: false, primary_key: true
      enum(:kind, [:exa, :tavily, :brave, :serper, :searxng], null: false)
      add :base_url, :text, null: false
      add :api_key_secret_id, references(:secrets)
      add :price_micros, :bigint, null: false, default: 0
      add :settings, :map, null: false, default: %{}
      add :disabled_at, :utc_datetime_usec
      timestamps()
    end

    create table(:ai_file_parse_cache, primary_key: false) do
      add :sha256, :binary, null: false, primary_key: true
      add :engine, :text, null: false, primary_key: true
      add :text, :text, null: false
      add :pages, :integer, null: false, default: 0
      add :truncated, :boolean, null: false, default: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:ai_file_parse_cache, [:inserted_at])
  end
end
