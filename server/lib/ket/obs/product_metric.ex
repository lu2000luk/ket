defmodule Ket.Obs.ProductMetric do
  @moduledoc """
  A product metric definition (`product_metrics`, `pdm_`, 21 §5.4) and its last guarded values (`state`); validated
  and computed by `Ket.Obs.ProductMetrics`.
  """
  use Ket.ID.Schema, prefix: "pdm"

  @type t :: %__MODULE__{}

  schema "product_metrics" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :kind, :string
    field :source, :string
    field :measure, :string
    field :params, Ket.Types.JSON, default: %{}
    field :labels, Ket.Types.JSON, default: []
    field :interval_s, :integer, default: 60
    field :max_series, :integer, default: 1000
    field :store, :boolean, default: true
    field :enabled, :boolean, default: true
    field :description, :string
    field :state, Ket.Types.JSON, default: %{}
    field :computed_at, :utc_datetime_usec
    field :reset_at, :utc_datetime_usec
    field :series_count, :integer, default: 0
    field :dropped_total, :integer, default: 0
    field :last_error, :string
    field :created_by, :string
    timestamps()
  end
end
