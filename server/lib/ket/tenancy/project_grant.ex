defmodule Ket.Tenancy.ProjectGrant do
  @moduledoc false
  use Ecto.Schema

  import Ecto.Changeset

  # 01 4.5: org roles on memberships, project roles on project grants; the migration's CHECK repeats the list
  @roles ~w(project_admin developer analyst viewer)

  def roles, do: @roles

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  schema "project_grants" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :member_id, Ket.ID.Type, prefix: "mem", primary_key: true
    field :role, :string
    timestamps(updated_at: false)
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:role])
    |> validate_required([:role])
    |> validate_inclusion(:role, @roles)
  end
end
