defmodule Ket.Ops.Approvals.Request do
  @moduledoc """
  An approval request (`approval_requests`, `Ket.Ops.Approvals`): Op `op` called with `params` in environment
  `env_id`, waiting for a second member. `base` = what the call was made against (the Op's `approval_base/2`),
  `subject` = what it changes (a flag key), `result` / `error` = the stored call's outcome once decided.
  """
  use Ket.ID.Schema, prefix: "apr"

  @type t :: %__MODULE__{}

  schema "approval_requests" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :op, :string
    field :permission, :string
    field :params, Ket.Types.JSON
    field :subject, :string
    field :base, Ket.Types.JSON
    field :status, Ecto.Enum, values: [:pending, :applied, :rejected, :failed, :expired]
    field :comment, :string
    field :requested_by, :string
    field :requested_kind, :string
    field :decided_by, :string
    field :decided_at, :utc_datetime_usec
    field :reason, :string
    field :result, Ket.Types.JSON
    field :error, Ket.Types.JSON
    field :expires_at, :utc_datetime_usec
    timestamps()
  end
end
