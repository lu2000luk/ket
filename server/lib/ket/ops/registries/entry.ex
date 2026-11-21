defmodule Ket.Ops.Registries.Entry do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "RegistryEntry",
    type: :object,
    properties: %{
      project_id: %Schema{type: :string},
      kind: %Schema{type: :string, enum: ["platform", "device_type", "feedback_source"]},
      key: %Schema{type: :string},
      label: %Schema{type: :string},
      icon: %Schema{type: :string, nullable: true},
      category: %Schema{type: :string, nullable: true},
      builtin: %Schema{type: :boolean},
      archived_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })

  @doc false
  def render(e),
    do: Map.take(e, [:project_id, :kind, :key, :label, :icon, :category, :builtin, :archived_at])
end
