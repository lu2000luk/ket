defmodule Ket.Repo.Migrations.CreateAiGuardrailsPrompts do
  use Ecto.Migration
  import Ket.Migration

  # 04 §14, §15.1, §17.1: env guardrails (`grd_`, ordered), managed prompts (`prm_`, project), their immutable
  # versions (`pmv_`) and per-env labels. As built (#83): guardrails carry `name` and `stream_mode`; a version names
  # its `model` (alias slug or `<provider>/<model>`) as text instead of `alias_id`, since aliases are #75; a label
  # keeps `previous_version_id` for rollback.
  def change do
    create table(:ai_guardrails) do
      add :env_id, references(:environments), null: false
      add :position, :integer, null: false
      add :name, :text, null: false
      enum(:stage, [:pre, :post], null: false)
      add :check_kind, :text, null: false
      add :config, :map, null: false, default: %{}
      add :action, :text, null: false
      add :applies_to, :map, null: false, default: %{}
      enum(:stream_mode, [:flag, :buffered], null: false, default: "flag")
      add :enabled, :boolean, null: false, default: true
      timestamps()
    end

    create index(:ai_guardrails, [:env_id, :position])

    create table(:ai_prompts) do
      add :project_id, references(:projects), null: false
      add :slug, :text, null: false
      add :description, :text
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:ai_prompts, [:project_id, :slug], where: "deleted_at IS NULL")

    create table(:ai_prompt_versions) do
      add :prompt_id, references(:ai_prompts), null: false
      add :number, :integer, null: false
      add :template, :map, null: false
      add :variables_schema, :map, null: false, default: %{}
      add :model, :text
      add :params, :map, null: false, default: %{}
      add :cache_breakpoints, :map, null: false
      add :created_by, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:ai_prompt_versions, [:prompt_id, :number])

    create table(:ai_prompt_labels, primary_key: false) do
      add :prompt_id, references(:ai_prompts), null: false, primary_key: true
      add :env_id, references(:environments), null: false, primary_key: true
      add :label, :text, null: false, primary_key: true
      add :version_id, references(:ai_prompt_versions), null: false
      add :previous_version_id, references(:ai_prompt_versions)
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:ai_prompt_labels, [:env_id])
  end
end
