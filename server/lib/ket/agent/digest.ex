defmodule Ket.Agent.Digest do
  @moduledoc "A `digests` row (07 §8.3): one project's weekly fact sheet, its narrative, validator result and deliveries."
  use Ket.ID.Schema, prefix: "dig"

  @type t :: %__MODULE__{}

  schema "digests" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :period_start, :utc_datetime_usec
    field :period_end, :utc_datetime_usec
    field :facts, Ket.Types.JSON, default: %{}
    field :narrative, :string
    field :validator, Ket.Types.JSON, default: %{}
    field :delivered, Ket.Types.JSON, default: %{}
    field :inserted_at, :utc_datetime_usec
  end
end
