defmodule Ket.AI.PromptVersion do
  @moduledoc """
  An immutable prompt version (`ai_prompt_versions`, `pmv_`, 04 §15.1): `template` messages `[%{"role", "content"}]`
  with mustache `{{var}}` placeholders, `variables_schema` (the JSON Schema subset of `Ket.Flags.Schema`), `model`
  (an alias slug or `<provider>/<model>`), default `params`, and `cache_breakpoints` (template message indexes that
  end a cached prefix). A basic prompt's version has no `model` and one system message holding its text.

  `prompt_type` (virtual) is the prompt's type, filled where versions are loaded for the env snapshot.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, Ket.ID.Type, prefix: "pmv", autogenerate: true}
  schema "ai_prompt_versions" do
    field :prompt_id, Ket.ID.Type, prefix: "prm"
    field :number, :integer
    field :template, Ket.Types.JSON
    field :variables_schema, Ket.Types.JSON, default: %{}
    field :model, :string
    field :params, Ket.Types.JSON, default: %{}
    field :cache_breakpoints, Ket.Types.JSON, default: []
    field :created_by, :string
    field :inserted_at, :utc_datetime_usec
    field :prompt_type, :string, virtual: true
  end
end
