defmodule Ket.Krm.Profile do
  @moduledoc """
  A KRM config profile (`krm_profiles`, `krp_`, 26 §5.2 level 3): a named partial config ("linux-web", "gpu-box")
  that monitors list in an order, later profiles winning. `config` may hold `lock`. `position` orders the env's
  profile list (`krm_profiles.reorder`).
  """
  use Ket.ID.Schema, prefix: "krp"

  @type t :: %__MODULE__{}

  @name ~r/\A[a-z0-9][a-z0-9._-]{0,62}\z/

  schema "krm_profiles" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :description, :string
    field :config, Ket.Types.JSON, default: %{}
    field :position, :integer, default: 0
    field :created_by, :string
    timestamps()
  end

  @doc false
  def changeset(p, attrs) do
    p
    |> cast(attrs, [:name, :description, :config])
    |> validate_required([:name])
    |> validate_format(:name, @name,
      message: "must start with a-z or 0-9 and use a-z, 0-9, ., _ and - (at most 63)"
    )
    |> validate_length(:description, max: 2000)
    |> validate_change(:config, fn :config, c ->
      if is_map(c), do: [], else: [config: "must be an object"]
    end)
    |> unique_constraint([:env_id, :name])
  end
end
