defmodule Ket.Repo.Migrations.CreateFlagRolloutPlans do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.1 / §5.1: incremental rollout plans, one per (flag, env, rule). `applied_rollout` is the rollout the plan
  # last wrote (a different value in the state is a manual override); `stepped_at` when it wrote it.
  def change do
    create table(:flag_rollout_plans) do
      add :flag_id, references(:flags), null: false
      add :env_id, references(:environments), null: false
      add :rule_id, :text, null: false
      add :plan, :map, null: false
      add :guards, :map, null: false, default: fragment("'[]'")

      enum(:status, [:active, :paused, :halted, :completed, :cancelled], null: false)

      add :current_step, :integer, null: false, default: 0
      add :next_at, :utc_datetime_usec
      add :stepped_at, :utc_datetime_usec
      add :applied_rollout, :integer
      add :halt_reason, :map
      add :created_by, :text, null: false
      timestamps()
    end

    create unique_index(:flag_rollout_plans, [:flag_id, :env_id, :rule_id])
    create index(:flag_rollout_plans, [:status, :next_at])
    create index(:flag_rollout_plans, [:env_id])
  end
end
