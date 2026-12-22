defmodule Ket.Repo.Migrations.CreateCloudflareLogpushJobs do
  use Ecto.Migration
  import Ket.Migration

  # 28 §10-§12 (#582): one row per Logpush job that delivers to Ket, with the bound key it uses.
  def change do
    create table(:cloudflare_logpush_jobs) do
      add :env_id, references(:environments, on_delete: :delete_all), null: false
      add :integration_id, references(:integrations, on_delete: :nilify_all)
      add :name, :text, null: false
      add :dataset, :text, null: false
      enum(:scope, ~w(account zone), null: false)
      # the Cloudflare account or zone; unknown for a job entered by hand
      add :scope_id, :text
      add :scope_name, :text
      enum(:mode, ~w(paste api), null: false, default: "paste")
      add :cloudflare_job_id, :text
      add :key_id, references(:api_keys), null: false
      add :fields, :map, null: false
      add :filter, :text
      add :sample_rate, :float, null: false, default: 1.0
      enum(:edge_mode, ~w(errors all), null: false, default: "errors")
      add :annotate, :map, null: false
      add :enabled, :boolean, null: false, default: true
      add :verified_at, :utc_datetime_usec
      # the ownership file Cloudflare wrote to the destination, kept 10 minutes
      add :ownership_challenge, :text
      add :ownership_at, :utc_datetime_usec
      add :last_delivery_at, :utc_datetime_usec
      add :last_error, :text
      add :last_error_at, :utc_datetime_usec
      # what Cloudflare says of the job (API mode)
      add :cloudflare_last_complete, :utc_datetime_usec
      add :cloudflare_last_error, :utc_datetime_usec
      add :cloudflare_error, :text
      add :cloudflare_checked_at, :utc_datetime_usec
      add :requests, :bigint, null: false, default: 0
      add :items, :bigint, null: false, default: 0
      add :bytes, :bigint, null: false, default: 0
      add :rejected, :bigint, null: false, default: 0
      add :deduped, :bigint, null: false, default: 0
      add :sampled, :bigint, null: false, default: 0
      add :limited, :bigint, null: false, default: 0
      id(:created_by)
      timestamps()
    end

    create index(:cloudflare_logpush_jobs, [:env_id])
    create index(:cloudflare_logpush_jobs, [:integration_id])
  end
end
