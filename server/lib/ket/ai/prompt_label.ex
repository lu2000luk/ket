defmodule Ket.AI.PromptLabel do
  @moduledoc """
  A prompt label in one environment (`ai_prompt_labels`, 04 §15.1): `production`, `staging` or a custom name pointing
  at a version; `previous_version_id` is where `rollback` moves it back to.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ai_prompt_labels" do
    field :prompt_id, Ket.ID.Type, prefix: "prm", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :label, :string, primary_key: true
    field :version_id, Ket.ID.Type, prefix: "pmv"
    field :previous_version_id, Ket.ID.Type, prefix: "pmv"
    field :updated_at, :utc_datetime_usec
  end
end
