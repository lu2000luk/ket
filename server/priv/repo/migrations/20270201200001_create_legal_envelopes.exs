defmodule Ket.Repo.Migrations.CreateLegalEnvelopes do
  use Ecto.Migration

  # 22 §14 (R-41, #426) the built-in e-signature: envelopes (`lge_`), their signers (`lgs_`) and the signing trail, a
  # hash chain per envelope. `sealed` columns are `Ket.Vault` envelopes (`kid` null: stored without a vault backend).
  # Statuses, kinds and verification methods are checked in code (new ones need no migration).
  def change do
    create table(:legal_envelopes) do
      add :project_id, references(:projects), null: false
      add :document_id, references(:legal_documents, on_delete: :delete_all), null: false

      add :document_version_id, references(:legal_document_versions, on_delete: :delete_all),
        null: false

      add :provider, :text, null: false, default: "ket"
      add :external_id, :text
      add :status, :text, null: false, default: "draft"
      add :order, :text, null: false, default: "sequential"
      add :locale, :text, null: false, default: "en"
      add :message, :text
      add :fields, :map, null: false, default: fragment("'[]'")
      add :expiry_days, :integer, null: false
      add :reminder_days, :integer, null: false
      add :reminder_max, :integer, null: false
      add :sent_at, :utc_datetime_usec
      add :expires_at, :utc_datetime_usec
      add :completed_at, :utc_datetime_usec
      add :closed_at, :utc_datetime_usec
      add :void_reason, :text
      add :error, :text
      add :trail_seq, :integer, null: false, default: 0
      add :trail_hash, :text
      add :final_key, :text
      add :final_sha256, :text
      add :final_bytes, :integer
      add :certificate_key, :text
      add :created_by, :text
      timestamps()
    end

    # one envelope at a time collects signatures on a document
    create unique_index(:legal_envelopes, [:document_id],
             where: "status IN ('draft', 'sent', 'in_progress')"
           )

    create index(:legal_envelopes, [:project_id, :inserted_at])
    create index(:legal_envelopes, [:document_id, :inserted_at])
    create index(:legal_envelopes, [:document_version_id])
    create index(:legal_envelopes, [:final_sha256])
    create index(:legal_envelopes, [:status, :expires_at])

    create table(:legal_signers) do
      add :envelope_id, references(:legal_envelopes, on_delete: :delete_all), null: false
      add :position, :integer, null: false
      add :role, :text, null: false
      add :status, :text, null: false, default: "waiting"
      add :verification, :text, null: false
      add :member_id, :text
      add :auto, :boolean, null: false, default: false
      add :sealed, :binary, null: false
      add :kid, :text
      add :token_hash, :binary
      add :access_hash, :binary
      add :access_attempts, :integer, null: false, default: 0
      add :code_hash, :binary
      add :code_expires_at, :utc_datetime_usec
      add :code_attempts, :integer, null: false, default: 0
      add :codes_sent, :integer, null: false, default: 0
      add :code_sent_at, :utc_datetime_usec
      add :reminders, :integer, null: false, default: 0
      add :next_reminder_at, :utc_datetime_usec
      add :notified_at, :utc_datetime_usec
      add :opened_at, :utc_datetime_usec
      add :verified_at, :utc_datetime_usec
      add :consented_at, :utc_datetime_usec
      add :signed_at, :utc_datetime_usec
      add :declined_at, :utc_datetime_usec
      add :signature_kind, :text
      add :browser, :text
      add :country, :text
      timestamps()
    end

    create unique_index(:legal_signers, [:envelope_id, :position])
    create index(:legal_signers, [:kid])
    create index(:legal_signers, [:next_reminder_at], where: "next_reminder_at IS NOT NULL")

    create table(:legal_events, primary_key: false) do
      add :envelope_id, references(:legal_envelopes, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :seq, :integer, null: false, primary_key: true
      add :kind, :text, null: false
      add :actor, :text, null: false
      add :signer_id, :text
      add :doc_sha256, :text, null: false
      add :browser, :text
      add :country, :text
      add :client_sha256, :text
      add :sealed, :binary
      add :kid, :text
      add :details, :map, null: false, default: fragment("'{}'")
      add :prev_hash, :text
      add :hash, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:legal_events, [:kid])

    alter table(:legal_settings) do
      add :signing, :map, null: false, default: fragment("'{}'")
      add :signing_authorities, :map, null: false, default: fragment("'[]'")
      add :seal, :map
      add :sealed, :binary
      add :kid, :text
    end

    # documents of this template may be sent by scripts (`utils.legal.send`)
    alter table(:legal_templates) do
      add :script_send, :boolean, null: false, default: false
    end
  end
end
