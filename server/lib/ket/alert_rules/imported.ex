defmodule Ket.AlertRules.Imported do
  @moduledoc """
  Ops alert rules on numbers another tool keeps (12 §8, §9.3, #242): `imported_aggregates` read through
  `Ket.Integrations.Imports.Aggregates`, evaluated by the #232 engine like every threshold metric.

    * `import.cap.failed_ratio` (env): the share of Cap challenges that failed;
    * `import.value` (env): any imported metric, named by filter `metric`.

  Filters and group-by keys are the metric's dimensions (`site_key`, `country`, `monitor`) and `integration` (the
  install's name). Buckets count whole, so a window reaches back to the start of the hour (or day, for daily numbers)
  it begins in. No data is no data: the rule's `no_data` policy decides.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.AlertRules.{Metrics, Rule}
  alias Ket.Integrations.Imports.Aggregates
  alias Ket.Integrations.Integration
  alias Ket.Repo

  @groups Aggregates.groups()
  @catalog [
    %{
      key: "import.cap.failed_ratio",
      title: "Cap failed ratio",
      unit: "ratio",
      filters: @groups -- ["country", "monitor"],
      group_by: @groups -- ["country", "monitor"],
      description: "Share of Cap challenges that failed"
    },
    %{
      key: "import.value",
      title: "Imported metric",
      unit: "",
      filters: ["metric" | @groups],
      group_by: @groups,
      description:
        "An imported metric, named by filter metric: #{Enum.join(Aggregates.metrics(), ", ")}"
    }
  ]

  @doc "The entries of the alert metric catalog."
  @spec catalog() :: [map()]
  def catalog do
    for m <- @catalog,
        do:
          Map.merge(m, %{
            kind: "threshold",
            source: "imported",
            scope: "env",
            aggregations: ["last"],
            default: "last"
          })
  end

  @doc "Checks the `metric` filter of `import.value`: `:ok` or `{:error, message}`."
  @spec validate(map(), map()) :: :ok | {:error, String.t()}
  def validate(%{key: "import.value"}, filters) do
    if filters["metric"] in Aggregates.metrics(),
      do: :ok,
      else:
        {:error,
         "import.value needs filter metric: one of #{Enum.join(Aggregates.metrics(), ", ")}"}
  end

  def validate(_metric, _filters), do: :ok

  @doc "The rule's value per group at `now`: `{:ok, [{labels, value}]}`."
  @spec values(Rule.t(), [map()], DateTime.t(), keyword()) ::
          {:ok, [{map(), float()}]} | {:error, term()}
  def values(%Rule{} = rule, envs, now, _opts \\ []) do
    {metric, filters} = Map.pop(rule.filters || %{}, "metric")
    metric = if rule.metric == "import.cap.failed_ratio", do: "cap.failed_ratio", else: metric
    group_by = rule.group_by || []
    # filters take `*` globs, as every rule's do, so they are matched on the groups' labels
    keys = Enum.uniq(group_by ++ Map.keys(filters))
    names = if "integration" in keys, do: install_names(rule.org_id), else: %{}
    from = DateTime.add(now, -rule.window_s)

    Enum.reduce_while(envs, {:ok, []}, fn env, {:ok, acc} ->
      case groups(env.id, metric, {from, now}, filters, {keys, group_by}, names) do
        {:ok, rows} -> {:cont, {:ok, acc ++ env_label(rows, rule, env)}}
        error -> {:halt, error}
      end
    end)
  end

  defp groups(env_id, metric, range, filters, {keys, group_by}, names) do
    with {:ok, list} <- Aggregates.query(env_id, [metric], range, group_by: keys) do
      hits = for s <- list, l = labels(s.labels, names), matches?(l, filters), do: l

      if filters == %{},
        do: {:ok, for(s <- list, do: {labels(s.labels, names), s.value})},
        else: matched(env_id, metric, range, {hits, filters, group_by}, names)
    end
  end

  # the filtered value of a group is not the sum of ratios or averages: the matching dimension values are read again
  defp matched(_env_id, _metric, _range, {[], _filters, _group_by}, _names), do: {:ok, []}

  defp matched(env_id, metric, range, {hits, filters, group_by}, names) do
    ids = Map.new(names, fn {id, name} -> {name, id} end)

    exact =
      Map.new(filters, fn {k, _} ->
        {k,
         hits
         |> Enum.map(&if(k == "integration", do: ids[&1[k]] || &1[k], else: &1[k]))
         |> Enum.uniq()}
      end)

    with {:ok, list} <-
           Aggregates.query(env_id, [metric], range, group_by: group_by, filters: exact),
         do: {:ok, for(s <- list, do: {labels(s.labels, names), s.value})}
  end

  defp labels(%{"integration" => id} = l, names), do: %{l | "integration" => names[id] || id}
  defp labels(l, _names), do: l

  defp matches?(labels, filters),
    do: Enum.all?(filters, fn {k, v} -> Regex.match?(Metrics.glob_regex(v), labels[k] || "") end)

  defp env_label(rows, rule, env) do
    if Metrics.by_env?(rule),
      do: for({l, v} <- rows, do: {Map.put(l, "env", env.id), v}),
      else: rows
  end

  defp install_names(org_id),
    do:
      Map.new(Repo.all(from i in Integration, where: i.org_id == ^org_id, select: {i.id, i.name}))
end
