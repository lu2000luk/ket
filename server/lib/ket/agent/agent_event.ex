defmodule Ket.Agent.AgentEvent do
  @moduledoc "An `agent_events` row (07 §5.12, §5.17): one persisted event of a run, `seq` ascending from 1."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "agent_events" do
    field :run_id, Ket.ID.Type, prefix: "agr", primary_key: true
    field :seq, :integer, primary_key: true
    field :type, :string
    field :payload, Ket.Types.JSON, default: %{}
    field :inserted_at, :utc_datetime_usec
  end
end
