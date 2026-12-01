defmodule Ket.Flags.Flag do
  @moduledoc "A flag definition of a project (`flags`, 05 §2.1): key, value type, variants, lifecycle metadata."
  use Ket.ID.Schema, prefix: "flg"

  @type t :: %__MODULE__{}

  schema "flags" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :key, :string
    field :name, :string
    field :description, :string

    field :value_type, Ecto.Enum,
      values: [:boolean, :string, :number, :integer, :enum, :json, :branch]

    field :variants, Ket.Types.JSON
    field :value_schema, Ket.Types.JSON
    field :enum_values, Ket.Types.JSON
    field :branch_scope, Ket.Types.JSON
    field :branch_priority, :integer
    field :salt, :string
    field :lifecycle, Ecto.Enum, values: [:temporary, :permanent], default: :temporary
    field :owner_member_id, Ket.ID.Type, prefix: "mem"
    field :tags, Ket.Types.JSON, default: []
    field :expires_on, :date
    field :client_visible, :boolean, default: true
    field :archived_at, :utc_datetime_usec
    field :icon, Ket.Types.Icon
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end
end
