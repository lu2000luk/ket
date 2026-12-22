defmodule Ket.Repo.Migrations.CreateLegal do
  use Ecto.Migration

  # 22 §12 (R-41, #424) `Ket.Legal`: templates (`lgt_`: built-in, stored, repo) with their immutable versions,
  # counterparties (`lgp_`), documents (`lgd_`) with their immutable rendered versions (`ldv_`) and the project's
  # company facts. `sealed` columns are `Ket.Vault` envelopes (`kid` null: stored without a vault backend).
  # Types, statuses and sources are checked in code (new ones need no migration).
  def change do
    create table(:legal_templates) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :type, :text, null: false
      add :audience, :text, null: false
      add :source, :text, null: false
      add :draft, :map
      add :version, :integer, null: false, default: 0
      add :created_by, :text
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:legal_templates, [:project_id, :key], where: "deleted_at IS NULL")

    create table(:legal_template_versions, primary_key: false) do
      add :template_id, references(:legal_templates, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :version, :integer, null: false, primary_key: true
      add :content, :map, null: false
      add :digest, :text, null: false
      add :commit, :text
      add :note, :text
      add :created_by, :text
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:legal_template_versions, [:template_id, :digest])

    create table(:legal_parties) do
      add :project_id, references(:projects), null: false
      add :legal_name, :text, null: false
      add :address, :text
      add :country, :text
      add :registration_number, :text
      add :vat_number, :text
      add :website, :text
      add :group_type, :text
      add :group_key, :text
      add :sealed, :binary
      add :kid, :text
      add :created_by, :text
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create index(:legal_parties, [:project_id, :legal_name])
    create index(:legal_parties, [:kid])

    create table(:legal_documents) do
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments)
      add :number, :text, null: false
      add :type, :text, null: false
      add :audience, :text, null: false
      add :title, :text, null: false
      add :status, :text, null: false, default: "draft"
      add :template_id, references(:legal_templates)
      add :template_version, :integer
      add :party_id, references(:legal_parties)
      add :locale, :text
      add :vars, :map, null: false, default: fragment("'{}'")
      add :tags, :map, null: false, default: fragment("'[]'")
      add :current_version, :integer, null: false, default: 0
      add :effective_at, :date
      add :expires_at, :date
      add :renewal_days, :integer
      add :renewal_notified_at, :utc_datetime_usec
      add :archived_at, :utc_datetime_usec
      add :created_by, :text
      timestamps()
    end

    create unique_index(:legal_documents, [:project_id, :number])
    create index(:legal_documents, [:project_id, :inserted_at])
    create index(:legal_documents, [:party_id])
    create index(:legal_documents, [:template_id])
    create index(:legal_documents, [:expires_at], where: "renewal_days IS NOT NULL")

    create table(:legal_document_versions) do
      add :document_id, references(:legal_documents, on_delete: :delete_all), null: false
      add :version, :integer, null: false
      add :source, :text, null: false
      add :template_version, :integer
      add :locale, :text
      add :sealed, :binary, null: false
      add :kid, :text
      add :pdf_key, :text, null: false
      add :sha256, :text, null: false
      add :bytes, :integer, null: false
      add :pages, :integer
      add :fields, :map, null: false, default: fragment("'[]'")
      add :facts, :map
      add :note, :text
      add :created_by, :text
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:legal_document_versions, [:document_id, :version])
    create index(:legal_document_versions, [:sha256])
    create index(:legal_document_versions, [:kid])

    create table(:legal_settings) do
      add :project_id, references(:projects), null: false
      add :company, :map, null: false, default: fragment("'{}'")
      add :default_locale, :text, null: false, default: "en"
      add :paper, :text, null: false, default: "a4"
      timestamps()
    end

    create unique_index(:legal_settings, [:project_id])
  end
end
