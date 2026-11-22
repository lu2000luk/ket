defmodule Ket.AI.SatisfactionModel do
  @moduledoc """
  A satisfaction model version (`ai_satisfaction_models`, `stm_`, 04 §13.3): the learned per-project logistic
  regression (`coefficients` = `%{"bias" => b, "weights" => %{feature => w}}`), its holdout `metrics` and whether it
  is the `promoted` version estimates use.
  """
  use Ket.ID.Schema, prefix: "stm"

  @type t :: %__MODULE__{}

  schema "ai_satisfaction_models" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :kind, :string, default: "logistic"
    field :coefficients, Ket.Types.JSON, default: %{}
    field :metrics, Ket.Types.JSON, default: %{}
    field :promoted, :boolean, default: false
    field :inserted_at, :utc_datetime_usec
  end
end
