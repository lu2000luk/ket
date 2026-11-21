defmodule Ket.Ops.Computed.Entry do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ComputedEntry",
    type: :object,
    properties: %{
      key: %Schema{type: :string},
      user_id: %Schema{
        type: :string,
        nullable: true,
        description: "`usr_` id; null for a global value"
      },
      value: %Schema{description: "any JSON value; null when missing"},
      version: %Schema{
        type: :integer,
        nullable: true,
        description: "monotonic; the ETag of /c/v1 reads"
      },
      updated_at: %Schema{type: :string, format: :"date-time", nullable: true},
      expires_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })

  @doc false
  def missing(key, user_id),
    do: %{key: key, user_id: user_id, value: nil, version: nil, updated_at: nil, expires_at: nil}
end

defmodule Ket.Ops.Computed.Definition do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @fields [
    :id,
    :project_id,
    :key,
    :scope,
    :visibility,
    :ttl_seconds,
    :value_schema,
    :description,
    :webhook
  ]

  OpenApiSpex.schema(%{
    title: "ComputedDefinition",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`cmp_` id"},
      project_id: %Schema{type: :string},
      key: %Schema{type: :string},
      scope: %Schema{type: :string, enum: ["global", "user"]},
      visibility: %Schema{type: :string, enum: ["secret", "public_verified", "public"]},
      ttl_seconds: %Schema{type: :integer, nullable: true},
      value_schema: %Schema{type: :object, nullable: true},
      description: %Schema{type: :string, nullable: true},
      webhook: %Schema{type: :boolean}
    }
  })

  @doc false
  def render(d), do: Map.take(d, @fields)
end
