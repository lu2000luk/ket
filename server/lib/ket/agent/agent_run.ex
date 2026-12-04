defmodule Ket.Agent.AgentRun do
  @moduledoc "An `agent_runs` row (07 §5.17): one agent conversation, its mode, counters and budget."
  use Ket.ID.Schema, prefix: "agr"

  @statuses ~w(running awaiting_approval awaiting_input completed stopped_limit cancelled failed interrupted)a

  @type t :: %__MODULE__{}

  schema "agent_runs" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :member_id, Ket.ID.Type, prefix: "mem"
    field :api_key_id, Ket.ID.Type, prefix: "key"

    field :kind, Ecto.Enum,
      values: ~w(chat api background automation eval subrun)a,
      default: :chat

    field :parent_run_id, Ket.ID.Type, prefix: "agr"
    field :status, Ecto.Enum, values: @statuses, default: :running
    field :mode, Ecto.Enum, values: ~w(ask propose auto dry_run)a, default: :propose
    field :plan_first, :boolean, default: false
    field :model_mode, Ecto.Enum, values: ~w(fast smart)a, default: :smart
    field :model_alias, :string
    field :title, :string
    field :node, :string
    field :last_seq, :integer, default: 0
    field :turns, :integer, default: 0
    field :tool_calls, :integer, default: 0
    field :input_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
    field :cache_read_tokens, :integer, default: 0
    field :cost_micros, :integer, default: 0
    field :budget_micros, :integer
    field :shared, :boolean, default: false
    field :pending, Ket.Types.JSON
    field :error, Ket.Types.JSON
    field :completed_at, :utc_datetime_usec
    # the request that started the run (13 §15.5 reverse link)
    field :request_id, :string
    timestamps()
  end

  @doc "Every run status."
  def statuses, do: @statuses

  @doc "Statuses a run ends in until a new message (07 §5.3)."
  def final?(status),
    do: status in [:completed, :stopped_limit, :cancelled, :failed, :interrupted]
end
