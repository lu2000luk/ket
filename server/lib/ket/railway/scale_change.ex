defmodule Ket.Railway.ScaleChange do
  @moduledoc """
  One replica layout change of a Railway service (`railway_scale_changes`, `rsc_`, 27 §14.1), manual or autoscale.
  `before` and `after` are layouts (region → replicas); `state` goes `pending` → `applying` (the change is being
  sent) → `waiting` (the deployment and cluster-join watch) → `done` or `failed`, and a change that a later
  rollback undid is `rolled_back`. `path` is how it was sent (`update`: `serviceInstanceUpdate`; `staged`:
  `environmentPatchCommit`); `base_deployment_id` the latest deployment before it, `deployment_id` the one
  watched; `status` the last watch (deployment status, running and clustered layouts).
  """
  use Ket.ID.Schema, prefix: "rsc"

  @type t :: %__MODULE__{}

  @states [:pending, :applying, :waiting, :done, :failed, :rolled_back]

  schema "railway_scale_changes" do
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :service_id, :string
    field :environment_id, :string
    field :before, Ket.Types.JSON, default: %{}
    field :after, Ket.Types.JSON, default: %{}
    field :set_draining, :boolean, default: false
    field :actor, :string
    field :reason, :string
    field :state, Ecto.Enum, values: @states, default: :pending
    field :path, Ecto.Enum, values: [:update, :staged], default: :update
    field :base_deployment_id, :string
    field :deployment_id, :string
    field :rollback_of, Ket.ID.Type, prefix: "rsc"
    field :warnings, Ket.Types.JSON, default: []
    field :status, Ket.Types.JSON, default: %{}
    field :redeployed_at, :utc_datetime_usec
    field :error, :string
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The states that are still moving (one per service at a time)."
  @spec open_states() :: [atom()]
  def open_states, do: [:pending, :applying, :waiting]
end
