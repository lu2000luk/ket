defmodule Ket.Repo.Migrations.CreateProductMetrics do
  use Ecto.Migration
  import Ket.Migration

  # 21 §5.4 (#406): product data as metrics (`pdm_`, per env). `params` (the source's options), `labels` (the label
  # keys exported) and `state` (the guarded series of the last computation, cumulative for counters and
  # histograms) are JSON; `computed_at`, `reset_at` (the `_created` instant: creation or the last definition
  # change), `series_count` and `dropped_total` (series the cardinality guard folded) describe that state.
  def change do
    create table(:product_metrics) do
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      enum(:kind, [:counter, :gauge, :histogram], null: false)
      add :source, :text, null: false
      add :measure, :text, null: false
      add :params, :map, null: false, default: fragment("'{}'")
      add :labels, :map, null: false, default: fragment("'[]'")
      add :interval_s, :integer, null: false, default: 60
      add :max_series, :integer, null: false, default: 1000
      add :store, :boolean, null: false, default: true
      add :enabled, :boolean, null: false, default: true
      add :description, :text
      add :state, :map, null: false, default: fragment("'{}'")
      add :computed_at, :utc_datetime_usec
      add :reset_at, :utc_datetime_usec, null: false
      add :series_count, :integer, null: false, default: 0
      add :dropped_total, :bigint, null: false, default: 0
      add :last_error, :text
      add :created_by, :text
      timestamps()
    end

    create unique_index(:product_metrics, [:env_id, :name])
    create index(:product_metrics, [:enabled, :computed_at])
  end
end
