defmodule Ket.Behavior.Space do
  @moduledoc """
  A behavior space of a project (`behavior_spaces`, 02 §9.6); `definition` is checked by `Ket.Behavior.Definition`.
  """
  use Ket.ID.Schema, prefix: "bsp"

  @type t :: %__MODULE__{}

  schema "behavior_spaces" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :key, :string
    field :name, :string
    field :description, :string
    field :definition, Ket.Types.JSON
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc false
  def changeset(space, attrs) do
    space
    |> cast(attrs, [:key, :name, :description, :definition])
    |> validate_required([:key, :name, :definition])
    |> validate_format(:key, ~r/\A[a-z0-9][a-z0-9_\-]{0,63}\z/,
      message: "must be 1..64 of a-z, 0-9, _ and -, starting with a letter or digit"
    )
    |> validate_length(:name, min: 1, max: 200)
    |> validate_length(:description, max: 1000)
    |> unique_constraint(:key, name: :behavior_spaces_project_id_key_index)
  end
end

defmodule Ket.Behavior.Model do
  @moduledoc """
  One computed model version of a space in an env (`behavior_space_models`): the frozen definition snapshot,
  feature map, normalization (`mu`, `sigma`, `scale`), optional PCA and k-means artifacts (`Ket.Behavior.Compute`).
  """
  use Ecto.Schema

  @primary_key false
  @type t :: %__MODULE__{}

  schema "behavior_space_models" do
    field :space_id, Ket.ID.Type, prefix: "bsp", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :model_version, :integer, primary_key: true
    field :stats, Ket.Types.JSON
    field :users, :integer
    field :computed_at, :utc_datetime_usec
  end
end

defmodule Ket.Behavior.State do
  @moduledoc """
  The latest runs of a space in an env (`behavior_space_states`): the current `model_version`, users scored by the
  last full and incremental runs and when they started, and `attempted_at`/`last_mode`/`last_error` of the latest.
  """
  use Ecto.Schema

  @primary_key false
  @type t :: %__MODULE__{}

  schema "behavior_space_states" do
    field :space_id, Ket.ID.Type, prefix: "bsp", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :model_version, :integer
    field :users, :integer
    field :incremental_users, :integer
    field :last_full_at, :utc_datetime_usec
    field :last_incremental_at, :utc_datetime_usec
    field :attempted_at, :utc_datetime_usec
    field :last_mode, :string
    field :last_error, :string
  end
end
