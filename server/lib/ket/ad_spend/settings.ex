defmodule Ket.AdSpend.Settings do
  @moduledoc """
  The env setting `ad_spend` (`ad_spend_settings`, 22 §10.7, R-41b): `source_aliases` (`%{platform => [utm_source]}`,
  nil = the defaults of `Ket.AdSpend.Mapping.default_aliases/0`; lowercased, ≤ 50 per platform, a value belongs to
  one platform), `goals` (the default goals of `ad_spend.report`, `Ket.AdSpend.Goals`), `kpis` (the KPI strip, 1-6
  metric ids, nil = the default), `match_coverage_target` (percent of spend mapped, default 80),
  `filter_test_accounts` and `test_account_filters` (insight filters that define the env's test accounts; the
  report leaves out their conversions and touchpoints).

  As built (#423): Ket has no env-wide test-account definition yet, so the filters live here.
  """
  use Ket.ID.Schema, prefix: "cfg"

  alias Ket.AdSpend.{Goals, Mapping}

  @type t :: %__MODULE__{}

  @max_aliases 50
  @value ~r/\A[a-z0-9][a-z0-9._\-]{0,79}\z/
  @platform ~r/\A[a-z0-9][a-z0-9_\-]{0,39}\z/
  @fixed_kpis ~w(spend revenue roas cost_per_customer reported_conversions reported_value reported_roas
    reported_cost_per_conversion impressions clicks)

  schema "ad_spend_settings" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :source_aliases, Ket.Types.JSON
    field :goals, Ket.Types.JSON, default: []
    field :kpis, Ket.Types.JSON
    field :match_coverage_target, :integer, default: 80
    field :filter_test_accounts, :boolean, default: true
    field :test_account_filters, Ket.Types.JSON, default: []
    timestamps()
  end

  @doc "The KPI ids that need no goal (`conversions:<goal>` and `cost_per_conversion:<goal>` name a goal)."
  def fixed_kpis, do: @fixed_kpis

  @doc "The source aliases in effect."
  def aliases(%__MODULE__{source_aliases: nil}), do: Mapping.default_aliases()
  def aliases(%__MODULE__{source_aliases: a}), do: a

  @doc "The KPI strip in effect: the stored one, else spend, the first goal's conversions and cost, revenue, ROAS."
  def kpis(%__MODULE__{kpis: k}) when is_list(k) and k != [], do: k

  def kpis(%__MODULE__{goals: goals}) do
    first =
      case goals do
        [%{"key" => k} | _] -> ["conversions:#{k}", "cost_per_conversion:#{k}"]
        _ -> []
      end

    ["spend"] ++ first ++ ["revenue", "roas"]
  end

  @doc false
  def changeset(s, attrs) do
    s
    |> cast(attrs, [
      :source_aliases,
      :goals,
      :kpis,
      :match_coverage_target,
      :filter_test_accounts,
      :test_account_filters
    ])
    |> update_change(:source_aliases, &lower/1)
    |> validate_change(:source_aliases, &check_aliases/2)
    |> validate_change(:goals, fn :goals, g ->
      case Goals.cast(g, allow_saved: false) do
        {:ok, _} -> []
        {:error, msg} -> [goals: msg]
      end
    end)
    |> update_change(:goals, fn g ->
      case Goals.cast(g, allow_saved: false) do
        {:ok, goals} -> Enum.map(goals, &Goals.dump/1)
        _ -> g
      end
    end)
    |> validate_number(:match_coverage_target,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 100
    )
    |> validate_change(:test_account_filters, fn :test_account_filters, f ->
      if is_list(f) and length(f) <= 20 and Enum.all?(f, &is_map/1),
        do: [],
        else: [test_account_filters: "must be a list of at most 20 insight filters"]
    end)
    |> validate_kpis()
    |> unique_constraint(:env_id)
  end

  defp lower(a) when is_map(a),
    do:
      Map.new(a, fn
        {p, vals} when is_list(vals) ->
          {to_string(p),
           vals
           |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.downcase()))
           |> Enum.uniq()}

        {p, v} ->
          {to_string(p), v}
      end)

  defp lower(a), do: a

  defp check_aliases(:source_aliases, a) when is_map(a) do
    owners =
      for {p, vals} <- a, is_list(vals), v <- vals, reduce: %{} do
        acc -> Map.update(acc, v, [p], &[p | &1])
      end

    cond do
      Enum.any?(a, fn {p, vals} -> not (p =~ @platform and is_list(vals)) end) ->
        [
          source_aliases:
            "maps a platform label (such as google_ads) to a list of utm_source values"
        ]

      Enum.any?(a, fn {_, vals} -> length(vals) > @max_aliases end) ->
        [source_aliases: "at most #{@max_aliases} values per platform"]

      Enum.any?(a, fn {_, vals} -> Enum.any?(vals, &(not (&1 =~ @value))) end) ->
        [source_aliases: "values are utm_source values: a-z, 0-9, . _ - (at most 80)"]

      dup = Enum.find(owners, fn {_, ps} -> length(ps) > 1 end) ->
        {v, ps} = dup

        [
          source_aliases:
            "#{v} is listed for #{Enum.join(Enum.sort(ps), " and ")}; a value belongs to one platform"
        ]

      true ->
        []
    end
  end

  defp check_aliases(:source_aliases, _), do: [source_aliases: "must be an object"]

  defp validate_kpis(cs) do
    goals = cs |> get_field(:goals) |> List.wrap() |> Enum.map(&(&1["key"] || &1[:key]))

    validate_change(cs, :kpis, fn :kpis, k ->
      ok? =
        is_list(k) and length(k) in 1..6 and length(Enum.uniq(k)) == length(k) and
          Enum.all?(k, &kpi?(&1, goals))

      if ok?,
        do: [],
        else: [
          kpis:
            "1 to 6 distinct metrics from #{Enum.join(@fixed_kpis, ", ")}, conversions:<goal> and " <>
              "cost_per_conversion:<goal> of a default goal"
        ]
    end)
  end

  defp kpi?(k, _goals) when k in @fixed_kpis, do: true
  defp kpi?("conversions:" <> g, goals), do: g in goals
  defp kpi?("cost_per_conversion:" <> g, goals), do: g in goals
  defp kpi?(_, _), do: false
end
