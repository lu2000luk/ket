defmodule Ket.Repo.Migrations.CreateAiProviders do
  use Ecto.Migration
  import Ket.Migration

  # 04 §4.1, §11, §17.1: the AI provider registry (R-8), org- or project-owned; project disables of org providers;
  # the per-model direct access toggle (OD-57). The plan's table CHECKs (custom <=> script_id, org rows without env or
  # custom) are enforced by `Ket.AI.ProviderRow.changeset/2`: SQLite cannot add table constraints later. Org secrets
  # (secrets.project_id NULL, one value with env_id NULL) get the unique indexes the project ones have.
  # Was 20261130100000, which create_flag_lifecycle_states also used: databases that had run that one skipped this
  # migration. Renumbered; if_not_exists keeps it safe where it already ran under the shared version.
  def change do
    create_if_not_exists table(:ai_providers) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects)
      add :env_id, references(:environments)
      add :slug, :text, null: false
      add :name, :text, null: false
      add :base_url, :text, null: false
      enum(:api_type, [:openrouter, :anthropic, :google, :openai, :custom], null: false)
      add :api_key_secret_id, references(:secrets)
      add :script_id, references(:scripts)
      add :headers, :map, null: false, default: %{}
      enum(:auth, [:default, :none], null: false, default: "default")
      add :settings, :map, null: false, default: %{}
      add :disabled_at, :utc_datetime_usec
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    # default index names: ecto_libsql reports a unique violation by its columns
    create_if_not_exists unique_index(:ai_providers, [:org_id, :slug],
                           where: "project_id IS NULL AND deleted_at IS NULL"
                         )

    create_if_not_exists unique_index(:ai_providers, [:project_id, :slug],
                           where: "project_id IS NOT NULL AND deleted_at IS NULL"
                         )

    create_if_not_exists index(:ai_providers, [:env_id])

    create_if_not_exists table(:ai_provider_disables, primary_key: false) do
      add :project_id, references(:projects), null: false
      add :provider_id, references(:ai_providers), null: false
      add :env_id, references(:environments)
      add :inserted_at, :utc_datetime_usec, null: false
    end

    # UNIQUE NULLS NOT DISTINCT (project_id, provider_id, env_id), written as two partial indexes for SQLite
    create_if_not_exists unique_index(:ai_provider_disables, [:project_id, :provider_id],
                           where: "env_id IS NULL"
                         )

    create_if_not_exists unique_index(:ai_provider_disables, [:project_id, :provider_id, :env_id],
                           where: "env_id IS NOT NULL"
                         )

    create_if_not_exists table(:ai_direct_models, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      add :provider_id, references(:ai_providers), null: false, primary_key: true
      add :upstream_model, :text, null: false, primary_key: true
      add :on_client_abort, :text, null: false, default: "cancel"
      add :updated_at, :utc_datetime_usec, null: false
    end

    create_if_not_exists unique_index(:secrets, [:org_id, :name],
                           where: "project_id IS NULL AND deleted_at IS NULL"
                         )

    create_if_not_exists unique_index(:secret_values, [:secret_id, :version],
                           where: "env_id IS NULL"
                         )
  end
end
