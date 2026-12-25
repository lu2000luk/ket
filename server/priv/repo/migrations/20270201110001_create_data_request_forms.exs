defmodule Ket.Repo.Migrations.CreateDataRequestForms do
  use Ecto.Migration
  import Ket.Migration

  # 14 §14, §22 (R-32, #274) `Ket.DataRequests`: data request forms (`dsf_`) and their submissions (`dss_`); the DSR
  # types `opt_out_sale`, `limit_sensitive`, `appeal`, `manual` and the suppression kinds `marketing_opt_out`,
  # `limit_sensitive`. Added over the plan's DDL: the verification and download secrets (hashes only, with expiry and
  # attempt counters), `ip_hash` (rate limits), `person_hash` (the resolved person, so an erasure finds the
  # submissions made with an email), `files`, `messages_enc` (the request-info thread), `contact_ok` (the address may
  # be written to), `deadline_at`, `closed_at`, `redacted_at`. The identity and hashes are nullable: retention and
  # erasure clear them and keep the row.
  @types ~w(access erase object restrict rectify)
  @new_types ~w(opt_out_sale limit_sensitive appeal manual)
  @kinds ~w(erasure_watermark object restrict)
  @new_kinds ~w(marketing_opt_out limit_sensitive)

  def up do
    create table(:dsr_forms) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :slug, :text, null: false
      add :name, :text, null: false
      enum(:status, ~w(draft published closed), null: false, default: "draft")
      add :request_types, :map, null: false, default: fragment("'[]'")
      add :fields, :map, null: false, default: fragment("'[]'")
      add :verification, :map, null: false, default: fragment("'{}'")
      add :jurisdictions, :map, null: false, default: fragment("'{}'")
      add :content, :map, null: false, default: fragment("'{}'")
      add :locales, :map, null: false, default: fragment("'[]'")
      add :theme, :map, null: false, default: fragment("'{}'")
      add :protection, :map, null: false, default: fragment("'{}'")
      add :routing, :map, null: false, default: fragment("'{}'")
      add :version, :integer, null: false, default: 0
      add :published, :map
      add :published_at, :utc_datetime_usec
      add :created_by, :text, null: false
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    # a deleted form frees its slug
    create unique_index(:dsr_forms, [:project_id, :slug], where: "deleted_at IS NULL")
    create index(:dsr_forms, [:env_id])

    create table(:dsr_submissions) do
      add :form_id, references(:dsr_forms), null: false
      add :form_version, :integer, null: false
      add :env_id, references(:environments), null: false

      enum(:status, ~w(unverified verified needs_review accepted rejected expired spam),
        null: false
      )

      add :request_type, :text, null: false
      add :jurisdiction, :text
      add :identity_enc, :binary
      add :answers_enc, :binary
      add :messages_enc, :binary
      add :files, :map, null: false, default: fragment("'[]'")
      add :subject_hash, :binary
      add :person_hash, :binary
      add :ip_hash, :binary
      add :contact_email_enc, :binary
      add :contact_ok, :boolean, null: false, default: false
      add :verified_via, :map, null: false, default: fragment("'[]'")
      id(:dsr_id)
      add :source, :text, null: false
      add :client, :map, null: false, default: fragment("'{}'")
      add :locale, :text
      add :status_token_hash, :binary
      add :verify_hash, :binary
      add :verify_expires_at, :utc_datetime_usec
      add :code_hash, :binary
      add :code_expires_at, :utc_datetime_usec
      add :code_attempts, :integer, null: false, default: 0
      add :emails_sent, :integer, null: false, default: 0
      add :download_hash, :binary
      add :download_code_hash, :binary
      add :download_expires_at, :utc_datetime_usec
      add :download_attempts, :integer, null: false, default: 0
      add :downloads, :integer, null: false, default: 0
      add :reason, :text
      add :info_requested_at, :utc_datetime_usec
      add :deadline_at, :utc_datetime_usec
      add :verified_at, :utc_datetime_usec
      add :expires_at, :utc_datetime_usec
      add :closed_at, :utc_datetime_usec
      add :redacted_at, :utc_datetime_usec
      timestamps()
    end

    create index(:dsr_submissions, [:form_id, :status, :inserted_at], name: :dsr_submissions_form)
    create index(:dsr_submissions, [:form_id, :ip_hash, :inserted_at], name: :dsr_submissions_ip)

    create index(:dsr_submissions, [:env_id, :subject_hash, :inserted_at],
             name: :dsr_submissions_subject
           )

    create index(:dsr_submissions, [:env_id, :person_hash], name: :dsr_submissions_person)
    create index(:dsr_submissions, [:dsr_id])
    create index(:dsr_submissions, [:status, :expires_at])

    alter table(:data_subject_requests) do
      id(:submission_id)
      add :jurisdiction, :text
      add :contact, :text, null: false, default: "none"
    end

    execute("UPDATE data_subject_requests SET jurisdiction = region")
    check(:data_subject_requests, :type, @types, @types ++ @new_types)
    check(:subject_suppressions, :kind, @kinds, @kinds ++ @new_kinds)
  end

  def down do
    execute("DELETE FROM subject_suppressions WHERE #{in_list(:kind, @new_kinds)}")

    execute(
      "DELETE FROM dsr_tasks WHERE dsr_id IN (SELECT id FROM data_subject_requests WHERE #{in_list(:type, @new_types)})"
    )

    execute("DELETE FROM data_subject_requests WHERE #{in_list(:type, @new_types)}")
    check(:subject_suppressions, :kind, @kinds ++ @new_kinds, @kinds)
    check(:data_subject_requests, :type, @types ++ @new_types, @types)

    alter table(:data_subject_requests) do
      remove :submission_id
      remove :jurisdiction
      remove :contact
    end

    drop table(:dsr_submissions)
    drop table(:dsr_forms)
  end

  # Postgres swaps the constraint; SQLite/libSQL rewrites the stored table definition (sqlite.org/lang_altertable.html
  # §7), as 20261231235517 does for `api_keys.kind`: no rebuild touches the tables referencing this one
  defp check(table, column, from, to) do
    if Ket.Repo.dialect(repo()) == :postgres do
      name = "#{table}_#{column}_check"
      execute("ALTER TABLE #{table} DROP CONSTRAINT #{name}")
      execute("ALTER TABLE #{table} ADD CONSTRAINT #{name} CHECK (#{in_list(column, to)})")
    else
      flush()
      %{rows: [[version]]} = repo().query!("PRAGMA schema_version")

      %{rows: [[sql]]} =
        repo().query!("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = '#{table}'")

      unless String.contains?(sql, in_list(column, from)),
        do: raise("#{table} has no CHECK (#{in_list(column, from)})")

      repo().query!("PRAGMA writable_schema = ON")

      repo().query!(
        "UPDATE sqlite_master SET sql = ? WHERE type = 'table' AND name = '#{table}'",
        [String.replace(sql, in_list(column, from), in_list(column, to))]
      )

      repo().query!("PRAGMA writable_schema = OFF")
      repo().query!("PRAGMA schema_version = #{version + 1}")
    end
  end

  defp in_list(column, values),
    do: "#{column} IN (#{Enum.map_join(values, ", ", &"'#{&1}'")})"
end
