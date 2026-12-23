defmodule Ket.Obs.PromQL.Krm do
  @moduledoc """
  KRM series in the PromQL subset, the series and label endpoints and remote read (26 §15.4, #555), next to the
  `otel_metrics` source of `Ket.Obs.PromQL`.

    * **Names** follow the same OpenTelemetry → Prometheus rules (`Ket.Obs.PromQL.Compile.families/1`: a KRM
      `counter` is a monotonic sum, so `system.disk.io` in `By` is `system_disk_io_bytes_total`); they equal the
      `prometheus` names of the agent's catalog (`priv/krm/catalog.json`, a copy of `packages/krm/catalog.json`),
      whose descriptions are the metadata HELP. A name without a dot (a scraped metric, #549) stays as it is.
    * **Labels**: the series labels (static labels included) named as attribute labels (`host.name` → `host_name`),
      plus `monitor` and `instance` (the monitor's name) and `job="krm"`, so node_exporter-style dashboards filter
      the same way. Railway series (27 §8.4, #565: they carry `railway.service_id`) have `job="railway"` and
      Cloudflare series (28 §15.4, #585: they carry `cloudflare.account`) `job="cloudflare"` instead, and both keep a
      `quantile` label (`railway.http.duration`, `cloudflare.worker.cpu_time`). Matchers on `job`, `monitor` and
      `instance` are resolved here (monitors by name to `monitor_id`), the other ones compile to SQL over `labels`;
      every series is re-checked against all matchers.
    * **Resolution routing** (26 §12.3): a selector is read at the coarsest resolution whose bucket is ≤ the query
      step (raw below 60 s; instant queries and remote read raw), stitched to coarser levels where a level's
      retention (the built-in defaults) no longer covers the range (`Ket.Krm.Read.segments/4`). A rollup bucket is
      one sample at its start: the average for gauges, the last cumulative value for counters, so `rate()` and
      `increase()` work across resolutions.
    * The catalog, keys and series lists read `krm_series` (no scan of samples).

  `statement/3` builds the statements without running them (per-dialect goldens).
  """

  alias Ket.Krm.{Read, Retention}
  alias Ket.Obs.PromQL
  alias Ket.Obs.PromQL.{Compile, Num, Series}

  @levels [60, 3600, 86_400]
  @own ~w(job monitor instance)
  @jobs ~w(krm railway cloudflare)
  # the label that tells a platform's series from an agent's
  @platform_labels [{"railway.service_id", "railway"}, {"cloudflare.account", "cloudflare"}]
  @max_names 10_000
  @hour 3_600_000

  @external_resource Path.expand("../../../../priv/krm/catalog.json", __DIR__)
  @external_resource Path.expand("../../../../priv/krm/platform_catalog.json", __DIR__)
  # the agent's catalog wins for a name both list (container.*)
  @help ~w(platform_catalog.json catalog.json)
        |> Enum.flat_map(fn f ->
          __DIR__
          |> Path.join("../../../../priv/krm/" <> f)
          |> File.read!()
          |> Jason.decode!()
          |> Map.fetch!("metrics")
        end)
        |> Map.new(&{&1["name"], &1["description"]})

  @doc "The HELP of a KRM metric from the agent's catalog (`\"\"` when it is not a built-in metric)."
  @spec help(String.t()) :: String.t()
  def help(metric), do: Map.get(@help, metric, "")

  @doc "The resolution (seconds, 0 raw) a query `step` (ms) reads first."
  @spec resolution(non_neg_integer()) :: non_neg_integer()
  def resolution(step_ms) when step_ms < 60_000, do: 0
  def resolution(step_ms), do: @levels |> Enum.filter(&(&1 * 1000 <= step_ms)) |> List.last()

  # ---- catalog ----

  @doc """
  The KRM families seen in `window` (`Ket.Obs.PromQL.Compile.family/0` plus `help`): `{:ok, [family]}`.
  """
  @spec families({String.t(), String.t()}, map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def families(ed, window, opts) do
    with {:ok, rows} <- run(opts, statement(:catalog, ed, window)),
         do:
           {:ok, rows |> Enum.flat_map(&named/1) |> Enum.map(&Map.put(&1, :help, help(&1.otel)))}
  end

  @doc """
  The families of a catalog row `[metric, kind, unit]`. A name that is a Prometheus name already (no dot: scraped,
  or printed by a command) stays: a `_total` or a unit after it would break
  `rate(http_requests_seconds_bucket[5m])`.
  """
  @spec named([String.t()]) :: [map()]
  def named([metric, kind, unit]) do
    counter? = kind == "counter"

    if metric =~ ~r/\A[A-Za-z_:][A-Za-z0-9_:]*\z/ do
      type = if counter?, do: "counter", else: "gauge"
      [%{prom: metric, otel: metric, part: :value, type: type, unit: ""}]
    else
      Compile.families([
        [metric, if(counter?, do: "sum", else: "gauge"), unit, if(counter?, do: 1, else: 0)]
      ])
    end
  end

  @doc "The label names of KRM series in `window`: `{:ok, [name]}` (none when there are no KRM series)."
  @spec label_names({String.t(), String.t()}, map(), keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def label_names(ed, window, opts) do
    with {:ok, fams} <- families(ed, window, opts), do: names_of(fams, ed, window, opts)
  end

  defp names_of([], _ed, _window, _opts), do: {:ok, []}

  defp names_of(fams, ed, window, opts) do
    names = fams |> Enum.map(& &1.otel) |> Enum.uniq()

    with {:ok, rows} <- run(opts, statement(:keys, ed, {names, window})),
         do: {:ok, ["__name__" | @own] ++ Enum.map(rows, &Compile.label_name(hd(&1)))}
  end

  # ---- planning ----

  # the plans of `sels` (%{key => %{name, matchers}}): {:ok, %{key => plan | :none}}
  defp plans(sels, ed, window, opts) do
    with {:ok, fams} <- families(ed, window, opts), do: plan_sels(fams, sels, ed, window, opts)
  end

  defp plan_sels([], sels, _ed, _window, _opts),
    do: {:ok, Map.new(sels, fn {k, _} -> {k, :none} end)}

  defp plan_sels(fams, sels, ed, window, opts) do
    monitors = monitors(ed, opts)

    with {:ok, keys} <- keys(sels, fams, ed, window, opts),
         do: Enum.reduce_while(sels, {:ok, %{}}, &plan_one(&1, &2, {fams, keys, monitors}))
  end

  defp plan_one({k, sel}, {:ok, acc}, {fams, keys, monitors}) do
    case plan(sel, fams, keys, monitors) do
      {:ok, p} -> {:cont, {:ok, Map.put(acc, k, p)}}
      e -> {:halt, e}
    end
  end

  defp monitors({env, _db}, opts) do
    case opts[:krm_monitors] do
      %{} = m ->
        m

      nil ->
        env |> Ecto.UUID.dump!() |> then(&Ket.ID.encode("env", &1)) |> Ket.Krm.monitor_names()
    end
  end

  defp keys(sels, fams, ed, window, opts) do
    needed? =
      Enum.any?(sels, fn {_k, sel} ->
        Enum.any?(sel.matchers, fn {l, _, _} -> l not in ["__name__", "le", "quantile" | @own] end)
      end)

    if needed? do
      names = fams |> Enum.map(& &1.otel) |> Enum.uniq()

      with {:ok, rows} <- run(opts, statement(:keys, ed, {names, window})),
           do: {:ok, Enum.map(rows, &hd/1)}
    else
      {:ok, []}
    end
  end

  @doc """
  Plans a selector (`%{name, matchers}`) against KRM `families`, label `keys` and `monitors` (`%{uuid => name}`):
  `{:ok, plan}` (`Ket.Obs.PromQL.Compile.plan/4`'s, with `monitors` and the `monitor_id` condition) or `{:ok,
  :none}` when its `job`, `monitor` or `instance` matchers exclude every KRM series.
  """
  @spec plan(map(), [map()], [String.t()], map()) :: {:ok, map() | :none} | {:error, term()}
  def plan(sel, families, keys, monitors) do
    with {:ok, plan} <- Compile.plan(sel, families, keys, column: "labels", skip: @own) do
      own = Enum.filter(plan.matchers, &(elem(&1, 0) in @own))
      jobs = Enum.filter(own, &(elem(&1, 0) == "job"))
      named = own -- jobs

      picked =
        Enum.filter(monitors, fn {_u, name} ->
          Compile.matches?(%{"monitor" => name, "instance" => name}, named)
        end)

      cond do
        plan.names == [] or not Enum.any?(@jobs, &Compile.matches?(%{"job" => &1}, jobs)) ->
          {:ok, :none}

        named == [] ->
          {:ok, Map.put(plan, :monitors, monitors)}

        picked == [] ->
          {:ok, :none}

        true ->
          {:ok, restrict(plan, monitors, picked)}
      end
    end
  end

  defp restrict(plan, monitors, picked) do
    %{
      plan
      | conds: ["monitor_id IN {mons:Array(UUID)}" | plan.conds],
        params: Map.put(plan.params, "mons", Enum.map(picked, &elem(&1, 0)))
    }
    |> Map.put(:monitors, monitors)
  end

  # ---- reading ----

  @doc """
  The KRM series of every selector: `sels` `%{key => %{name, matchers}}`, `windows` `%{key => %{from, to}}` (ms,
  `(from, to]`), `step_ms` the query step (0: instant, remote read). `{:ok, %{key => [series]}, lookback_ms}`: a
  rollup level read first widens the instant lookback of its own series (`:lookback` on each, ms) to its bucket,
  so instant selectors find a bucket; other series keep the query's lookback.
  `opts`: as `Ket.Obs.PromQL`, plus `:now` (ms) and `:krm_monitors`.
  """
  @spec load(map(), map(), {String.t(), String.t()}, non_neg_integer(), keyword()) ::
          {:ok, map(), non_neg_integer()} | {:error, term()}
  def load(sels, windows, ed, step_ms, opts) do
    res = resolution(step_ms)
    windows = Map.new(windows, fn {k, w} -> {k, %{w | from: w.from - res * 1000}} end)

    all = %{
      from: windows |> Map.values() |> Enum.map(& &1.from) |> Enum.min(fn -> 0 end),
      to: windows |> Map.values() |> Enum.map(& &1.to) |> Enum.max(fn -> 0 end)
    }

    with true <- sels != %{} || {:ok, %{}, 0},
         {:ok, plans} <- plans(sels, ed, all, opts),
         {:ok, loaded} <- read_all(plans, windows, ed, step_ms, opts) do
      lb = res * 1000
      {:ok, Map.new(loaded, fn {k, ss} -> {k, Enum.map(ss, &Map.put(&1, :lookback, lb))} end), lb}
    end
  end

  defp read_all(plans, windows, ed, step_ms, opts) do
    max = opts[:max_rows] || 1_000_000
    now = opts[:now] || System.os_time(:millisecond)

    Enum.reduce_while(plans, {:ok, %{}}, fn
      {k, :none}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, k, [])}}

      {k, plan}, {:ok, acc} ->
        case points(plan, windows[k], ed, {step_ms, now, max}, opts) do
          {:ok, series} -> {:cont, {:ok, Map.put(acc, k, series)}}
          e -> {:halt, e}
        end
    end)
  end

  defp points(plan, window, ed, {step_ms, now, max}, opts) do
    step_s = max(div(step_ms, 1000), 1)
    retention = Retention.compile(nil)

    # names with the same segments share their statements
    groups =
      Enum.group_by(
        plan.names,
        &Read.segments(window.from + 1, window.to + 1, step_s, {now, retention, &1})
      )

    stmts =
      for {segs, names} <- groups, {res, f, t} <- segs do
        statement(:points, ed, {%{plan | names: names}, res, %{from: f, to: t}, max + 1})
      end

    Enum.reduce_while(stmts, {:ok, []}, fn stmt, {:ok, acc} ->
      case run(opts, stmt) do
        {:ok, rows} when length(rows) + length(acc) > max -> {:halt, too_many(max)}
        {:ok, rows} -> {:cont, {:ok, rows ++ acc}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, expand(rows, plan)}
      e -> e
    end
  end

  defp too_many(n),
    do:
      {:error,
       %{
         Ket.Error.new(
           :invalid_input,
           "PromQL: the query reads more than #{n} samples: narrow the selectors or the range",
           %{type: "execution"}
         )
         | status: 422
       }}

  @doc """
  Rows of the `:points` statements as Prometheus series (`%{labels, samples}`, samples a tuple of `{t_ms, value}`
  in time order) that satisfy the plan's matchers.
  """
  @spec expand([list()], map()) :: [map()]
  def expand(rows, plan) do
    rows
    |> Enum.group_by(fn [metric, mon, hash | _] -> {metric, mon, hash} end)
    |> Enum.sort()
    |> Enum.flat_map(fn {{metric, mon, _hash}, [first | _] = rs} ->
      samples =
        rs
        |> Enum.map(&sample/1)
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.dedup_by(&elem(&1, 0))
        |> List.to_tuple()

      for {prom, _part} <- Map.get(plan.parts, metric, []) do
        %{labels: labels(prom, mon, first, plan.monitors), samples: samples}
      end
    end)
    |> Enum.filter(&Compile.matches?(&1.labels, plan.matchers))
  end

  defp sample([_m, _mon, _h, _k, _v, t, kind, sum, count, last]) do
    v = if kind == "counter", do: Num.from(last), else: avg(Num.from(sum), Num.from(count))
    {to_int(t), v}
  end

  defp avg(sum, count) when is_float(sum) and is_float(count) and count > 0, do: sum / count
  defp avg(sum, _count), do: sum

  defp labels(prom, mon, [_m, _mon, _h, keys, values | _], monitors) do
    name = Map.get(monitors, mon) || monitor_id(mon)

    attrs = Enum.zip(as_list(keys), as_list(values))

    job =
      Enum.find_value(@platform_labels, "krm", fn {label, job} ->
        if List.keymember?(attrs, label, 0), do: job
      end)

    prom
    |> Series.base_labels(job, keys, values, MapSet.new())
    |> Map.merge(%{"monitor" => name, "instance" => name})
    |> put_quantile(job, attrs)
  end

  # a platform's latency quantiles are separate gauge series: their `quantile` label tells them apart
  defp put_quantile(labels, job, attrs) when job != "krm" do
    case List.keyfind(attrs, "quantile", 0) do
      {_, q} when q not in [nil, ""] -> Map.put(labels, "quantile", to_string(q))
      _ -> labels
    end
  end

  defp put_quantile(labels, _job, _attrs), do: labels

  defp as_list(l) when is_list(l), do: l
  defp as_list(s) when is_binary(s), do: s |> Jason.decode!() |> as_list()
  defp as_list(_), do: []

  defp monitor_id(uuid) do
    case Ecto.UUID.dump(uuid) do
      {:ok, bin} -> Ket.ID.encode("krm", bin)
      :error -> to_string(uuid)
    end
  end

  @doc """
  The label sets of the KRM series `sels` select in `window`, from `krm_series`: `{:ok, [labels]}` (at most
  `max` + 1, so the caller can tell a cut).
  """
  @spec series(map(), {String.t(), String.t()}, map(), pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def series(sels, ed, window, max, opts) do
    with {:ok, plans} <- plans(sels, ed, window, opts) do
      plans
      |> Map.values()
      |> Enum.reject(&(&1 == :none))
      |> Enum.reduce_while({:ok, []}, &add_series(&1, &2, ed, {window, max}, opts))
    end
  end

  defp add_series(plan, {:ok, acc}, ed, wm, opts) do
    case series_of(plan, ed, wm, opts) do
      {:ok, found} -> {:cont, {:ok, found ++ acc}}
      e -> {:halt, e}
    end
  end

  defp series_of(plan, ed, {window, max}, opts) do
    with {:ok, rows} <- run(opts, statement(:series, ed, {plan, window, max + 1})) do
      {:ok,
       rows
       |> Enum.map(fn [m, mon, h, k, v] -> [m, mon, h, k, v, 0, "gauge", 0, 1, 0] end)
       |> expand(plan)
       |> Enum.map(& &1.labels)}
    end
  end

  # ---- statements ----

  @doc """
  One statement (`%{sql, params, settings}`) for `{env_uuid, database}`:

    * `:catalog`, `window`: `[metric, kind, unit]` per metric with a series seen in `window`
    * `:keys`, `{metrics, window}`: `[key]`, the label keys of those metrics' series
    * `:series`, `{plan, window, rows}`: `[metric, monitor, series_hash, keys, values]` per series in `krm_series`
    * `:points`, `{plan, res, window, rows}`: `[metric, monitor, series_hash, keys, values, t_ms, kind, sum, count,
      last]` from `krm_samples` (`res` 0) or `krm_rollups`; `window` reads `[from, to)`

  The catalog rows are written once per series and hour, so a series counts as seen when its `last_seen` is at
  most an hour before the window.
  """
  @spec statement(atom(), {String.t(), String.t()}, term()) :: map()
  def statement(:catalog, {env, db}, window) do
    sql = """
    SELECT metric, any(kind), any(unit)
    FROM #{db}.krm_series
    WHERE #{seen()}
    GROUP BY metric ORDER BY metric LIMIT #{@max_names}
    """

    stmt(sql, %{}, env, seen_window(window))
  end

  def statement(:keys, {env, db}, {metrics, window}) do
    sql = """
    SELECT DISTINCT k FROM #{db}.krm_series #{Ket.Analytics.dialect().array_join("mapKeys(labels)", "k")}
    WHERE #{seen()} AND metric IN {names:Array(String)}
    ORDER BY k LIMIT #{@max_names}
    """

    stmt(sql, %{"names" => metrics}, env, seen_window(window))
  end

  def statement(:series, {env, db}, {plan, window, rows}) do
    sql = """
    SELECT metric, toString(monitor_id), toString(series_hash), mapKeys(labels), mapValues(labels)
    FROM #{Ket.Analytics.dialect().final("#{db}.krm_series")}
    WHERE #{Enum.join([seen(), "metric IN {names:Array(String)}" | plan.conds], " AND ")}
    ORDER BY metric, series_hash LIMIT {rows:UInt32}
    """

    stmt(
      sql,
      Map.merge(plan.params, %{"names" => plan.names, "rows" => rows}),
      env,
      seen_window(window)
    )
  end

  def statement(:points, {env, db}, {plan, res, window, rows}) do
    {table, values, conds} =
      if res == 0,
        do: {"krm_samples", "value, 1, value", []},
        else: {"krm_rollups", "v_sum, v_count, v_last", ["res = {res:UInt32}"]}

    where =
      [
        "env_id = {env:UUID}",
        "metric IN {names:Array(String)}",
        "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
        "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')"
      ] ++ conds ++ plan.conds

    sql = """
    SELECT metric, toString(monitor_id), toString(series_hash), mapKeys(labels), mapValues(labels),
           toUnixTimestamp64Milli(ts), kind, #{values}
    FROM #{Ket.Analytics.dialect().final("#{db}.#{table}")}
    WHERE #{Enum.join(where, " AND ")}
    ORDER BY metric, monitor_id, series_hash, ts LIMIT {rows:UInt32}
    """

    stmt(
      sql,
      Map.merge(plan.params, %{"names" => plan.names, "rows" => rows, "res" => res}),
      env,
      window
    )
  end

  # first_seen is when an ingest node first saw the series, not its first point (buffered resends arrive late)
  defp seen,
    do: "env_id = {env:UUID} AND last_seen > fromUnixTimestamp64Milli({from:Int64}, 'UTC')"

  defp seen_window(w), do: %{from: w.from - @hour}

  defp stmt(sql, params, env, window),
    do: %{
      sql: sql,
      params:
        params
        |> Map.put("env", env)
        |> Map.merge(Map.new(window, fn {k, v} -> {to_string(k), v} end)),
      settings: []
    }

  defp run(opts, stmt), do: PromQL.run(opts, stmt)

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_float(n), do: trunc(n)
  defp to_int(n) when is_binary(n), do: String.to_integer(n)
end
