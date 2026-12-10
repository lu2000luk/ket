defmodule Ket.AlertRules.Krm do
  @moduledoc """
  The KRM metrics of ops alert rules (26 §14, #556), evaluated by the #232 engine like every other threshold metric:

    * `krm.metric`: any KRM series (filter `metric`, required) read through `Ket.Krm.Read` (raw points, stitched to
      rollups past raw retention) and aggregated over the window per series: `avg`, `min`, `max`, `p95` (nearest
      rank), `last`, `sum`, `increase` and `rate` (counters, reset-aware, per second); series of a group fold with
      `sum` for sum/increase/rate, `min` for min, the mean for avg and `max` otherwise;
    * `krm.offline`: monitors whose state is `offline` (app DB, no analytics query);
    * `krm.check`: health checks whose last `krm.check.up` in the window is 0 (`count`, or `ratio` of the checks);
    * `krm.buffer`: the agent's buffer stats of reachable monitors, filter `measure`: `dropping` (1 while batches
      drop, default), `oldest_age_s` or `bytes`;
    * `krm.config`: monitors whose agent rejected the pushed config version.

  Filters `monitor` (name glob) and `profile` (a profile name glob the monitor uses) pick monitors; every other key
  matches a label: a series label for `krm.metric` and `krm.check` (static monitor labels are on every series),
  a monitor label otherwise. `group_by` takes `monitor` and any label. Disabled monitors never count.

  One outage pages once: a `krm.metric` group without data reads as no data only while its monitor is reachable
  (the metric stopped; `no_data` defaults to `alert` for this metric); while it is offline, disabled or pending the
  group keeps its state (`no_data_keep?/1`) and `krm.offline` covers it. `krm.check` and `krm.buffer` only read
  reachable monitors for the same reason. A series seen in the window before the rule's window but not in it is a
  group without data.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.AlertRules.{Metrics, Rule}
  alias Ket.Krm.{Ingest, Monitor, Profile, Read, Rollup}
  alias Ket.Repo

  @live ~w(online degraded)
  @reserved ~w(metric monitor profile measure)
  @label ~r/\A[A-Za-z_][A-Za-z0-9_.\-]{0,99}\z/
  @measures ~w(dropping oldest_age_s bytes)
  @metric_aggs ~w(avg min max p95 last sum increase rate)

  @catalog [
    %{
      key: "krm.metric",
      title: "Node metric",
      unit: "",
      aggregations: @metric_aggs,
      default: "avg",
      filters: ["metric", "monitor", "profile"],
      group_by: ["monitor"],
      description: "Any metric your nodes send"
    },
    %{
      key: "krm.offline",
      title: "Monitor offline",
      unit: "count",
      aggregations: ["count"],
      default: "count",
      filters: ["monitor", "profile"],
      group_by: ["monitor"],
      zero: true,
      description: "Resource monitors that stopped reporting"
    },
    %{
      key: "krm.check",
      title: "Health check down",
      unit: "count",
      aggregations: ["count", "ratio"],
      default: "count",
      filters: ["check", "kind", "monitor", "profile"],
      group_by: ["check", "kind", "monitor"],
      zero: true,
      description:
        "Health checks run from the nodes that are down: how many, or their share (0..1)"
    },
    %{
      key: "krm.buffer",
      title: "Monitor buffer",
      unit: "",
      aggregations: ["max", "sum"],
      default: "max",
      filters: ["measure", "monitor", "profile"],
      group_by: ["monitor"],
      description: "Data your nodes could not send yet"
    },
    %{
      key: "krm.config",
      title: "Config rejected",
      unit: "count",
      aggregations: ["count"],
      default: "count",
      filters: ["monitor", "profile"],
      group_by: ["monitor"],
      zero: true,
      description: "Monitors whose agent rejected the pushed config version"
    }
  ]

  @doc "The KRM entries of the alert metric catalog (`any_label`: filters and group_by also take any label)."
  @spec catalog() :: [map()]
  def catalog do
    for m <- @catalog,
        do:
          m
          |> Map.drop([:zero])
          |> Map.merge(%{kind: "threshold", source: "krm", scope: "env", any_label: true})
  end

  @doc "True for a KRM metric key."
  @spec metric?(String.t() | nil) :: boolean()
  def metric?(key), do: Enum.any?(@catalog, &(&1.key == key))

  @doc "True when a missing group of `key` reads as 0."
  @spec zero?(String.t()) :: boolean()
  def zero?(key), do: Enum.any?(@catalog, &(&1.key == key and &1[:zero]))

  @doc "The KRM checks of a rule: filters and group-by keys, the required `metric`, a known `measure`."
  @spec validate(map(), map()) :: :ok | {:error, String.t()}
  def validate(m, rule) do
    filters = rule.filters || %{}
    group = rule.group_by || []

    Enum.find_value(checks(m.key, filters, group), :ok, fn {bad?, msg} ->
      if bad?, do: {:error, msg}
    end)
  end

  defp checks(key, filters, group) do
    metric = filters["metric"]

    [
      {not Enum.all?(Map.keys(filters) ++ group, &label?/1),
       "filter and group_by keys are monitor, profile or a label (letters, digits, _ . -)"},
      {map_size(filters) > 8 or length(group) > 5, "at most 8 filters and 5 group_by keys"},
      {Enum.any?(group, &(&1 in ~w(metric profile measure))),
       "group_by takes monitor or a label"},
      {key == "krm.metric" and not is_binary(metric),
       "krm.metric needs filter metric (the KRM metric name)"},
      {key == "krm.metric" and is_binary(metric) and String.contains?(metric, "*"),
       "filter metric names one metric (no *)"},
      {key == "krm.buffer" and (filters["measure"] || "dropping") not in @measures,
       "measure is one of #{Enum.join(@measures, ", ")}"},
      {key != "krm.buffer" and Map.has_key?(filters, "measure"),
       "measure only filters krm.buffer"}
    ]
  end

  defp label?(k), do: is_binary(k) and Regex.match?(@label, k)

  # --- values -------------------------------------------------------------------------------------------------------

  @doc """
  The rule's value per group at `now`: `{:ok, [{labels, value}]}`; for `krm.metric` a group whose series only
  have points before the window has value nil (no data). `opts`: `conn`, `database` (analytics).
  """
  @spec values(Rule.t(), [map()], DateTime.t(), keyword()) ::
          {:ok, [{map(), float() | nil}]} | {:error, term()}
  def values(%Rule{} = rule, envs, now, opts) do
    monitors = monitors(envs, rule.filters || %{}, rule.metric)

    case rule.metric do
      "krm.metric" -> series_values(rule, envs, monitors, now, opts)
      "krm.check" -> series_values(rule, envs, monitors, now, opts)
      key -> {:ok, state_rows(key, rule, monitors)}
    end
  end

  @doc """
  For `krm.metric`: a function telling whether a group without data keeps its state because its monitor (or, for a
  group without `monitor`, every matched monitor of its env) is not reachable. Other metrics never keep.
  """
  @spec no_data_keep(Rule.t(), [map()]) :: (map() -> boolean())
  def no_data_keep(%Rule{metric: "krm.metric"} = rule, envs) do
    ms = monitors(envs, rule.filters || %{}, rule.metric)
    by_name = Map.new(ms, &{{&1.env_id, &1.name}, &1.state})
    live_envs = ms |> Enum.filter(&(&1.state in @live)) |> MapSet.new(& &1.env_id)
    single = if length(envs) == 1, do: hd(envs).id

    fn labels ->
      env = labels["env"] || single

      case labels["monitor"] do
        nil when env == nil -> MapSet.size(live_envs) == 0
        nil -> not MapSet.member?(live_envs, env)
        name when env == nil -> not Enum.any?(ms, &(&1.name == name and &1.state in @live))
        name -> Map.get(by_name, {env, name}) not in @live
      end
    end
  end

  def no_data_keep(_rule, _envs), do: fn _labels -> false end

  # the enabled monitors of `envs` the monitor and profile filters (and, for state metrics, the label filters) pick
  defp monitors(envs, filters, metric) do
    env_ids = Enum.map(envs, & &1.id)

    ms =
      Repo.all(
        from m in Monitor,
          where: m.env_id in ^env_ids and m.enabled and m.state != "disabled",
          select: %{
            id: m.id,
            env_id: m.env_id,
            name: m.name,
            state: m.state,
            labels: m.labels,
            profile_ids: m.profile_ids,
            buffer: m.buffer,
            buffer_bytes: m.buffer_bytes,
            config_error: m.config_error
          }
      )

    profiles = profile_names(ms, filters["profile"])
    label_filters = if series_metric?(metric), do: %{}, else: label_filters(filters)

    Enum.filter(ms, fn m ->
      glob?(filters["monitor"], m.name) and
        (profiles == :any or Enum.any?(m.profile_ids || [], &MapSet.member?(profiles, &1))) and
        labels_match?(m.labels || %{}, label_filters)
    end)
  end

  defp series_metric?(key), do: key in ["krm.metric", "krm.check"]

  defp profile_names(_ms, nil), do: :any

  defp profile_names(ms, glob) do
    env_ids = ms |> Enum.map(& &1.env_id) |> Enum.uniq()

    from(p in Profile, where: p.env_id in ^env_ids, select: {p.id, p.name})
    |> Repo.all()
    |> Enum.filter(fn {_id, name} -> glob?(glob, name) end)
    |> MapSet.new(&elem(&1, 0))
  end

  defp label_filters(filters), do: Map.drop(filters, @reserved)

  defp labels_match?(labels, filters),
    do: Enum.all?(filters, fn {k, v} -> glob?(v, to_string(labels[k] || "")) end)

  defp glob?(nil, _value), do: true
  defp glob?(glob, value), do: Regex.match?(Metrics.glob_regex(glob), value)

  # -- state metrics (app DB)

  defp state_rows(key, rule, monitors) do
    filters = rule.filters || %{}

    for m <- monitors, v = state_value(key, m, filters), v != nil do
      {labels(rule, m, m.labels || %{}), v}
    end
    |> fold(rule.aggregation || "count")
  end

  defp state_value("krm.offline", %{state: "offline"}, _f), do: 1.0
  defp state_value("krm.offline", %{state: s}, _f) when s in @live, do: 0.0
  defp state_value("krm.config", %{state: "pending"}, _f), do: nil
  defp state_value("krm.config", %{config_error: e}, _f) when e in [nil, ""], do: 0.0
  defp state_value("krm.config", _m, _f), do: 1.0

  defp state_value("krm.buffer", %{state: s} = m, f) when s in @live do
    buffer = m.buffer || %{}

    case f["measure"] || "dropping" do
      "dropping" -> if buffer["dropping"] == true, do: 1.0, else: 0.0
      "oldest_age_s" -> num(buffer["oldest_age_s"])
      "bytes" -> num(m.buffer_bytes || buffer["bytes"])
    end
  end

  defp state_value(_key, _m, _f), do: nil

  # -- series metrics (analytics through Ket.Krm.Read)

  defp series_values(rule, envs, monitors, now, opts) do
    w = rule.window_s
    to = DateTime.to_unix(now, :millisecond)
    # krm.metric also reads the window before, to tell a stopped series from one that never was
    from = if rule.metric == "krm.metric", do: to - 2 * w * 1000, else: to - w * 1000
    by_id = Map.new(monitors, &{&1.id, &1})
    env_ids = monitors |> Enum.map(& &1.env_id) |> MapSet.new()

    # only environments with a matched monitor are read
    envs
    |> Enum.filter(&MapSet.member?(env_ids, &1.id))
    |> Enum.reduce_while({:ok, []}, fn env, {:ok, acc} ->
      ids = for m <- monitors, m.env_id == env.id, do: m.id

      case read(rule, {env.id, ids}, {from, to}, opts) do
        {:ok, series} -> {:cont, {:ok, acc ++ series_rows(rule, series, by_id, to)}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, fold(rows, rule.aggregation)}
      e -> e
    end
  end

  defp read(rule, {env_id, monitor_ids}, {from, to}, opts) do
    {metric, agg} =
      case rule.metric do
        "krm.check" -> {"krm.check.up", "last"}
        _ -> {rule.filters["metric"], read_agg(rule.aggregation)}
      end

    # about 60 buckets per window: raw below 60 s, rollups for long windows (exact for min, max and increase)
    step = max(1, ceil(rule.window_s / 60))

    # only the matched monitors and the exact label filters are read (Read takes them from #554 on); globs stay in
    # series_rows/4
    q = %{
      metric: metric,
      from: from,
      to: to,
      step: step,
      agg: agg,
      now: to,
      monitor_ids: if(length(monitor_ids) <= 500, do: monitor_ids),
      labels: exact_labels(rule)
    }

    case Read.query(env_id, q, opts) do
      {:ok, %{series: series}} -> {:ok, Enum.map(series, &Map.put(&1, :step_ms, step * 1000))}
      e -> e
    end
  end

  defp exact_labels(%Rule{filters: f}) do
    f =
      for {k, v} <- label_filters(f || %{}),
          is_binary(v),
          not String.contains?(v, "*"),
          into: %{},
          do: {k, v}

    if map_size(f) in 1..20, do: f
  end

  defp read_agg(agg) when agg in ~w(increase rate), do: "increase"
  defp read_agg(agg), do: agg || "avg"

  defp series_rows(rule, series, by_id, to) do
    start = to - rule.window_s * 1000
    filters = label_filters(rule.filters || %{})

    for s <- series,
        m = by_id[s.monitor_id],
        m != nil,
        rule.metric != "krm.check" or m.state in @live,
        labels_match?(s.labels, filters) do
      # a bucket counts when it reaches into the window
      {now_pts, before} =
        s.points
        |> Enum.reject(fn [_ts, v] -> is_nil(v) end)
        |> Enum.split_with(fn [ts, _v] -> ts + s.step_ms > start end)

      {labels(rule, m, s.labels),
       series_value(rule, Enum.map(now_pts, &num(List.last(&1))), before)}
    end
    |> Enum.reject(fn {_l, v} -> v == :none end)
  end

  defp series_value(%Rule{metric: "krm.check"}, [], _before), do: :none
  defp series_value(%Rule{metric: "krm.check"}, vs, _before), do: {:check, List.last(vs) < 1}
  defp series_value(_rule, [], []), do: :none
  defp series_value(_rule, [], _before), do: nil

  defp series_value(rule, vs, _before) do
    case rule.aggregation do
      "min" -> Enum.min(vs)
      "max" -> Enum.max(vs)
      "sum" -> Enum.sum(vs)
      "increase" -> Enum.sum(vs)
      "rate" -> Enum.sum(vs) / rule.window_s
      "last" -> List.last(vs)
      "p95" -> Rollup.nearest(vs, 0.95)
      _ -> Enum.sum(vs) / length(vs)
    end
  end

  # -- groups

  defp labels(rule, monitor, labels) do
    base = if Metrics.by_env?(rule), do: %{"env" => monitor.env_id}, else: %{}

    Enum.reduce(rule.group_by || [], base, fn
      "monitor", acc -> Map.put(acc, "monitor", monitor.name)
      k, acc -> Map.put(acc, k, to_string(labels[k] || ""))
    end)
  end

  # series and monitors of one group fold into its value; a group of only nil (stale) members stays nil
  defp fold(rows, agg) do
    rows
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {labels, vs} -> {labels, fold_values(agg, Enum.reject(vs, &is_nil/1))} end)
  end

  defp fold_values(_agg, []), do: nil

  defp fold_values(agg, [{:check, _} | _] = vs) do
    down = Enum.count(vs, &(&1 == {:check, true}))
    if agg == "ratio", do: down / length(vs), else: down * 1.0
  end

  defp fold_values(agg, vs) when agg in ~w(count sum increase rate), do: Enum.sum(vs) * 1.0
  defp fold_values("min", vs), do: Enum.min(vs) * 1.0
  defp fold_values("avg", vs), do: Enum.sum(vs) / length(vs)
  defp fold_values(_agg, vs), do: Enum.max(vs) * 1.0

  defp num(v) when is_number(v), do: v * 1.0
  defp num(_v), do: nil

  # --- pickers ------------------------------------------------------------------------------------------------------

  @doc """
  The KRM metric names of `envs` (from `krm_series`), and with `metric` its label keys with up to 50 values each
  plus the monitor names: `{:ok, %{metrics, labels}}`. `opts`: `conn`, `database`.
  """
  @spec catalog([map()], String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def catalog(envs, metric, opts) do
    env_ids = Enum.map(envs, & &1.id)

    with {:ok, names} <- Read.series_catalog(env_ids, nil, opts),
         {:ok, label_sets} <- labels_of(env_ids, metric, opts) do
      monitors =
        Repo.all(
          from m in Monitor,
            where: m.env_id in ^env_ids and m.enabled,
            order_by: m.name,
            distinct: true,
            select: m.name,
            limit: 200
        )

      labels =
        label_sets
        |> Enum.flat_map(&Map.to_list/1)
        |> Enum.group_by(&elem(&1, 0), &to_string(elem(&1, 1)))
        |> Enum.map(fn {k, vs} ->
          %{key: k, values: vs |> Enum.uniq() |> Enum.sort() |> Enum.take(50)}
        end)
        |> Enum.sort_by(& &1.key)

      {:ok,
       %{
         metrics: names -- [Ingest.gap_metric()],
         labels: [%{key: "monitor", values: monitors} | labels]
       }}
    end
  end

  defp labels_of(_env_ids, nil, _opts), do: {:ok, []}
  defp labels_of(env_ids, metric, opts), do: Read.series_catalog(env_ids, metric, opts)
end
