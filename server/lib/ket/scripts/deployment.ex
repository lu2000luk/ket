defmodule Ket.Scripts.Deployment do
  @moduledoc """
  A deployment of a script version to an environment and track (`script_deployments`, 03 §9.1, §9.3). At most one
  `active`/`paused`/`quarantined` row per `(env, script, track, branch)`; ended rows keep the history and the
  rollback chain (`previous_id`).
  """
  use Ket.ID.Schema, prefix: "dpl"

  @type t :: %__MODULE__{}

  @statuses [:active, :paused, :superseded, :rolled_back, :quarantined]

  schema "script_deployments" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :script_id, Ket.ID.Type, prefix: "scr"
    field :script_version_id, Ket.ID.Type, prefix: "scv"
    field :track, Ecto.Enum, values: [:stable, :canary]
    field :branch, :string, default: ""
    field :rollout_bp, :integer, default: 10_000
    # when rollout_bp last changed (nil = inserted_at): the canary step clock (03 §9.5)
    field :rollout_at, :utc_datetime_usec
    field :status, Ecto.Enum, values: @statuses
    field :granted_caps, Ket.Types.JSON, default: %{}
    field :auto_rollback, Ket.Types.JSON, default: %{}
    field :previous_id, Ket.ID.Type, prefix: "dpl"
    field :reason, :string
    field :created_by, :string
    field :approved_by, :string
    timestamps(updated_at: false)
    field :ended_at, :utc_datetime_usec
  end

  @doc "Statuses that hold the `(env, script, track, branch)` slot."
  def live, do: [:active, :paused, :quarantined]
end
