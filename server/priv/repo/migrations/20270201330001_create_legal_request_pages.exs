defmodule Ket.Repo.Migrations.CreateLegalRequestPages do
  use Ecto.Migration
  import Ket.Migration, only: [id: 1]

  # 22 §16 (R-41, #428): public pages where a customer asks for a DPA, BAA or custom agreement (`lrp_`), and what a
  # request from one adds to `legal_requests` (`lrq_`).
  def change do
    create table(:legal_request_pages) do
      add :project_id, references(:projects), null: false
      # the facts, the mail and the integrations of the page
      add :env_id, references(:environments), null: false
      add :slug, :text, null: false
      add :name, :text, null: false
      add :status, :text, null: false
      add :draft, :map, null: false, default: fragment("'{}'")
      # the frozen copy the public gets
      add :published, :map
      add :version, :integer, null: false, default: 0
      add :published_at, :utc_datetime_usec
      add :created_by, :text
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:legal_request_pages, [:project_id, :slug], where: "deleted_at IS NULL")

    alter table(:legal_requests) do
      # no foreign keys: a request outlives a deleted page or envelope
      id(:page_id)
      add :page_version, :integer
      id(:envelope_id)
      # key of the template asked for
      add :template, :text
      add :locale, :text
      # keyed hashes: to count requests and to know a mailbox again
      add :email_hash, :binary
      add :ip_hash, :binary
      add :country, :text
      # why it waits or how it ended, a code of `Ket.Legal.Request`
      add :reason, :text
      # what a member has to fix before it can be issued
      add :error, :text
      add :code_hash, :binary
      add :code_expires_at, :utc_datetime_usec
      add :code_attempts, :integer, null: false, default: 0
      add :emails_sent, :integer, null: false, default: 0
      add :verified_at, :utc_datetime_usec
      add :expires_at, :utc_datetime_usec
    end

    create index(:legal_requests, [:page_id, :inserted_at])
    create index(:legal_requests, [:project_id, :email_hash])
    create index(:legal_requests, [:envelope_id])
  end
end
