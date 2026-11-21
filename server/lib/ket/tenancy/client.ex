defmodule Ket.Tenancy.Client do
  @moduledoc false
  use Ket.ID.Schema, prefix: "cli"

  schema "clients" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :slug, :string
    field :platform, Ecto.Enum, values: [:web, :ios, :android, :server, :desktop, :other]
    timestamps()
  end

  def changeset(client, attrs) do
    client
    |> cast(attrs, [:project_id, :slug, :platform])
    |> validate_required([:project_id, :slug, :platform])
    |> Ket.Tenancy.validate_slug()
    |> foreign_key_constraint(:project_id)
    |> unique_constraint(:slug, name: :clients_project_id_slug_index)
  end
end
