defmodule Ket.AI.Budget do
  @moduledoc """
  An AI budget (`ai_budgets`, `bdg_`, 04 §10.2): a cost and/or token limit per calendar window (`period`, any
  `Ket.AI.Window` unit, 01 §4.9) on one scope of an environment.

    * `scope` `env` (`scope_id` NULL), `key` (a `key_` id; NULL = each key on its own), `user` (an app user id or
      `usr_` id; NULL = each user on its own), `alias` (the alias slug or `mdl_` id), `cohort` (a `coh_` id: each
      member user on their own).
    * `action` `block` (402 `budget_exceeded`), `notify` (only alerts) or `downgrade:<model>` (the request is routed
      to `<model>`, an alias or `<provider>/<model>` name, instead).
    * `mode` `soft` (the check reads the counters) or `strict` (each request reserves its worst-case cost on this
      node's share of what is left).
    * `alert_thresholds`: percentages (1..1000) that send `ai.budget.threshold` once per window when crossed.
  """
  use Ket.ID.Schema, prefix: "bdg"

  @type t :: %__MODULE__{}

  @scopes [:env, :key, :user, :alias, :cohort]
  @units [:minute, :hour, :day, :week, :month, :year]

  schema "ai_budgets" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :scope, Ecto.Enum, values: @scopes
    field :scope_id, :string
    field :period, Ecto.Enum, values: @units
    field :limit_cost_micros, :integer
    field :limit_tokens, :integer
    field :action, :string, default: "block"
    field :mode, Ecto.Enum, values: [:soft, :strict], default: :soft
    field :alert_thresholds, Ket.Types.JSON, default: [50, 80, 100]
    field :enabled, :boolean, default: true
    timestamps()
  end

  @doc false
  def changeset(b, attrs) do
    b
    |> cast(attrs, [
      :name,
      :scope,
      :scope_id,
      :period,
      :limit_cost_micros,
      :limit_tokens,
      :action,
      :mode,
      :alert_thresholds,
      :enabled
    ])
    |> validate_required([:name, :scope, :period, :action])
    |> validate_length(:name, min: 1, max: 120)
    |> validate_number(:limit_cost_micros, greater_than: 0)
    |> validate_number(:limit_tokens, greater_than: 0)
    |> validate_limits()
    |> validate_scope_id()
    |> validate_action()
    |> validate_thresholds()
  end

  defp validate_limits(cs) do
    if is_nil(get_field(cs, :limit_cost_micros)) and is_nil(get_field(cs, :limit_tokens)),
      do: add_error(cs, :limit_cost_micros, "set limit_cost_micros, limit_tokens or both"),
      else: cs
  end

  defp validate_scope_id(cs) do
    case {get_field(cs, :scope), get_field(cs, :scope_id)} do
      {:env, nil} -> cs
      {:env, _} -> add_error(cs, :scope_id, "must be empty for scope env")
      {s, nil} when s in [:alias, :cohort] -> add_error(cs, :scope_id, "is required for #{s}")
      {_, nil} -> cs
      {:key, id} -> prefixed(cs, id, "key")
      {:cohort, id} -> prefixed(cs, id, "coh")
      {_, id} -> printable(cs, id)
    end
  end

  defp prefixed(cs, id, prefix) do
    case Ket.ID.decode(id, prefix) do
      {:ok, _} -> cs
      _ -> add_error(cs, :scope_id, "must be a #{prefix}_ id")
    end
  end

  defp printable(cs, id) do
    if byte_size(id) in 1..200 and String.valid?(id) and
         not String.match?(id, ~r/[\x00-\x1f\x7f]/),
       do: cs,
       else: add_error(cs, :scope_id, "must be printable text of 1 to 200 bytes")
  end

  defp validate_action(cs) do
    case get_field(cs, :action) do
      a when a in ["block", "notify", nil] -> cs
      "downgrade:" <> model when byte_size(model) in 1..256 -> cs
      _ -> add_error(cs, :action, "must be block, notify or downgrade:<model>")
    end
  end

  defp validate_thresholds(cs) do
    case get_field(cs, :alert_thresholds) do
      l when is_list(l) and length(l) <= 10 ->
        if Enum.all?(l, &(is_integer(&1) and &1 in 1..1000)),
          do: put_change(cs, :alert_thresholds, l |> Enum.uniq() |> Enum.sort()),
          else: add_error(cs, :alert_thresholds, "must be whole percentages from 1 to 1000")

      _ ->
        add_error(cs, :alert_thresholds, "must be a list of at most 10 percentages")
    end
  end

  @doc "The parsed action: `:block`, `:notify` or `{:downgrade, model}`."
  @spec action(String.t()) :: :block | :notify | {:downgrade, String.t()}
  def action("downgrade:" <> model), do: {:downgrade, model}
  def action("notify"), do: :notify
  def action(_), do: :block
end
