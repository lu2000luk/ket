defmodule Ket.Repo.Migrations.CreateAiBudgets do
  use Ecto.Migration
  import Ket.Migration

  # 04 §10.2–§10.4, §17.1: budgets, rate limits and virtual key settings, all per environment. Added to the plan's
  # columns: budgets and rate limits get `name` and `enabled`; virtual key settings get `env_id` (the AI snapshot
  # loads them per environment), `rate_limits` (the key's own rpm/tpm/concurrency) and `callback_hosts` (04 §24.8
  # open question 3: the hosts a vk caller may name in `callback_url`).
  def change do
    create table(:ai_budgets) do
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      enum(:scope, [:env, :key, :user, :alias, :cohort], null: false)
      add :scope_id, :text
      enum(:period, [:minute, :hour, :day, :week, :month, :year], null: false)
      add :limit_cost_micros, :bigint
      add :limit_tokens, :bigint
      add :action, :text, null: false
      enum(:mode, [:soft, :strict], null: false, default: "soft")
      add :alert_thresholds, :map, null: false, default: fragment("'[50,80,100]'")
      add :enabled, :boolean, null: false, default: true
      timestamps()
    end

    create index(:ai_budgets, [:env_id])

    create table(:ai_rate_limits) do
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      enum(:scope, [:env, :key, :user], null: false)
      add :scope_id, :text
      add :rpm, :integer
      add :tpm, :integer
      add :concurrency, :integer
      add :global, :boolean, null: false, default: false
      add :enabled, :boolean, null: false, default: true
      timestamps()
    end

    create index(:ai_rate_limits, [:env_id])

    create table(:ai_virtual_key_settings, primary_key: false) do
      add :key_id, references(:api_keys), primary_key: true
      add :env_id, references(:environments), null: false
      add :allowed_aliases, :map, null: false, default: fragment("'[]'")
      add :allow_raw_models, :boolean, null: false, default: false
      add :budget_id, references(:ai_budgets)
      add :allowed_origins, :map, null: false, default: fragment("'[]'")
      add :require_user_token, :boolean, null: false, default: true
      add :bound_user_id, :text
      add :rate_limits, :map, null: false, default: %{}
      add :callback_hosts, :map, null: false, default: fragment("'[]'")
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:ai_virtual_key_settings, [:env_id])
    create index(:ai_virtual_key_settings, [:budget_id])
  end
end
