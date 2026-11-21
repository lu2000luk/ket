defmodule Ket.Tenancy.Org do
  @moduledoc false
  use Ket.ID.Schema, prefix: "org"

  schema "orgs" do
    field :slug, :string
    field :name, :string
    field :settings, Ket.Types.JSON, default: %{}
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  def changeset(org, attrs) do
    org
    |> cast(attrs, [:slug, :name, :settings])
    |> validate_required([:slug, :name])
    |> Ket.Tenancy.validate_slug()
    |> unique_constraint(:slug)
  end
end
