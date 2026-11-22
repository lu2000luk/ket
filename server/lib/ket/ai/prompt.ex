defmodule Ket.AI.Prompt do
  @moduledoc "A managed prompt (`ai_prompts`, `prm_`, 04 §15.1): a project-level slug with immutable versions."
  use Ket.ID.Schema, prefix: "prm"

  @type t :: %__MODULE__{}

  schema "ai_prompts" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :slug, :string
    field :description, :string
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end
end
