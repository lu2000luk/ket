defmodule Ket.Tenancy.ProjectGrant do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  schema "project_grants" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :member_id, Ket.ID.Type, prefix: "mem", primary_key: true
    field :role, :string
    timestamps(updated_at: false)
  end
end
