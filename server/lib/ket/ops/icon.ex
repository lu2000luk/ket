defmodule Ket.Ops.Icon do
  @moduledoc false
  # the optional `icon` of dashboards, insights, flags, experiments and event definitions (owner item 3n,
  # `Ket.Types.Icon`, `Ket.Icons`): the output and input schemas and the update Ops' handling of it
  alias Ket.Types.Icon, as: IconType
  alias OpenApiSpex.Schema

  @types ["emoji", "icon", "image"]

  @doc false
  def schema,
    do: %Schema{
      type: :object,
      nullable: true,
      description: """
      the entity's icon or null: {"type": "emoji", "value": "🚀"}, {"type": "icon", "value": "<lucide name>",
      "color"?: theme color} or {"type": "image", "value": "<sha256>.<ext>"}, served at /api/v1/icons/<value>
      """,
      properties: %{
        type: %Schema{type: :string, enum: @types},
        value: %Schema{type: :string},
        color: %Schema{type: :string, enum: IconType.colors()}
      }
    }

  @doc false
  def input,
    do: %Schema{
      type: :object,
      nullable: true,
      additionalProperties: false,
      description: """
      sets the icon; null removes it. emoji: value = one emoji. icon: value = a Lucide icon name (kebab case),
      color? = #{Enum.join(IconType.colors(), ", ")}. image: data = a base64 PNG, WebP or SVG (at most 256 KB;
      SVGs are sanitized), or value = an image icon already uploaded.
      """,
      properties: %{
        type: %Schema{type: :string, enum: @types},
        value: %Schema{type: :string, maxLength: 128},
        color: %Schema{type: :string, enum: IconType.colors()},
        data: %Schema{type: :string, maxLength: 360_000}
      },
      required: [:type]
    }

  @doc false
  # `{:ok, %{icon: icon}}` when the caller sent one (an image upload stored), `%{icon: nil}` for an explicit null,
  # `%{}` when it was left out
  def attrs(input, opts) do
    case {Map.get(input, :icon), :icon in (opts[:nulls] || [])} do
      {nil, true} -> {:ok, %{icon: nil}}
      {nil, false} -> {:ok, %{}}
      {icon, _} -> with {:ok, icon} <- Ket.Icons.prepare(icon), do: {:ok, %{icon: icon}}
    end
  end
end
