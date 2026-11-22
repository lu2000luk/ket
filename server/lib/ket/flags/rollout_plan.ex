defmodule Ket.Flags.RolloutPlan do
  @moduledoc """
  An incremental rollout plan (`flag_rollout_plans`, 05 §2.1, §5.1) of one rule (`rule_id`, or `$default`) of a flag
  in one environment. `current_step` = steps applied so far; `next_at` = when the next one is due (nil when none is).
  """
  use Ket.ID.Schema, prefix: "frp"

  @type t :: %__MODULE__{}

  schema "flag_rollout_plans" do
    field :flag_id, Ket.ID.Type, prefix: "flg"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :rule_id, :string
    field :plan, Ket.Types.JSON
    field :guards, Ket.Types.JSON, default: []

    field :status, Ecto.Enum, values: [:active, :paused, :halted, :completed, :cancelled]

    field :current_step, :integer, default: 0
    field :next_at, :utc_datetime_usec
    field :stepped_at, :utc_datetime_usec
    field :applied_rollout, :integer
    field :halt_reason, Ket.Types.JSON
    field :created_by, :string
    # the flag's key, filled by `Ket.Flags.Rollouts` reads
    field :key, :string, virtual: true
    timestamps()
  end
end
