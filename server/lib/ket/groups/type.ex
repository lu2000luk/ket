defmodule Ket.Groups.Type do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  schema "group_types" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :type_index, :integer, primary_key: true
    field :name, :string
    field :display_name, :string
    field :display_name_plural, :string
    timestamps(updated_at: false)
  end
end
