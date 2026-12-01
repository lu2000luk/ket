defmodule Ket.AI.Prompt do
  @moduledoc """
  A prompt (`ai_prompts`, `prm_`, 04 §15.1): a project-level slug with immutable versions. `type` is `managed`
  (messages, variables, model and params, used as `ket/prompt:<slug>`) or `basic` (a plain text snippet a system
  prompt includes as `%{ket:prompts:<slug>}`, `Ket.AI.PromptTemplating`).
  """
  use Ket.ID.Schema, prefix: "prm"

  @type t :: %__MODULE__{}

  schema "ai_prompts" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :slug, :string
    field :description, :string
    field :type, :string, default: "managed"
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end
end
