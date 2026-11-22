defmodule Ket.Secrets.Secret do
  @moduledoc "A secret of a project (`secrets`, 03 §11); its values per environment are `Ket.Secrets.Value` rows."
  use Ket.ID.Schema, prefix: "sec"

  @type t :: %__MODULE__{}

  @name ~r/\A[A-Za-z_][A-Za-z0-9_-]{0,63}\z/

  schema "secrets" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :name, :string
    field :description, :string
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc "Whether `name` is a valid secret name (also the path of a secret ref)."
  def valid_name?(name), do: is_binary(name) and Regex.match?(@name, name)

  @doc false
  def changeset(secret, attrs) do
    secret
    |> cast(attrs, [:name, :description])
    |> validate_required([:name])
    |> validate_format(:name, @name, message: "must match [A-Za-z_][A-Za-z0-9_-]{0,63}")
    |> validate_length(:description, max: 1000)
    |> unique_constraint(:name, name: :secrets_project_id_name_index)
    |> unique_constraint(:name, name: :secrets_org_id_name_index)
  end
end
