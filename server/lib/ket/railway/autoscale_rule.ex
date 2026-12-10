defmodule Ket.Railway.AutoscaleRule do
  @moduledoc """
  One Ket-driven horizontal autoscaling rule of a Railway service (`railway_autoscale_rules`, 27 §16 idea 7, #574),
  keyed by its `railway` install and `name`. `service_id` nil is Ket's own service. `kind` `metric` scales by
  `step` when `metric` stays above `scale_out_above` (or below `scale_in_below`) for `for_s`; `schedule` sets the
  replicas of the window in force (`Ket.Railway.Autoscale`). `min`/`max` bound each region in `regions` (empty:
  the service's regions now), `cooldown_s` (≥ 300) separates two actions, `last_evaluation` is the evaluator's last
  verdict and `last_change_id` the `rsc_` change of its last action.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "railway_autoscale_rules" do
    field :integration_id, Ket.ID.Type, prefix: "int", primary_key: true
    field :name, :string, primary_key: true
    field :service_id, :string
    field :enabled, :boolean, default: false
    field :kind, Ecto.Enum, values: [:metric, :schedule]
    field :metric, Ket.Types.JSON
    field :scale_out_above, :float
    field :scale_in_below, :float
    field :for_s, :integer, default: 300
    field :schedule, Ket.Types.JSON
    field :min, :integer, default: 1
    field :max, :integer
    field :step, :integer, default: 1
    field :cooldown_s, :integer, default: 600
    field :regions, Ket.Types.JSON, default: []
    field :last_action_at, :utc_datetime_usec
    field :last_change_id, Ket.ID.Type, prefix: "rsc"
    field :last_evaluation, Ket.Types.JSON, default: %{}
    field :created_by, :string
    timestamps(type: :utc_datetime_usec)
  end
end
