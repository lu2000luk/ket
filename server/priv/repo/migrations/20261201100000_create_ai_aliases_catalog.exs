defmodule Ket.Repo.Migrations.CreateAiAliasesCatalog do
  use Ecto.Migration
  import Ket.Migration

  @kinds [:chat, :embedding, :rerank, :image, :video, :tts, :stt, :decision]

  # 04 §6, §17.1: model aliases (project definition + per-env mapping), catalog overrides, and the synced catalog
  # (`ai_catalog_entries`, one row per price change so historical cost recomputation is exact, §6.1). Slugs are unique
  # among live aliases only (soft delete). on_client_abort is two columns (`cancel`/`drain` + an optional KEX `when`)
  # instead of one JSON scalar, which `Ket.Types.JSON` does not hold.
  def change do
    create table(:ai_model_aliases) do
      add :project_id, references(:projects), null: false
      add :slug, :text, null: false
      enum(:kind, @kinds, null: false, default: "chat")
      add :description, :text
      add :usage_description, :text
      add :requires, :map, null: false, default: fragment("'[]'")
      add :default_params, :map, null: false, default: %{}
      add :tags, :map, null: false, default: fragment("'[]'")
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:ai_model_aliases, [:project_id, :slug], where: "deleted_at IS NULL")

    create table(:ai_alias_env_mappings, primary_key: false) do
      add :alias_id, references(:ai_model_aliases), null: false, primary_key: true
      add :env_id, references(:environments), null: false, primary_key: true
      add :targets, :map, null: false, default: fragment("'[]'")

      enum(:strategy, [:priority_weighted, :lowest_cost, :lowest_latency, :balanced],
        null: false,
        default: "priority_weighted"
      )

      add :retry, :map, null: false, default: %{}
      add :total_timeout_ms, :integer, null: false, default: 600_000
      add :sticky, :boolean, null: false, default: true
      add :response_cache, :map, null: false, default: %{}
      enum(:on_client_abort, [:cancel, :drain], null: false, default: "cancel")
      add :on_client_abort_when, :text
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:ai_alias_env_mappings, [:env_id])

    create table(:ai_catalog_overrides, primary_key: false) do
      add :project_id, references(:projects), null: false, primary_key: true
      add :provider_id, references(:ai_providers), null: false, primary_key: true
      add :upstream_model, :text, null: false, primary_key: true
      add :data, :map, null: false, default: %{}
      add :updated_at, :utc_datetime_usec, null: false
    end

    create table(:ai_catalog_entries, primary_key: false) do
      add :source, :text, null: false, primary_key: true
      add :upstream_model, :text, null: false, primary_key: true
      add :effective_from, :utc_datetime_usec, null: false, primary_key: true
      add :data, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
    end
  end
end
