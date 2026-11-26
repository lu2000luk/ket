defmodule Ket.Ops.Proposals.Proposal do
  @moduledoc """
  An action proposal (`action_proposals`, `prp_`, 07 §4.7, §5.17): a model's call of a confirmation-gated Op,
  waiting for a human. `tool` is the Op the client called (`ops.call` wraps the gated `op`), `input` its arguments
  (`input_digest` = SHA-256 of their canonical JSON, re-checked when the approved call runs), `dry_run` the Op's
  dry-run output when it has one, `policy` how a human confirms it (`form`, `url`, `second_member`; `card*` for
  the agent's own approval cards).
  """
  use Ket.ID.Schema, prefix: "prp"

  @type t :: %__MODULE__{}

  @statuses [:pending, :approved, :applied, :failed, :rejected, :expired, :undone]

  schema "action_proposals" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :source, Ecto.Enum, values: [:agent, :mcp, :api]
    field :run_id, Ket.ID.Type, prefix: "agr"
    field :call_id, :string
    field :actor_key_id, Ket.ID.Type, prefix: "key"
    field :requested_for, Ket.ID.Type, prefix: "mem"
    field :tool, :string
    field :op, :string
    field :input, Ket.Types.JSON
    field :input_digest, :binary
    field :dry_run, Ket.Types.JSON, default: %{}
    field :risk, Ecto.Enum, values: [:read, :write, :destructive, :egress, :irreversible]
    field :policy, Ecto.Enum, values: [:card, :card_typed, :form, :url, :second_member]
    field :status, Ecto.Enum, values: @statuses
    field :decided_by, Ket.ID.Type, prefix: "mem"
    field :decided_via, :string
    field :decision_note, :string
    field :decided_at, :utc_datetime_usec
    field :result, Ket.Types.JSON
    field :undo, Ket.Types.JSON
    field :undo_of, Ket.ID.Type, prefix: "prp"
    field :expires_at, :utc_datetime_usec
    timestamps()
  end

  @doc false
  def statuses, do: @statuses
end
