defmodule Ket.Repo.Migrations.CreateExperiments do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.2 / §8: metrics (project level), layers and holdouts (env level), experiments bound to one flag rule,
  # and their cached analyses. Added: experiments.gate (the compiled layer/holdout condition the flag payload
  # prepends to the bound rule), frozen (the rule's condition and split at start), holdout_opt_out,
  # stop_on_guardrail, analyzed_at; layers.name.
  def change do
    create table(:metrics) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :description, :text
      enum(:kind, [:conversion, :mean, :ratio, :funnel, :quantile], null: false)
      add :definition, :map, null: false
      enum(:direction, [:increase, :decrease], null: false, default: "increase")
      add :winsorize_pct, :float
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:metrics, [:project_id, :key], where: "deleted_at IS NULL")

    create table(:layers) do
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :key, :text, null: false
      add :name, :text
      enum(:kind, [:layer, :holdout], null: false)
      add :salt, :text, null: false
      add :holdout_pct, :integer
      timestamps()
    end

    create unique_index(:layers, [:project_id, :env_id, :key])

    create table(:experiments) do
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :hypothesis, :text
      add :flag_id, references(:flags), null: false
      add :rule_id, :text, null: false
      add :layer_id, references(:layers)
      add :layer_range, :map
      add :holdout_opt_out, :boolean, null: false, default: false
      add :unit, :text, null: false, default: "user"
      add :control_variant, :text, null: false
      add :primary_metric_id, references(:metrics), null: false
      add :secondary_metric_ids, :map, null: false, default: fragment("'[]'")
      add :guardrail_metric_ids, :map, null: false, default: fragment("'[]'")
      add :analysis, :map, null: false
      add :stop_on_guardrail, :boolean, null: false, default: false
      enum(:status, [:draft, :running, :stopped, :concluded, :archived], null: false)
      add :gate, :map
      add :frozen, :map
      add :started_at, :utc_datetime_usec
      add :stopped_at, :utc_datetime_usec
      add :analyzed_at, :utc_datetime_usec
      add :decision, :map
      timestamps()
    end

    create unique_index(:experiments, [:project_id, :env_id, :key])
    create index(:experiments, [:env_id, :status])
    create index(:experiments, [:flag_id])

    create table(:experiment_results, primary_key: false) do
      add :experiment_id, references(:experiments, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :computed_at, :utc_datetime_usec, null: false, primary_key: true
      add :window_end, :utc_datetime_usec, null: false
      add :result, :map, null: false
    end
  end
end
