defmodule Ket.Repo.Migrations.CreateDsr do
  use Ecto.Migration
  import Ket.Migration

  # 06 §5.6.1: data subject requests, their per-store tasks and the edge suppressions (erasure watermarks,
  # object / restrict). Added over the plan's DDL: `region` (the SLA the deadline came from), `error` (why a
  # request failed), `export_key` (the access export zip) and `export_expires_at` (deleted after 7 days); `sweep`
  # on a task (the SweepLate re-run joins the delete batch again).
  def change do
    create table(:data_subject_requests) do
      add :env_id, references(:environments), null: false
      enum(:type, ~w(access erase object restrict rectify), null: false)
      add :subject_kind, :text, null: false
      add :subject_value, :binary, null: false
      add :subject_hash, :binary, null: false
      add :resolved_set_key, :text
      add :status, :text, null: false
      add :options, :map, null: false, default: %{}
      add :reference, :text
      add :region, :text
      add :requested_by, :text, null: false
      add :requested_at, :utc_datetime_usec, null: false
      add :deadline_at, :utc_datetime_usec, null: false
      add :logically_done_at, :utc_datetime_usec
      add :completed_at, :utc_datetime_usec
      add :report_key, :text
      add :export_key, :text
      add :export_expires_at, :utc_datetime_usec
      add :error, :text
      timestamps()
    end

    create index(:data_subject_requests, [:env_id, :status, :id], name: :dsr_env_status)
    create index(:data_subject_requests, [:env_id, :subject_hash], name: :dsr_env_subject)
    create index(:data_subject_requests, [:requested_at])

    create table(:dsr_tasks, primary_key: false) do
      add :dsr_id, references(:data_subject_requests), null: false, primary_key: true
      add :store, :text, null: false, primary_key: true
      id(:env_id, null: false)
      enum(:state, ~w(pending queued running done failed skipped), null: false)
      add :sweep, :boolean, null: false, default: false
      add :attempts, :integer, null: false, default: 0
      add :rows_affected, :bigint
      id(:batch_id)
      add :error, :text
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:dsr_tasks, [:env_id, :state])

    create table(:subject_suppressions, primary_key: false) do
      id(:env_id, null: false, primary_key: true)
      add :subject_hash, :binary, null: false, primary_key: true
      enum(:kind, ~w(erasure_watermark object restrict), null: false, primary_key: true)
      add :watermark_ms, :bigint
      add :expires_at, :utc_datetime_usec
      id(:dsr_id)
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:subject_suppressions, [:expires_at])
  end
end
