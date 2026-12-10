defmodule Ket.Krm.Read do
  @moduledoc """
  KRM series reads with resolution routing (26 §12.3, #552): the reader `krm_metrics.query` (#554), the PromQL
  compiler (#555) and KRM alerts (#556) build on.

  `query/3` picks the coarsest resolution whose bucket is ≤ the step (raw below 60 s) and stitches older parts of
  the range from coarser levels once a level's retention no longer covers them (`segments/4`). Buckets of `step`
  are aggregated here: `avg`, `min`, `max`, `sum`, `count`, `last`, `p95` (exact nearest rank from raw values, else
  the merged `hist` sketch), `increase` and `rate` (counters: reset-aware increase over raw values, rollup `v_sum`
  otherwise; rate is per second). A `krm.buffer.gap` point of the monitor in a bucket without data adds a `nil`
  point there, so a chart breaks instead of drawing a line across agent drops (§8.4).

  Statements are ClickHouse-flavoured and run on every backend through `Ket.Analytics`; `statement/3` builds one
  without running it (per-dialect goldens).
  """

  alias Ket.Error
  alias Ket.Krm.{Ingest, Retention, Rollup, Sketch}
  alias Ket.Otel.Read, as: OtelRead

  import Rollup, only: [floor_to: 2, int: 1, ints: 1, num: 1]

  @aggs ~w(avg min max sum count last p95 increase rate)
  @max_points 11_000
  @max_rows 1_000_000
  @levels [60, 3600, 86_400]

  @doc "The aggregations `query/3` takes."
  def aggs, do: @aggs

  @doc """
  Series of `metric` in `env_id` over `[from, to)` (ms) at `step` seconds aggregated by `agg`. `q`: `metric`,
  `from`, `to`, `step`, `agg` (default `avg`), `monitor_id` (optional `krm_` id) or `monitor_ids` (a list of them),
  `labels` (`%{key => value}`: series labels that must equal), `group_by` (label keys, `"monitor"` for the monitor;
  `[]` merges every series into one; nil keeps one series per monitor and series hash), `group_agg` (how series of
  a group combine per bucket: `sum`, `avg`, `min`, `max`; default by `agg`), `raw` (true: raw samples only), `now`
  (ms, default the clock), `retention` (`Ket.Krm.Retention`, default the built-in one). `{:ok, %{segments,
  series}}`: `segments` the `[%{res, from, to}]` read, `series` `[%{monitor_id, series_hash, labels, points}]` with
  `points` `[[ts, value]]` (a group: `monitor_id` only when grouped by monitor, `series_hash` nil, `labels` the group
  values, `count` the series in it). `opts`: `:conn`, `:database`, `:max_rows` (a segment reaching it is an error;
  default 1,000,000).
  """
  @spec query(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def query(env_id, q, opts \\ []) do
    agg = q[:agg] || "avg"
    step = q[:step] || 60
    now = q[:now] || System.os_time(:millisecond)

    with :ok <- check(q, agg, step),
         :ok <- check_group(q),
         {:ok, env} <- uuid(env_id, "env"),
         {:ok, mon} <- monitor(q[:monitor_id]),
         {:ok, mons} <- monitors(q[:monitor_ids]),
         {:ok, labels} <- labels(q[:labels]),
         {:ok, db} <- OtelRead.database(opts) do
      segs =
        if q[:raw],
          do: [{0, q.from, q.to}],
          else:
            segments(q.from, q.to, step, {now, q[:retention] || Retention.compile(nil), q.metric})

      ctx = %{env: env, db: db, metric: q.metric, monitor: mon, monitors: mons, labels: labels}

      with {:ok, rows} <- read(segs, ctx, opts),
           {:ok, gaps} <- read(segs, %{ctx | metric: Ingest.gap_metric(), labels: []}, opts) do
        {:ok,
         %{
           segments: Enum.map(segs, fn {res, f, t} -> %{res: res, from: f, to: t} end),
           series:
             rows
             |> series(gaps, step * 1000, agg)
             |> group(q[:group_by], q[:group_agg] || group_agg(agg))
         }}
      end
    end
  end

  @group_aggs ~w(sum avg min max)

  @doc "How `group_by` combines series per bucket (`group_agg`)."
  def group_aggs, do: @group_aggs

  # the per-bucket merge of a group's series when the caller names none: sums add, extremes keep their extreme
  defp group_agg(agg) when agg in ~w(sum count increase rate), do: "sum"
  defp group_agg("min"), do: "min"
  defp group_agg(agg) when agg in ~w(max p95), do: "max"
  defp group_agg(_agg), do: "avg"

  defp check_group(q) do
    g = q[:group_by]

    cond do
      not (is_nil(g) or (is_list(g) and length(g) <= 10 and Enum.all?(g, &label_key?/1))) ->
        invalid("group_by is a list of at most 10 label keys")

      q[:group_agg] not in [nil | @group_aggs] ->
        invalid("group_agg is one of #{Enum.join(@group_aggs, ", ")}")

      true ->
        :ok
    end
  end

  defp label_key?(k), do: is_binary(k) and byte_size(k) in 1..255

  defp monitors(nil), do: {:ok, nil}
  defp monitors([]), do: {:ok, nil}

  defp monitors(ids) when is_list(ids) and length(ids) <= 500 do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case monitor(id) do
        {:ok, u} -> {:cont, {:ok, acc ++ [u]}}
        e -> {:halt, e}
      end
    end)
  end

  defp monitors(_ids), do: invalid("monitor_ids is a list of at most 500 krm_ ids")

  defp labels(nil), do: {:ok, []}

  defp labels(m) when is_map(m) and map_size(m) <= 20 do
    if Enum.all?(m, fn {k, v} -> label_key?(to_string(k)) and is_binary(v) end),
      do: {:ok, m |> Enum.map(fn {k, v} -> {to_string(k), v} end) |> Enum.sort()},
      else: invalid("labels maps label keys to string values")
  end

  defp labels(_m), do: invalid("labels is an object of at most 20 label values")

  @doc """
  The series catalog of `env_ids` (`krm_series`, 26 §12.1): the metric names (sorted, at most 1000), or with
  `metric` the distinct label sets of its series (at most 5000). Used by the alert rule pickers (#556).
  """
  @spec series_catalog([String.t()], String.t() | nil, keyword()) ::
          {:ok, list()} | {:error, Error.t()}
  def series_catalog(env_ids, metric, opts \\ []) do
    envs = for id <- env_ids, {:ok, u} <- [uuid(id, "env")], do: u

    with [_ | _] <- envs,
         {:ok, db} <- OtelRead.database(opts),
         {:ok, rows} <- OtelRead.run(opts, catalog_statement(envs, metric, db)) do
      {:ok,
       for [v] <- rows do
         if metric, do: Jason.decode!(v), else: v
       end}
    else
      [] -> {:ok, []}
      e -> e
    end
  end

  @doc false
  # the catalog statement; public for the goldens
  def catalog_statement(envs, metric, db) do
    params = envs |> Enum.with_index() |> Map.new(fn {u, i} -> {"e#{i}", u} end)
    list = Enum.map_join(0..(length(envs) - 1)//1, ", ", &"{e#{&1}:UUID}")

    {select, cond, tail} =
      if metric,
        do: {"DISTINCT toJSONString(labels)", " AND metric = {metric:String}", "LIMIT 5000"},
        else: {"DISTINCT metric", "", "ORDER BY metric\nLIMIT 1000"}

    %{
      sql: """
      SELECT #{select}
      FROM #{db}.krm_series
      WHERE env_id IN (#{list})#{cond}
      #{tail}
      """,
      params: if(metric, do: Map.put(params, "metric", metric), else: params),
      settings: []
    }
  end

  defp check(q, agg, step) do
    cond do
      not (is_binary(q[:metric]) and q[:metric] != "") ->
        invalid("metric is required")

      not range?(q) ->
        invalid("from < to (ms) are required")

      agg not in @aggs ->
        invalid("agg is one of #{Enum.join(@aggs, ", ")}")

      not (is_integer(step) and step >= 1) ->
        invalid("step is a whole number of seconds ≥ 1")

      div(q.to - q.from, step * 1000) > @max_points ->
        invalid("at most #{@max_points} points per series")

      true ->
        :ok
    end
  end

  defp range?(%{from: from, to: to}) when is_integer(from) and is_integer(to), do: to > from
  defp range?(_q), do: false

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}

  defp monitor(nil), do: {:ok, nil}

  defp monitor(id) do
    case uuid(id, "krm") do
      {:ok, u} -> {:ok, u}
      _ -> invalid("monitor_id is a krm_ id")
    end
  end

  defp uuid(id, prefix) do
    with {:ok, bin} <- Ket.ID.decode(id, prefix), {:ok, u} <- Ecto.UUID.load(bin) do
      {:ok, u}
    else
      _ -> {:error, Error.new(:invalid_id, "invalid #{prefix}_ id")}
    end
  end

  @doc """
  The resolution segments of `[from, to)` at `step` seconds: `[{res, from, to}]`, newest first. The finest level is
  the coarsest res ≤ step (0, raw, below 60 s); a part older than a level's retention (of `metric` in `retention`,
  counted back from `now`) comes from the next coarser level.
  """
  @spec segments(integer(), integer(), pos_integer(), {integer(), Retention.t(), String.t()}) :: [
          {non_neg_integer(), integer(), integer()}
        ]
  def segments(from, to, step, {now, retention, metric}) do
    first = if step < 60, do: 0, else: @levels |> Enum.filter(&(&1 <= step)) |> List.last()
    levels = Enum.drop_while([0 | @levels], &(&1 != first))

    {segs, _} =
      Enum.reduce_while(levels, {[], to}, fn res, {acc, upto} ->
        # the coarsest level keeps whatever is left
        start =
          if res == List.last(levels),
            do: from,
            else:
              max(
                from,
                now - Retention.hours(retention, metric, Retention.level(res)) * 3_600_000
              )

        acc = if start < upto, do: [{res, start, upto} | acc], else: acc
        if start <= from, do: {:halt, {acc, start}}, else: {:cont, {acc, min(upto, start)}}
      end)

    Enum.reverse(segs)
  end

  defp read(segs, ctx, opts) do
    max = Keyword.get(opts, :max_rows, @max_rows)

    Enum.reduce_while(segs, {:ok, []}, fn {res, f, t}, {:ok, acc} ->
      case OtelRead.run(opts, statement(res, {f, t}, ctx)) do
        # a cut read would drop the last monitors' series: an error keeps the alert state instead
        {:ok, rows} when length(rows) >= max ->
          {:halt, invalid("too many rows: narrow the range, step or monitors")}

        {:ok, rows} ->
          {:cont, {:ok, acc ++ Enum.map(rows, &row(res, &1))}}

        e ->
          {:halt, e}
      end
    end)
  end

  @doc """
  The values of label `label` of `metric` in `env_id` from the series catalog (`krm_series`, no scan of samples),
  sorted, at most 1000 (live board `$label` variables, 26 §16.2). `monitor` is the `krm_` id. `opts`: `:conn`,
  `:database`.
  """
  @spec label_values(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def label_values(env_id, metric, label, opts \\ []) do
    with {:ok, env} <- uuid(env_id, "env"),
         {:ok, db} <- OtelRead.database(opts),
         {:ok, rows} <- OtelRead.run(opts, labels_statement(%{env: env, db: db, metric: metric})) do
      values =
        rows
        |> Enum.map(&label_value(label, &1))
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.take(1000)

      {:ok, values}
    end
  end

  defp label_value("monitor", [_labels, mon]), do: monitor_id(mon)
  defp label_value(label, [labels, _mon]), do: Jason.decode!(labels)[label]

  @doc false
  # the catalog rows of a metric; public for the goldens
  def labels_statement(ctx) do
    sql = """
    SELECT toJSONString(labels), toString(monitor_id)
    FROM #{Ket.Analytics.dialect().final("#{ctx.db}.krm_series")}
    WHERE env_id = {env:UUID} AND metric = {metric:String}
    LIMIT 20000
    """

    %{sql: sql, params: %{"env" => ctx.env, "metric" => ctx.metric}, settings: []}
  end

  @doc false
  # one segment's statement (`res` 0 raw samples, else rollups of that res); public for the goldens
  def statement(res, {from, to}, ctx) do
    d = Ket.Analytics.dialect()

    {table, cols, conds} =
      if res == 0,
        do: {"krm_samples", "value, v_min, v_max, v_p95, v_count", []},
        else:
          {"krm_rollups",
           "v_min, v_max, v_sum, v_count, v_first, v_last, v_p95, toJSONString(hist), hist_offset",
           ["res = {res:UInt32}"]}

    {conds, params} =
      if ctx.monitor,
        do: {["monitor_id = {mon:UUID}" | conds], %{"mon" => ctx.monitor}},
        else: {conds, %{}}

    {conds, params} = filters(ctx, conds, params)

    where =
      [
        "env_id = {env:UUID}",
        "metric = {metric:String}",
        "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
        "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')" | conds
      ]

    sql = """
    SELECT toString(monitor_id), toString(series_hash), toJSONString(labels), toUnixTimestamp64Milli(ts), #{cols}
    FROM #{d.final("#{ctx.db}.#{table}")}
    WHERE #{Enum.join(where, " AND ")}
    ORDER BY monitor_id, series_hash, ts
    LIMIT #{@max_rows}
    """

    %{
      sql: sql,
      params:
        Map.merge(params, %{
          "env" => ctx.env,
          "metric" => ctx.metric,
          "from" => from,
          "to" => to,
          "res" => res
        }),
      settings: []
    }
  end

  # `monitors` (a list of UUIDs) and `labels` (`[{key, value}]`) of #554; absent keys print nothing (the #552 goldens)
  defp filters(ctx, conds, params) do
    {conds, params} =
      case ctx[:monitors] do
        [_ | _] = ms ->
          names = for i <- 0..(length(ms) - 1), do: "{mon#{i}:UUID}"

          {conds ++ ["monitor_id IN (#{Enum.join(names, ", ")})"],
           Map.merge(params, ms |> Enum.with_index() |> Map.new(fn {m, i} -> {"mon#{i}", m} end))}

        _ ->
          {conds, params}
      end

    (ctx[:labels] || [])
    |> Enum.with_index()
    |> Enum.reduce({conds, params}, fn {{k, v}, i}, {cs, ps} ->
      {cs ++ [label_expr("lk#{i}") <> " = {lv#{i}:String}"],
       Map.merge(ps, %{"lk#{i}" => k, "lv#{i}" => v})}
    end)
  end

  @doc false
  # a series label's value ('' when the series has no such label), portable over the three dialects
  def label_expr(param),
    do: "coalesce(mapValues(labels)[indexOf(mapKeys(labels), {#{param}:String})], '')"

  defp row(0, [mon, hash, labels, ts, value, mn, mx, p95, count]) do
    v = num(value)
    n = max(int(count) || 1, 1)

    %{
      monitor: mon,
      hash: hash,
      labels: labels,
      ts: int(ts),
      raw: true,
      min: num(mn) || v,
      max: num(mx) || v,
      sum: v * n,
      count: n,
      first: v,
      last: v,
      p95: num(p95),
      value: v,
      hist: nil
    }
  end

  defp row(_res, [mon, hash, labels, ts, mn, mx, sum, count, first, last, p95, hist, off]) do
    %{
      monitor: mon,
      hash: hash,
      labels: labels,
      ts: int(ts),
      raw: false,
      min: num(mn),
      max: num(mx),
      sum: num(sum),
      count: int(count),
      first: num(first),
      last: num(last),
      p95: num(p95),
      hist: {int(off), ints(hist)}
    }
  end

  defp series(rows, gaps, step_ms, agg) do
    gap_buckets =
      gaps
      |> Enum.group_by(& &1.monitor, &floor_to(&1.ts, step_ms))
      |> Map.new(fn {m, bs} -> {m, MapSet.new(bs)} end)

    rows
    |> Enum.group_by(&{&1.monitor, &1.hash})
    |> Enum.sort_by(fn {k, _} -> k end)
    |> Enum.map(fn {{mon, hash}, points} ->
      points = Enum.sort_by(points, & &1.ts)

      buckets =
        points
        |> Enum.chunk_by(&floor_to(&1.ts, step_ms))
        |> Enum.map_reduce(nil, fn ps, prev ->
          {[floor_to(hd(ps).ts, step_ms), value(agg, ps, prev, step_ms)], List.last(ps).last}
        end)
        |> elem(0)

      have = MapSet.new(buckets, &hd/1)
      gaps = for b <- Map.get(gap_buckets, mon, MapSet.new()), b not in have, do: [b, nil]

      %{
        monitor_id: monitor_id(mon),
        series_hash: hash,
        labels: Jason.decode!(hd(points).labels),
        points: Enum.sort_by(buckets ++ gaps, &hd/1)
      }
    end)
  end

  defp value("avg", ps, _prev, _step),
    do: Enum.sum(Enum.map(ps, & &1.sum)) / max(Enum.sum(Enum.map(ps, & &1.count)), 1)

  defp value("min", ps, _prev, _step), do: ps |> Enum.map(& &1.min) |> Enum.min()
  defp value("max", ps, _prev, _step), do: ps |> Enum.map(& &1.max) |> Enum.max()
  defp value("sum", ps, _prev, _step), do: ps |> Enum.map(& &1.sum) |> Enum.sum()
  defp value("count", ps, _prev, _step), do: ps |> Enum.map(& &1.count) |> Enum.sum()
  defp value("last", ps, _prev, _step), do: List.last(ps).last
  defp value("rate", ps, prev, step), do: value("increase", ps, prev, step) / (step / 1000)

  defp value("increase", ps, prev, _step) do
    if hd(ps).raw,
      do: Rollup.increase([prev | Enum.map(ps, & &1.value)]),
      else: ps |> Enum.map(& &1.sum) |> Enum.sum()
  end

  defp value("p95", [%{raw: true} | _] = ps, _prev, _step) do
    if Enum.any?(ps, &(&1.count > 1 or &1.p95 != nil)),
      do: ps |> Enum.map(&(&1.p95 || &1.max)) |> Enum.max(),
      else: Rollup.nearest(Enum.map(ps, & &1.value), 0.95)
  end

  defp value("p95", [p], _prev, _step), do: p.p95

  defp value("p95", ps, _prev, _step) do
    lo = ps |> Enum.map(& &1.min) |> Enum.min()
    hi = ps |> Enum.map(& &1.max) |> Enum.max()
    ps |> Enum.map(& &1.hist) |> Sketch.merge_all() |> Sketch.quantile(0.95, lo, hi)
  end

  defp monitor_id(uuid), do: Ket.ID.encode("krm", Ecto.UUID.dump!(uuid))

  # group_by (#554): series with equal group values merge per bucket by `how`; a bucket where every member has no
  # value (a gap) stays nil
  defp group(series, nil, _how), do: series

  defp group(series, keys, how) do
    series
    |> Enum.group_by(fn s -> Map.new(keys, &{&1, group_value(s, &1)}) end)
    |> Enum.sort_by(fn {g, _} -> Enum.map(keys, &g[&1]) end)
    |> Enum.map(fn {g, members} ->
      %{
        monitor_id: if("monitor" in keys, do: g["monitor"]),
        series_hash: nil,
        labels: Map.delete(g, "monitor"),
        count: length(members),
        points:
          members
          |> Enum.flat_map(& &1.points)
          |> Enum.group_by(&hd/1, &List.last/1)
          |> Enum.sort()
          |> Enum.map(fn {ts, vs} -> [ts, merge(how, Enum.reject(vs, &is_nil/1))] end)
      }
    end)
  end

  defp group_value(s, "monitor"), do: s.monitor_id
  defp group_value(s, key), do: Map.get(s.labels, key, "")

  defp merge(_how, []), do: nil
  defp merge("sum", vs), do: Enum.sum(vs)
  defp merge("min", vs), do: Enum.min(vs)
  defp merge("max", vs), do: Enum.max(vs)
  defp merge("avg", vs), do: Enum.sum(vs) / length(vs)
end
