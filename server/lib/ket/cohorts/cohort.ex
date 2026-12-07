defmodule Ket.Cohorts.Cohort do
  @moduledoc """
  A cohort of a project (`cohorts`, 02 §10.6); `definition` is checked by `Ket.Cohorts.Definition`. `key` (optional,
  unique among the project's live cohorts) is `$cohort_key` and the `cohorts.entered:<key>` hook key; keys starting
  with `$` belong to the built-in lifecycle cohorts (`Ket.Cohorts.Lifecycle`) and cannot be set or changed.
  `emit_events` turns on `$cohort_entered` / `$cohort_exited` events from the materialization diff (05 §12.4).
  """
  use Ket.ID.Schema, prefix: "coh"

  @type t :: %__MODULE__{}

  schema "cohorts" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :name, :string
    field :description, :string
    field :kind, Ecto.Enum, values: [:dynamic, :static]
    field :definition, Ket.Types.JSON
    field :key, :string
    field :emit_events, :boolean, default: false
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc false
  # 06 §5.6.2 data classes (DSR coverage: ch:cohorts)
  def __data_classes__, do: %{definition: [:identifier]}

  @doc false
  def changeset(cohort, attrs) do
    cohort
    |> cast(attrs, [:name, :description, :kind, :definition, :key, :emit_events])
    |> validate_required([:name, :kind, :definition])
    |> validate_length(:name, min: 1, max: 200)
    |> validate_length(:description, max: 1000)
    |> validate_key()
  end

  # a built-in (`$`) cohort keeps its key; a user key never starts with `$`
  defp validate_key(cs) do
    case {cs.data.key, fetch_change(cs, :key)} do
      {"$" <> _, {:ok, _}} ->
        add_error(cs, :key, "is fixed for a built-in cohort")

      {_, {:ok, k}} when is_binary(k) ->
        cs
        |> validate_format(:key, ~r/^[A-Za-z0-9][A-Za-z0-9_.\-]{0,99}$/,
          message: "is 1..100 letters, digits, _ . or -, not starting with $"
        )
        |> unique_constraint(:key, name: :cohorts_project_key_index)

      _ ->
        cs
    end
  end
end

defmodule Ket.Cohorts.State do
  @moduledoc """
  The materialization of a cohort in one environment (`cohort_materializations`): `version` and `size` of the
  members readers see, `materialized_at` of that version, `attempted_at`/`last_error` of the latest run.
  """
  use Ecto.Schema

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]

  schema "cohort_materializations" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :cohort_id, Ket.ID.Type, prefix: "coh", primary_key: true
    field :version, :integer
    field :size, :integer
    field :materialized_at, :utc_datetime_usec
    field :attempted_at, :utc_datetime_usec
    field :last_error, :string
  end
end

defmodule Ket.Cohorts.SizePoint do
  @moduledoc "One successful materialization of a cohort in an env (`cohort_size_history`): its size over time."
  use Ecto.Schema

  @primary_key false
  @type t :: %__MODULE__{}

  schema "cohort_size_history" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :cohort_id, Ket.ID.Type, prefix: "coh", primary_key: true
    field :version, :integer, primary_key: true
    field :size, :integer
    field :materialized_at, :utc_datetime_usec
  end
end
