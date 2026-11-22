defmodule Ket.Repo.Migrations.CreateAiJobs do
  use Ecto.Migration
  import Ket.Migration

  # 04 §24.4, §17.1: long-running generations (video). `id` is the request's `air_` id. Besides the plan's columns:
  # the scope ids and the request facts the single request row needs at the terminal state (`org_id`, `project_id`,
  # `key_kind`, `model`, `alias_id`, `api_type`, `attempts`), and `polls` (the poll backoff counter).
  def change do
    create table(:ai_jobs) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      id(:key_id, null: false)
      enum(:key_kind, [:sk, :vk], null: false)
      id(:user_id)
      add :provider_id, references(:ai_providers), null: false
      add :api_type, :text, null: false
      enum(:kind, [:video], null: false, default: "video")
      add :model, :text
      id(:alias_id)
      add :upstream_model, :text, null: false
      add :upstream_job_id, :text

      enum(:status, [:queued, :in_progress, :completed, :failed, :cancelled, :expired],
        null: false
      )

      add :progress, :integer
      add :params, :map, null: false, default: %{}
      add :callback_url, :text
      add :est_cost_micros, :bigint, null: false, default: 0
      add :cost_micros, :bigint
      add :usage, :map
      add :outputs, :map, null: false, default: fragment("'[]'")
      add :error, :map
      add :attempts, :integer, null: false, default: 1
      add :polls, :integer, null: false, default: 0
      add :next_poll_at, :utc_datetime_usec
      add :expires_at, :utc_datetime_usec, null: false
      add :completed_at, :utc_datetime_usec
      timestamps()
    end

    create index(:ai_jobs, [:next_poll_at], where: "status IN ('queued', 'in_progress')")
    create index(:ai_jobs, [:env_id, :id])
  end
end
