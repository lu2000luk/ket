defmodule Ket.Scripts.Script do
  @moduledoc "A script of a project (`scripts`, 03 §9.1): slug, name, runtime and where it was authored."
  use Ket.ID.Schema, prefix: "scr"

  @type t :: %__MODULE__{}

  schema "scripts" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :slug, :string
    field :name, :string
    field :description, :string
    field :runtime, Ecto.Enum, values: [:js, :elixir, :external], default: :js
    field :origin, Ecto.Enum, values: [:dashboard, :cli, :agent, :template, :git]
    field :created_by, :string
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @slug ~r/^[a-z0-9][a-z0-9_-]{0,62}$/

  def changeset(script, attrs) do
    script
    |> cast(attrs, [:project_id, :slug, :name, :description, :runtime, :origin, :created_by])
    |> validate_required([:project_id, :slug, :name, :runtime, :origin, :created_by])
    |> validate_format(:slug, @slug,
      message: "lowercase letters, digits, - and _, at most 63, starting with a letter or digit"
    )
    |> validate_length(:name, max: 200)
    |> validate_length(:description, max: 2000)
    |> unique_constraint(:slug, name: :scripts_project_id_slug_index)
  end
end
