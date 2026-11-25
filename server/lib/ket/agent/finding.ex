defmodule Ket.Agent.Finding do
  @moduledoc "A `findings` row (07 §8.2): one detected anomaly, its facts (with contributors) and triage status."
  use Ket.ID.Schema, prefix: "fnd"

  @families ~w(event_volume dau crash new_issues ai_cost ai_errors script_errors srm)a
  @statuses ~w(open acknowledged dismissed resolved)a

  @type t :: %__MODULE__{}

  schema "findings" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :family, Ecto.Enum, values: @families
    field :metric, Ket.Types.JSON
    field :series, :string
    field :window_start, :utc_datetime_usec
    field :window_end, :utc_datetime_usec
    field :observed, :float
    field :baseline, :float
    field :score, :float
    field :severity, Ecto.Enum, values: ~w(info warning critical)a
    field :facts, Ket.Types.JSON, default: %{}
    field :summary, :string
    field :status, Ecto.Enum, values: @statuses, default: :open
    field :dedup_key, :string
    field :notified_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The metric families."
  def families, do: @families

  @doc "The triage statuses."
  def statuses, do: @statuses
end
