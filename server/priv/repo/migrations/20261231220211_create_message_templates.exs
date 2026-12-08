defmodule Ket.Repo.Migrations.CreateMessageTemplates do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.3, §11.5 (R-28, roadmap #211): message templates (project level) and their immutable versions. A stored
  # template saves a version per edit; a repo template gets one version per distinct blob set of its files at an
  # env's deployed commit (`digest`, as built: sha256 over the paths and blob ids, unique per template).
  def change do
    create table(:message_templates) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      enum(:channel, [:email, :in_app, :webhook, :slack, :discord], null: false)
      enum(:category, [:marketing, :transactional, :operational], null: false)
      add :topic_id, references(:subscription_topics, on_delete: :nilify_all)
      enum(:source, [:stored, :repo], null: false, default: "stored")
      add :repo_paths, :map
      add :vars_schema, :map, null: false, default: fragment("'{}'")
      add :current_version, :integer, null: false, default: 0
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:message_templates, [:project_id, :key])

    create table(:message_template_versions, primary_key: false) do
      add :template_id, references(:message_templates, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :version, :integer, null: false, primary_key: true
      add :content, :map, null: false
      add :compiled, :map, null: false
      add :digest, :text
      add :created_by, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:message_template_versions, [:template_id, :digest],
             where: "digest IS NOT NULL"
           )
  end
end
