defmodule Ket.Repo.Migrations.CreateAiSatisfactionModels do
  use Ecto.Migration

  # 04 §13.3, §17.1 (#81): per-project satisfaction model versions (`stm_`). `kind` is `logistic` (the learned model;
  # the heuristic is code, `heuristic-1`), `coefficients` `{bias, weights: {feature => w}}` (≤ 4 KB), `metrics` the
  # holdout evaluation plus the promotion gate's verdict, `promoted` the version estimates use (at most one per
  # project, set by Ket.AI.Satisfaction.Learn).
  def change do
    create table(:ai_satisfaction_models) do
      add :project_id, references(:projects), null: false
      add :kind, :text, null: false
      add :coefficients, :map, null: false, default: %{}
      add :metrics, :map, null: false, default: %{}
      add :promoted, :boolean, null: false, default: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:ai_satisfaction_models, [:project_id, :inserted_at])
  end
end
