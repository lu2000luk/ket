defmodule Ket.Repo.Migrations.EncryptionAndAudit do
  use Ecto.Migration
  import Ket.Migration

  # 06 §5.8-§5.9 (#96): per-env object data keys (wrapped by Ket.Vault), daily audit checkpoints (hash chain) and
  # audit sinks (webhook, syslog, S3-compatible), plus the time index the audit list, export and checkpoint read.
  def change do
    create table(:env_data_keys, primary_key: false) do
      id(:env_id, null: false, primary_key: true)
      add :kid, :text, null: false, primary_key: true
      add :n, :integer, null: false
      add :wrapped_key, :binary, null: false
      add :wrap_kid, :text, null: false
      enum(:state, ~w(active retired destroyed), null: false)
      timestamps()
    end

    create table(:audit_checkpoints, primary_key: false) do
      id(:org_id, null: false, primary_key: true)
      add :day, :date, null: false, primary_key: true
      add :entry_count, :integer, null: false
      add :root_hash, :text, null: false
      add :prev_root_hash, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create table(:audit_sinks) do
      id(:org_id, null: false)
      add :name, :text, null: false
      enum(:kind, ~w(webhook syslog s3), null: false)
      add :config, :map, null: false, default: %{}
      add :secret, :binary
      add :secret_kid, :text
      add :enabled, :boolean, null: false, default: true
      add :publish_checkpoints, :boolean, null: false, default: false
      add :checkpoint_day, :date
      add :cursor_at, :utc_datetime_usec
      id(:cursor_id)
      add :delivered_count, :bigint, null: false, default: 0
      add :last_delivered_at, :utc_datetime_usec
      add :last_error, :text
      add :failures, :integer, null: false, default: 0
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create index(:audit_sinks, [:org_id])
    create index(:audit_entries, [:org_id, :inserted_at])
  end
end
