defmodule Ket.Tenancy.Membership do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  schema "memberships" do
    field :org_id, Ket.ID.Type, prefix: "org", primary_key: true
    field :member_id, Ket.ID.Type, prefix: "mem", primary_key: true
    field :role, :string
    timestamps(updated_at: false)
  end
end
