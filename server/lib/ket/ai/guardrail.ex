defmodule Ket.AI.Guardrail do
  @moduledoc """
  An env guardrail (`ai_guardrails`, `grd_`, 04 §14, §17.1), applied in `position` order. `check_kind` is one of
  `Ket.AI.Guardrails.checks/0`, `config` its settings, `action` `block | redact | flag | route:<model>`,
  `applies_to` `%{"models" => [..], "keys" => [..]}` (empty = every request), `stream_mode` what a post check does
  on a streamed response (`flag` after the stream, or `buffered`: the whole response is held and checked first).
  """
  use Ket.ID.Schema, prefix: "grd"

  @type t :: %__MODULE__{}

  schema "ai_guardrails" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :position, :integer
    field :name, :string
    field :stage, Ecto.Enum, values: [:pre, :post]
    field :check_kind, :string
    field :config, Ket.Types.JSON, default: %{}
    field :action, :string
    field :applies_to, Ket.Types.JSON, default: %{}
    field :stream_mode, Ecto.Enum, values: [:flag, :buffered], default: :flag
    field :enabled, :boolean, default: true
    timestamps()
  end

  @doc false
  def changeset(row, attrs) do
    row
    |> cast(attrs, [
      :name,
      :stage,
      :check_kind,
      :config,
      :action,
      :applies_to,
      :stream_mode,
      :enabled,
      :position
    ])
    |> validate_required([:name, :stage, :check_kind, :action, :position])
    |> validate_length(:name, min: 1, max: 100)
  end
end
