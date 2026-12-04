defmodule Ket.AlertRules.Rule do
  @moduledoc """
  An ops alert rule (`alert_rules`, `alr_`, 12 §4.2): `project_id` nil = an org rule (the instance rules of
  `/admin/alerts`), `env_id` nil = a project rule (evaluated in each of the project's environments), else an env
  rule. `kind` is `threshold` (a metric of `Ket.AlertRules.Metrics` compared with `op threshold` over `window_s`)
  or `event` (fires once per internal event of type `metric`). `routes` are `[{integration, min_severity?,
  notify_resolved?, quiet_hours?}]`; empty = the scope's default routes (`Ket.AlertRules.Settings`).
  """
  use Ket.ID.Schema, prefix: "alr"

  @type t :: %__MODULE__{}

  @severities ~w(critical error warning info)
  @ops ~w(> >= < <= == !=)

  schema "alert_rules" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :kind, Ecto.Enum, values: [:threshold, :event], default: :threshold
    field :metric, :string
    field :filters, Ket.Types.JSON, default: %{}
    field :aggregation, :string
    field :op, :string
    field :threshold, :float
    field :window_s, :integer, default: 300
    field :for_s, :integer, default: 0
    field :resolve_after, :integer, default: 2
    field :no_data, Ecto.Enum, values: [:keep, :ok, :alert], default: :keep
    field :group_by, Ket.Types.JSON, default: []
    field :severity, :string, default: "warning"
    field :routes, Ket.Types.JSON, default: []
    field :repeat_interval_s, :integer, default: 14_400
    field :muted_until, :utc_datetime_usec
    field :enabled, :boolean, default: true
    field :seeded, :boolean, default: false
    field :created_by, :string
    timestamps()
  end

  @doc "Severities, most severe first."
  def severities, do: @severities

  @doc "Comparison operators."
  def ops, do: @ops

  @doc "Severity rank: critical 3 … info 0."
  @spec rank(String.t() | atom()) :: integer()
  def rank(s), do: 3 - (Enum.find_index(@severities, &(&1 == to_string(s))) || 3)

  @fields ~w(name kind metric filters aggregation op threshold window_s for_s resolve_after no_data group_by
             severity routes repeat_interval_s muted_until enabled)a

  @doc "Casts and validates `attrs` (the metric-specific checks are `Ket.AlertRules.Metrics.validate/1`)."
  def changeset(rule, attrs) do
    rule
    |> cast(attrs, @fields)
    |> validate_required([:name, :kind, :metric])
    |> validate_length(:name, min: 1, max: 200)
    |> validate_inclusion(:op, @ops)
    |> validate_inclusion(:severity, @severities)
    |> validate_number(:window_s, greater_than_or_equal_to: 60, less_than_or_equal_to: 86_400)
    |> validate_number(:for_s, greater_than_or_equal_to: 0, less_than_or_equal_to: 86_400)
    |> validate_number(:resolve_after, greater_than_or_equal_to: 1, less_than_or_equal_to: 60)
    |> validate_number(:repeat_interval_s,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 604_800
    )
    |> validate_change(:repeat_interval_s, fn _, v ->
      if v == 0 or v >= 300, do: [], else: [repeat_interval_s: "is 0 (never) or at least 300"]
    end)
  end

  @doc "Where the rule lives: `:org`, `:project` or `:environment`."
  def level(%__MODULE__{project_id: nil}), do: :org
  def level(%__MODULE__{env_id: nil}), do: :project
  def level(%__MODULE__{}), do: :environment
end
