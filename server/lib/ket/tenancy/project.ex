defmodule Ket.Tenancy.Project do
  @moduledoc false
  use Ket.ID.Schema, prefix: "prj"

  schema "projects" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :slug, :string
    field :name, :string
    field :timezone, :string, default: "UTC"
    field :settings, Ket.Types.JSON, default: %{}
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  def changeset(project, attrs) do
    project
    |> cast(attrs, [:slug, :name, :timezone, :settings])
    |> validate_required([:slug, :name])
    |> Ket.Tenancy.validate_slug()
    |> unique_constraint(:slug, name: :projects_org_id_slug_index)
  end

  # org_id is fixed at creation: api keys, grants and audit rows keep the old org otherwise.
  def create_changeset(project, attrs) do
    project
    |> changeset(attrs)
    |> cast(attrs, [:org_id])
    |> validate_required([:org_id])
    |> foreign_key_constraint(:org_id)
  end
end
