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
    |> cast(attrs, [:org_id, :slug, :name, :timezone, :settings])
    |> validate_required([:org_id, :slug, :name])
    |> Ket.Tenancy.validate_slug()
    |> foreign_key_constraint(:org_id)
    |> unique_constraint(:slug, name: :projects_org_id_slug_index)
  end
end
