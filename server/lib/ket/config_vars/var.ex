defmodule Ket.ConfigVars.Var do
  @moduledoc "A typed config var of a project (`config_vars`, 03 §11); its values per environment are `Ket.ConfigVars.Value` rows."
  use Ket.ID.Schema, prefix: "cfg"

  @type t :: %__MODULE__{}

  @key ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/

  schema "config_vars" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :key, :string
    field :type, Ecto.Enum, values: [:string, :number, :boolean, :json]
    field :description, :string
    # `%{"v" => value}` or nil (no default)
    field :default_value, :map
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc "Whether `key` is a valid config var key."
  def valid_key?(key), do: is_binary(key) and Regex.match?(@key, key)

  @doc false
  def changeset(var, attrs) do
    var
    |> cast(attrs, [:key, :type, :description, :default_value])
    |> validate_required([:key, :type])
    |> validate_format(:key, @key, message: "must match [A-Za-z_][A-Za-z0-9_]{0,63}")
    |> validate_length(:description, max: 1000)
    |> unique_constraint(:key, name: :config_vars_project_id_key_index)
  end
end

defmodule Ket.ConfigVars.Value do
  @moduledoc "The value of a config var in one environment (`config_values`), stored as `%{\"v\" => value}`."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "config_values" do
    field :config_var_id, Ket.ID.Type, prefix: "cfg", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :value, :map
    field :updated_by, :string
    field :updated_at, :utc_datetime_usec
  end
end
