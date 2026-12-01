defmodule Ket.Experiments.Metric do
  @moduledoc "An experiment metric of a project (`metrics`, 05 §2.2); `definition` is checked by `Ket.Experiments.Definition`."
  use Ket.ID.Schema, prefix: "met"

  @type t :: %__MODULE__{}

  schema "metrics" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :key, :string
    field :name, :string
    field :description, :string
    field :kind, Ecto.Enum, values: [:conversion, :mean, :ratio, :funnel, :quantile]
    field :definition, Ket.Types.JSON
    field :direction, Ecto.Enum, values: [:increase, :decrease], default: :increase
    field :winsorize_pct, :float
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc false
  def changeset(m, attrs) do
    m
    |> cast(attrs, [:key, :name, :description, :kind, :definition, :direction, :winsorize_pct])
    |> validate_required([:key, :name, :kind, :definition])
    |> validate_format(:key, ~r/\A[a-z0-9][a-z0-9_\-]{0,63}\z/,
      message: "must be 1..64 of a-z, 0-9, _ and -, starting with a letter or digit"
    )
    |> validate_length(:name, min: 1, max: 200)
    |> validate_length(:description, max: 2000)
    |> validate_number(:winsorize_pct, greater_than: 0.5, less_than: 1)
    |> unique_constraint(:key, name: :metrics_project_id_key_index)
  end
end

defmodule Ket.Experiments.Layer do
  @moduledoc """
  A layer (mutually exclusive experiments) or holdout of an environment (`layers`, 05 §2.2, §8.1). Each experiment
  in a layer claims a disjoint `[start, end)` of the layer's bucket (0..100 000); a holdout keeps `holdout_pct`
  (0..100 000) of the env's units out of every experiment that does not opt out.
  """
  use Ket.ID.Schema, prefix: "lyr"

  @type t :: %__MODULE__{}

  schema "layers" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key, :string
    field :name, :string
    field :kind, Ecto.Enum, values: [:layer, :holdout]
    field :salt, :string
    field :holdout_pct, :integer
    timestamps()
  end

  @doc false
  def changeset(l, attrs) do
    l
    |> cast(attrs, [:key, :name, :kind, :holdout_pct])
    |> validate_required([:key, :kind])
    |> validate_format(:key, ~r/\A[a-z0-9][a-z0-9_\-]{0,63}\z/,
      message: "must be 1..64 of a-z, 0-9, _ and -, starting with a letter or digit"
    )
    |> validate_length(:name, max: 200)
    |> validate_number(:holdout_pct, greater_than_or_equal_to: 0, less_than_or_equal_to: 100_000)
    |> holdout_pct()
    |> unique_constraint(:key, name: :layers_project_id_env_id_key_index)
  end

  defp holdout_pct(cs) do
    case {get_field(cs, :kind), get_field(cs, :holdout_pct)} do
      {:holdout, nil} ->
        add_error(cs, :holdout_pct, "a holdout needs holdout_pct")

      {:layer, pct} when pct != nil ->
        add_error(cs, :holdout_pct, "only holdouts have holdout_pct")

      _ ->
        cs
    end
  end
end

defmodule Ket.Experiments.Experiment do
  @moduledoc """
  An experiment of an environment (`experiments`, 05 §2.2, §8.1): bound to one rule of a flag, analyzed with
  `analysis` (`Ket.Experiments.Stats.settings/1`). `gate` is the KIR condition the flag payload prepends to the
  bound rule while running (layer range, holdout exclusion); `frozen` the rule's `expr`/`rollout`/`split` at start.
  A policy's experiment (`policy_id` set, `Ket.Experiments.run_policy_experiment/2`) binds no rule: `frozen.split`
  holds its arms `holdout`, `explore` and `policy` with the policy's shares.
  """
  use Ket.ID.Schema, prefix: "exp"

  @type t :: %__MODULE__{}

  @statuses [:draft, :running, :stopped, :concluded, :archived]

  schema "experiments" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key, :string
    field :name, :string
    field :hypothesis, :string
    field :flag_id, Ket.ID.Type, prefix: "flg"
    field :rule_id, :string
    field :layer_id, Ket.ID.Type, prefix: "lyr"
    field :layer_range, Ket.Types.JSON
    field :holdout_opt_out, :boolean, default: false
    field :unit, :string, default: "user"
    field :control_variant, :string
    field :primary_metric_id, Ket.ID.Type, prefix: "met"
    field :secondary_metric_ids, Ket.Types.JSON, default: []
    field :guardrail_metric_ids, Ket.Types.JSON, default: []
    field :analysis, Ket.Types.JSON
    field :stop_on_guardrail, :boolean, default: false
    field :status, Ecto.Enum, values: @statuses, default: :draft
    field :gate, Ket.Types.JSON
    field :frozen, Ket.Types.JSON
    field :started_at, :utc_datetime_usec
    field :stopped_at, :utc_datetime_usec
    field :stop_reason, :string
    field :analyzed_at, :utc_datetime_usec
    field :decision, Ket.Types.JSON

    # set on the experiment a behavior policy runs (05 §8.6.5): arms by the policy's bucket, no bound rule
    field :policy_id, Ket.ID.Type, prefix: "pol"
    field :icon, Ket.Types.Icon
    timestamps()
  end

  @editable [
    :name,
    :hypothesis,
    :rule_id,
    :layer_id,
    :layer_range,
    :holdout_opt_out,
    :control_variant,
    :primary_metric_id,
    :secondary_metric_ids,
    :guardrail_metric_ids,
    :analysis,
    :stop_on_guardrail
  ]

  @doc false
  def editable, do: @editable

  @doc false
  def changeset(e, attrs) do
    e
    |> cast(attrs, [:key, :flag_id | @editable])
    |> validate_required([:key, :name, :flag_id, :rule_id, :control_variant, :primary_metric_id])
    |> validate_format(:key, ~r/\A[a-z0-9][a-z0-9_\-]{0,63}\z/,
      message: "must be 1..64 of a-z, 0-9, _ and -, starting with a letter or digit"
    )
    |> validate_length(:name, min: 1, max: 200)
    |> validate_length(:hypothesis, max: 4000)
    |> unique_constraint(:key, name: :experiments_project_id_env_id_key_index)
  end
end

defmodule Ket.Experiments.Result do
  @moduledoc "One cached analysis of an experiment (`experiment_results`, 05 §2.2): the §8.4 result shape."
  use Ecto.Schema

  @primary_key false
  @type t :: %__MODULE__{}

  schema "experiment_results" do
    field :experiment_id, Ket.ID.Type, prefix: "exp", primary_key: true
    field :computed_at, :utc_datetime_usec, primary_key: true
    field :window_end, :utc_datetime_usec
    field :result, Ket.Types.JSON
  end
end
