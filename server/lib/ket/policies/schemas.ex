defmodule Ket.Policies.Policy do
  @moduledoc """
  A behavior policy of an environment (`policies`, 05 §2.5, §8.6); `definition` is checked by
  `Ket.Policies.Definition`, `salt` (explore/holdout bucketing) is fixed at create. `assigned_model`,
  `assigned_at` and `assign_watermark` describe the last completed assignment run (`Ket.Policies.Assign`).
  """
  use Ket.ID.Schema, prefix: "pol"

  @type t :: %__MODULE__{}

  schema "policies" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key, :string
    field :name, :string
    field :definition, Ket.Types.JSON
    field :salt, :string
    field :status, Ecto.Enum, values: [:draft, :learning, :active, :paused, :halted]
    field :experiment_id, Ket.ID.Type, prefix: "exp"
    field :current_model, :integer
    field :halt_reason, Ket.Types.JSON
    field :fitted_at, :utc_datetime_usec
    field :assigned_model, :integer
    field :assigned_at, :utc_datetime_usec
    field :assign_watermark, :integer
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc false
  def changeset(p, attrs) do
    p
    |> cast(attrs, [:key, :name, :definition])
    |> validate_required([:key, :name, :definition])
    |> validate_format(:key, ~r/\A[a-z0-9][a-z0-9_\-]{0,63}\z/,
      message: "must be 1..64 of a-z, 0-9, _ and -, starting with a letter or digit"
    )
    |> validate_length(:name, min: 1, max: 200)
    |> unique_constraint(:key, name: :policies_env_id_key_index)
  end
end

defmodule Ket.Policies.Model do
  @moduledoc """
  One fitted delta model of a policy (`policy_models`, 05 §2.5, §8.6.3): per candidate flag and variant the
  per-dimension Δ and se against the flag's control (`deltas`), the linear scorers (05 §8.6.2, filled by the
  assignment fit) and the fit's `diagnostics` (state, SRM, exclusions, overlap trimming, learning per variant).
  `deltas` above 1 MB is a `Ket.Storage` reference `{"$storage": key, "bytes": n}`.
  """
  use Ket.ID.Schema, prefix: "plm"

  @type t :: %__MODULE__{}

  schema "policy_models" do
    field :policy_id, Ket.ID.Type, prefix: "pol"
    field :version, :integer
    field :space_model_version, :integer
    field :delta_source, Ecto.Enum, values: [:randomized, :observational]
    field :biased, :boolean
    field :deltas, Ket.Types.JSON
    field :scorers, Ket.Types.JSON
    field :diagnostics, Ket.Types.JSON
    field :fitted_at, :utc_datetime_usec
  end
end
