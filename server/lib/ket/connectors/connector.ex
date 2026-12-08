defmodule Ket.Connectors.Connector do
  @moduledoc """
  A project's connector (`connectors`, `cnn_`, 03 §12.1): the name scripts use in `utils.app.db("<name>")` and the
  kind. Targets and credentials are per environment (`Ket.Connectors.EnvConfig`).
  """
  use Ket.ID.Schema, prefix: "cnn"

  @type t :: %__MODULE__{}

  @kinds [
    :postgres,
    :mysql,
    :redis,
    :mongodb,
    :sqlite,
    :clickhouse,
    :http,
    :prometheus,
    :loki,
    :tempo
  ]

  schema "connectors" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :name, :string
    field :kind, Ecto.Enum, values: @kinds
    field :description, :string
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc "Every connector kind of the schema (drivers: `Ket.Connectors.driver/1`)."
  def kinds, do: @kinds

  @name ~r/\A[a-z][a-z0-9_\-]{0,62}\z/

  @doc false
  def changeset(c, attrs, fields) do
    c
    |> cast(attrs, fields)
    |> validate_required([:name, :kind])
    |> validate_format(:name, @name,
      message: "must start with a-z and use a-z, 0-9, _ and - (at most 63)"
    )
    |> validate_length(:description, max: 1000)
    |> unique_constraint([:project_id, :name],
      name: :connectors_project_id_name_index,
      message: "a connector with this name exists"
    )
  end
end
