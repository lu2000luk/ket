defmodule Ket.Computed.Definition do
  @moduledoc "A computed key of a project (`computed_definitions`, 02 §11.1)."
  use Ket.ID.Schema, prefix: "cmp"

  @type t :: %__MODULE__{}

  schema "computed_definitions" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :key, :string
    field :scope, Ecto.Enum, values: [:global, :user], default: :global
    field :visibility, Ecto.Enum, values: [:secret, :public_verified, :public], default: :secret
    field :ttl_seconds, :integer
    field :value_schema, Ket.Types.JSON
    field :description, :string
    field :webhook, :boolean, default: false
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc false
  def changeset(definition, attrs) do
    definition
    |> cast(attrs, [
      :key,
      :scope,
      :visibility,
      :ttl_seconds,
      :value_schema,
      :description,
      :webhook
    ])
    |> validate_required([:key, :scope, :visibility])
    |> validate_format(:key, Ket.Computed.key_format())
    |> validate_number(:ttl_seconds,
      greater_than: 0,
      less_than_or_equal_to: div(Ket.Computed.max_ttl_ms(), 1000)
    )
    |> validate_length(:description, max: 1000)
    |> unique_constraint(:key, name: :computed_definitions_project_id_key_index)
  end
end
