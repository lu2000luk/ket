defmodule Ket.Repo.Migrations.CreateAiEvals do
  use Ecto.Migration
  import Ket.Migration

  # 04 §15.3, §25.8 (#168): eval datasets (`dst_`, project) and their items (`dsi_`), evaluators (`evl_`, project),
  # runs (`evr_`, env; per-item results are ClickHouse `ai_eval_results`) and online evals (`evo_`, env: a sampled
  # share of live requests scored asynchronously).
  def change do
    create table(:ai_eval_datasets) do
      add :project_id, references(:projects), null: false
      add :slug, :text, null: false
      add :name, :text, null: false
      add :description, :text
      add :item_count, :integer, null: false, default: 0
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:ai_eval_datasets, [:project_id, :slug], where: "deleted_at IS NULL")

    create table(:ai_eval_items) do
      add :dataset_id, references(:ai_eval_datasets), null: false
      add :input, :map, null: false
      add :expected, :text
      add :metadata, :map, null: false, default: %{}
      add :source, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:ai_eval_items, [:dataset_id])

    create table(:ai_evaluators) do
      add :project_id, references(:projects), null: false
      add :slug, :text, null: false
      add :name, :text, null: false
      enum(:kind, ~w(exact regex contains json_schema llm_judge script), null: false)
      add :config, :map, null: false, default: %{}
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:ai_evaluators, [:project_id, :slug], where: "deleted_at IS NULL")

    create table(:ai_eval_runs) do
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :dataset_id, references(:ai_eval_datasets), null: false
      add :name, :text
      add :subjects, :map, null: false
      add :evaluator_ids, :map, null: false
      add :params, :map, null: false, default: %{}
      add :cost_cap_micros, :bigint, null: false
      add :max_items, :integer
      enum(:status, ~w(queued running completed capped canceled failed), null: false)
      add :items_total, :integer, null: false, default: 0
      add :items_done, :integer, null: false, default: 0
      add :cost_micros, :bigint, null: false, default: 0
      add :summary, :map, null: false, default: %{}
      add :error, :text
      add :created_by, :text, null: false
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      timestamps()
    end

    create index(:ai_eval_runs, [:env_id, :inserted_at])

    create table(:ai_online_evals) do
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      add :evaluator_ids, :map, null: false
      add :sample_rate, :float, null: false
      add :models, :map, null: false, default: fragment("'[]'")
      add :enabled, :boolean, null: false, default: true
      timestamps()
    end

    create index(:ai_online_evals, [:env_id])
  end
end
