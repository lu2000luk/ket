defmodule Ket.Tenancy.Membership do
  @moduledoc false
  use Ecto.Schema

  import Ecto.Changeset

  # 01 4.5: org roles on memberships, project roles on project grants; the migration's CHECK repeats the list
  @roles ~w(owner admin member viewer)

  def roles, do: @roles

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  schema "memberships" do
    field :org_id, Ket.ID.Type, prefix: "org", primary_key: true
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
