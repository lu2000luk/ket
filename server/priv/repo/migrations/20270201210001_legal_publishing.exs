defmodule Ket.Repo.Migrations.LegalPublishing do
  use Ecto.Migration
  import Ket.Migration, only: [id: 1]

  # 22 §13 (R-41, #425): public documents at a slug, sub-processor overrides and manual entries, RoPA activities,
  # cookies and legal bases, notice subscribers (`sps_`) and requests (`lrq_`: objections; #428 adds its own types).
  def change do
    alter table(:legal_documents) do
      add :slug, :text
      # the version the public address serves; the document may have newer ones
      add :published_version, :integer
      add :published_at, :utc_datetime_usec
      add :voided_at, :utc_datetime_usec
      add :void_reason, :text
      # digest of the facts change that was announced last
      add :facts_notified, :text
    end

    create unique_index(:legal_documents, [:project_id, :slug, :locale],
             where: "published_version IS NOT NULL",
             name: :legal_documents_published_index
           )

    alter table(:legal_document_versions) do
      add :published_at, :utc_datetime_usec
      # the text of a published version: public, so not sealed
      add :public_markdown, :text
      add :notice, :map
    end

    alter table(:legal_parties) do
      add :notices, :boolean, null: false, default: true
    end

    alter table(:legal_settings) do
      add :subprocessors, :map, null: false, default: fragment("'{}'")
      add :activities, :map, null: false, default: fragment("'{}'")
      add :cookies, :map, null: false, default: fragment("'[]'")
      add :legal_bases, :map, null: false, default: fragment("'{}'")
      add :page, :map, null: false, default: fragment("'{}'")
      add :notice_days, :integer, null: false, default: 30
    end

    create table(:subprocessor_subscribers) do
      add :project_id, references(:projects), null: false
      add :status, :text, null: false
      add :sealed, :binary, null: false
      add :kid, :text
      add :email_hash, :binary, null: false
      add :locale, :text
      # when the confirmation was mailed last
      add :sent_at, :utc_datetime_usec
      # the first of the confirmations not answered yet, and how many were mailed since
      add :asked_at, :utc_datetime_usec
      add :asks, :integer, null: false, default: 0
      add :confirmed_at, :utc_datetime_usec
      add :unsubscribed_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:subprocessor_subscribers, [:project_id, :email_hash])
    create index(:subprocessor_subscribers, [:project_id, :status, :inserted_at])
    create index(:subprocessor_subscribers, [:kid])

    create table(:legal_requests) do
      add :project_id, references(:projects), null: false
      add :type, :text, null: false
      add :status, :text, null: false
      add :document_id, references(:legal_documents)
      add :document_version, :integer
      add :party_id, references(:legal_parties)
      # no foreign key: a removed subscriber leaves the objection
      id(:subscriber_id)
      add :sealed, :binary, null: false
      add :kid, :text
      # hash of the link it was sent from: one request per link
      add :source_hash, :binary
      add :decided_by, :text
      add :decided_at, :utc_datetime_usec
      timestamps()
    end

    create index(:legal_requests, [:project_id, :inserted_at])
    create unique_index(:legal_requests, [:source_hash])
    create index(:legal_requests, [:kid])
  end
end
