defmodule Ket.Krm.Metrics do
  @moduledoc """
  KRM metrics in queries and scripts (26 §15, #554): what the `krm_metrics.*` Ops, the `krm_metric` insight source,
  `utils.metrics` and the query builder's "Node metrics" preset read.

    * `catalog/0`: the agent's metric catalog (`priv/krm/catalog.json`, a copy of `packages/krm/catalog.json` that a
      test keeps equal) plus the platform collectors of `priv/krm/platform_catalog.json` (`railway`, #565; `cloudflare`, #585), `names/3`, `labels/3` and `series/3` read the series catalog `krm_series` (no scan of
      samples).
    * `query/3`: `Ket.Krm.Read.query/3` with monitors by `krm_` id, name or glob (`web-*`), label filters and
      `group_by`, at most 500 series; each series carries its monitor's name. `latest/3` is the newest raw point
      of each series in a lookback window (default 5 minutes).
    * `table/4`: the shaped tables of the Nodes page tabs: the newest raw value of every `process.*`,
      `container.*`, runtime (a `runtime` label) or `krm.check.*` series, one row per process, container, runtime
      or check with its metrics by name.
    * `trends/2`: a query's series in the trends shape of `insights.query` (the `krm_metric` insight, its tiles,
      reports and exports draw it like a trend); `check_insight/1` checks a stored `krm_metric` query.
    * `preset/1`: the query builder state of "Node metrics" (metric, resolution, monitors, range) over the SQL
      editor views `krm_samples` / `krm_rollups` (15 §7, 26 §15.1).

  Statements are ClickHouse-flavoured and run on every analytics backend through `Ket.Analytics`; `statement/3`
  builds one without running it (per-dialect goldens in `test/support/golden/*/krm`).
  """

  import Ecto.Query, only: [from: 2]

  alias Ket.Analytics
  alias Ket.Error
  alias Ket.Krm.{Monitor, Read, Rollup}
  alias Ket.Otel.Read, as: OtelRead
  alias Ket.Repo

  @catalog_path Path.expand("../../../priv/krm/catalog.json", __DIR__)
  # metrics a platform measures without an agent, under their own collectors (Railway, 27 §7.2, #565; Cloudflare,
  # 28 §15.2, #585)
  @platform_path Path.expand("../../../priv/krm/platform_catalog.json", __DIR__)
  @external_resource @catalog_path
  @external_resource @platform_path
  @platform @platform_path |> File.read!() |> Jason.decode!()
  @catalog @catalog_path
           |> File.read!()
           |> Jason.decode!()
           |> Map.update!("collectors", &(&1 ++ @platform["collectors"]))
           |> Map.update!("metrics", &(&1 ++ @platform["metrics"]))

  @max_series 500
  @max_rows 200_000
  @latest_lookback_ms 300_000
  @intervals %{"minute" => 60, "hour" => 3600, "day" => 86_400}
  @ranges %{
    "1h" => 3600,
    "24h" => 86_400,
    "7d" => 604_800,
    "30d" => 2_592_000,
    "90d" => 7_776_000
  }
  @insight_keys ~w(kind metric monitors filters group_by group_agg aggregation interval range viz)
  @resolutions %{"raw" => 0, "1m" => 60, "1h" => 3600, "1d" => 86_400}

  # the Nodes page tabs (26 §26): which series a tab reads and the labels a row is keyed by
  @tables %{
    "processes" => {{:prefix, "process."}, ["process.pid", "process.name"]},
    "containers" => {{:prefix, "container."}, ["container.id", "container.name"]},
    "runtimes" => {{:label, "runtime"}, ["runtime", "target", "process.pid"]},
    "checks" => {{:prefix, "krm.check."}, ["check"]}
  }

  @doc "The agent's metric catalog (collectors, metrics with kind, unit, labels, platforms, common labels)."
  @spec catalog() :: map()
  def catalog, do: @catalog

  @doc "The resolutions `preset/1` takes (`raw`, `1m`, `1h`, `1d`)."
  def resolutions, do: @resolutions |> Map.keys() |> Enum.sort()

  @doc "The shaped tables `table/4` serves."
  def tables, do: @tables |> Map.keys() |> Enum.sort()

  @doc "The intervals a `krm_metric` insight takes."
  def intervals, do: Map.keys(@intervals)

  # ---- monitors ------------------------------------------------------------------------------------------------

  @doc """
  The monitors of `env_id` that `refs` name (`krm_` ids, names or globs with `*`): `{:ok, [Monitor]}`, nil refs
  are every monitor of the env. An id or a name without `*` that matches nothing is `not_found`.
  """
  @spec resolve(String.t(), [String.t()] | nil) :: {:ok, [Monitor.t()]} | {:error, Error.t()}
  def resolve(env_id, refs) do
    all = Repo.all(from(m in Monitor, where: m.env_id == ^env_id, order_by: [asc: m.name]))

    case refs do
      nil ->
        {:ok, all}

      refs when is_list(refs) and length(refs) <= 100 ->
        Enum.reduce_while(refs, {:ok, []}, &add_matching(all, &1, &2))

      _ ->
        {:error,
         Error.new(:invalid_input, "monitors is a list of at most 100 ids, names or globs")}
    end
  end

  defp add_matching(all, ref, {:ok, acc}) do
    case matching(all, ref) do
      [] -> {:halt, {:error, Error.new(:not_found, "no KRM monitor #{ref}")}}
      ms -> {:cont, {:ok, Enum.uniq_by(acc ++ ms, & &1.id)}}
    end
  end

  defp matching(all, "krm_" <> _ = id), do: Enum.filter(all, &(&1.id == id))

  defp matching(all, ref) when is_binary(ref) do
    if String.contains?(ref, "*"),
      do: Enum.filter(all, &glob?(&1.name, String.split(ref, "*"))),
      else: Enum.filter(all, &(&1.name == ref))
  end

  defp matching(_all, _ref), do: []

  @doc false
  # `name` matches a glob's `*`-separated parts (`"web-*"` is `["web-", ""]`): a prefix, parts in order, a suffix
  def glob?(name, [first | rest]) do
    String.starts_with?(name, first) and
      glob_rest(binary_part(name, byte_size(first), byte_size(name) - byte_size(first)), rest)
  end

  defp glob_rest(s, [last]), do: String.ends_with?(s, last)
  defp glob_rest(s, ["" | rest]), do: glob_rest(s, rest)

  defp glob_rest(s, [part | rest]) do
    case :binary.match(s, part) do
      {i, l} -> glob_rest(binary_part(s, i + l, byte_size(s) - i - l), rest)
      :nomatch -> false
    end
  end

  defp names_of(env_id),
    do: Map.new(Repo.all(from(m in Monitor, where: m.env_id == ^env_id, select: {m.id, m.name})))

  # ---- query / latest ------------------------------------------------------------------------------------------

  @doc """
  Series of one metric (`Ket.Krm.Read.query/3`) with `q.monitors` (refs, `resolve/2`), `labels`, `group_by`,
  `group_agg`, `agg`, `step` (seconds), `from` / `to` (ms). `{:ok, %{segments, series, truncated}}`, every series
  with `monitor` (the name; nil for a group not keyed by monitor).
  """
  @spec query(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def query(env_id, q, opts \\ []) do
    with {:ok, ids} <- monitor_ids(env_id, q[:monitors]),
         {:ok, res} <- run_read(env_id, q, ids, opts) do
      names = names_of(env_id)
      series = Enum.map(res.series, &Map.put(&1, :monitor, names[&1.monitor_id]))

      {:ok,
       %{
         segments: res.segments,
         series: Enum.take(series, @max_series),
         truncated: length(series) > @max_series
       }}
    end
  end

  defp run_read(_env_id, _q, [], _opts), do: {:ok, %{segments: [], series: []}}

  defp run_read(env_id, q, ids, opts),
    do: Read.query(env_id, q |> Map.delete(:monitors) |> Map.put(:monitor_ids, ids), opts)

  # nil: every monitor (no filter); [] when the refs matched only no monitors
  defp monitor_ids(_env_id, nil), do: {:ok, nil}

  defp monitor_ids(env_id, refs) do
    with {:ok, ms} <- resolve(env_id, refs), do: {:ok, Enum.map(ms, & &1.id)}
  end

  @doc """
  The newest raw point of each series of `q.metric` within `q.lookback_ms` (default 5 minutes) before `q.now`
  (default the clock; `ts` to the second): `{:ok, [%{metric, monitor_id, monitor, labels, ts, value}]}`. Takes
  `monitors`, `labels`.
  """
  @spec latest(String.t(), map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def latest(env_id, q, opts \\ []) do
    now = q[:now] || System.os_time(:millisecond)
    lookback = q[:lookback_ms] || @latest_lookback_ms

    spec =
      Map.merge(Map.take(q, [:metric, :monitors, :labels]), %{
        from: now - lookback,
        to: now + 1,
        # one-second buckets: a point keeps its own time (to the second)
        step: 1,
        agg: "last",
        raw: true,
        now: now
      })

    with {:ok, %{series: series}} <- query(env_id, spec, opts) do
      {:ok,
       for s <- series, [ts, v] <- [last_point(s.points)] do
         %{
           metric: q.metric,
           monitor_id: s.monitor_id,
           monitor: s.monitor,
           labels: s.labels,
           ts: ts,
           value: v
         }
       end}
    end
  end

  defp last_point(points),
    do: points |> Enum.reject(fn [_, v] -> is_nil(v) end) |> List.last() || [nil, nil]

  # ---- the series catalog ----------------------------------------------------------------------------------------

  @doc """
  Metrics of `env_id` seen since `f.since` (ms, default 7 days ago), by name: `{:ok, [%{metric, kind, unit,
  series, monitors, last_seen, catalog}]}` (at most 1000; `q` a case-insensitive name substring, `monitor_ids` only
  their series; `catalog` the agent catalog's entry or nil).
  """
  @spec names(String.t(), map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def names(env_id, f, opts \\ []) do
    with {:ok, ed} <- ed(env_id, opts),
         {:ok, mons} <- uuids(f[:monitor_ids]),
         {:ok, rows} <-
           OtelRead.run(opts, statement(:names, ed, Map.merge(f, %{monitors: mons}))) do
      by_name = Map.new(@catalog["metrics"], &{&1["name"], &1})

      {:ok,
       for [m, kind, unit, n, mons, last] <- rows do
         %{
           metric: m,
           kind: kind,
           unit: unit,
           series: Rollup.int(n),
           monitors: Rollup.int(mons),
           last_seen: Rollup.int(last),
           catalog: by_name[m]
         }
       end}
    end
  end

  @doc """
  Label keys of `env_id`'s series (of `f.metric` when given), or with `f.label` that label's values (at most 1000,
  `q` a case-insensitive substring of the value): `{:ok, [String.t()]}`.
  """
  @spec labels(String.t(), map(), keyword()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def labels(env_id, f, opts \\ []) do
    kind = if f[:label], do: :label_values, else: :label_keys

    with {:ok, ed} <- ed(env_id, opts),
         {:ok, mons} <- uuids(f[:monitor_ids]),
         {:ok, rows} <- OtelRead.run(opts, statement(kind, ed, Map.merge(f, %{monitors: mons}))) do
      keys = Enum.map(rows, &hd/1)

      # `monitor` is the monitor itself (krm_series keeps it as monitor_id); the catalog lists it as a label too
      {:ok, if(kind == :label_keys, do: Enum.uniq(["monitor" | keys]), else: keys)}
    end
  end

  @doc """
  Series of `env_id` from the series catalog, ordered by monitor and hash, paged: `f.metric`, `monitor_ids`,
  `labels` (`%{key => value}`), `since` (ms, default 7 days ago), `limit` (default 100, ≤ 1000), `after` (the
  previous page's `next`). `{:ok, %{series: [%{monitor_id, monitor, metric, series_hash, labels, kind, unit,
  first_seen, last_seen}], next}}`.
  """
  @spec series(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def series(env_id, f, opts \\ []) do
    limit = if is_integer(f[:limit]) and f[:limit] > 0, do: min(f[:limit], 1000), else: 100

    with {:ok, ed} <- ed(env_id, opts),
         {:ok, mons} <- uuids(f[:monitor_ids]),
         {:ok, cursor} <- cursor(f[:after]),
         {:ok, rows} <-
           OtelRead.run(
             opts,
             statement(
               :series,
               ed,
               Map.merge(f, %{monitors: mons, cursor: cursor, limit: limit + 1})
             )
           ) do
      names = names_of(env_id)
      kept = Enum.take(rows, limit)
      page = Enum.map(kept, &series_row(&1, names))
      next = if length(rows) > limit, do: encode_cursor(List.last(kept))
      {:ok, %{series: page, next: next}}
    end
  end

  defp series_row([mon, hash, metric, labels, kind, unit, first, last], names) do
    id = monitor_id(mon)

    %{
      monitor_id: id,
      monitor: names[id],
      metric: metric,
      series_hash: hash,
      labels: decode(labels),
      kind: kind,
      unit: unit,
      first_seen: Rollup.int(first),
      last_seen: Rollup.int(last)
    }
  end

  defp cursor(nil), do: {:ok, nil}

  defp cursor(s) when is_binary(s) do
    with {:ok, raw} <- Base.url_decode64(s, padding: false),
         [mon, hash] <- String.split(raw, "|"),
         {:ok, _} <- Ecto.UUID.cast(mon),
         {h, ""} <- Integer.parse(hash) do
      {:ok, {mon, h}}
    else
      _ -> {:error, Error.new(:invalid_input, "after is not a series cursor")}
    end
  end

  defp encode_cursor([mon, hash | _]), do: Base.url_encode64("#{mon}|#{hash}", padding: false)

  # ---- shaped tables ---------------------------------------------------------------------------------------------

  @doc """
  One Nodes page tab (`kind`: `processes`, `containers`, `runtimes`, `checks`) of `env_id`: the newest raw value of each
  matching series within `f.lookback_ms` (default 5 minutes) before `f.now`, one row per monitor and key labels:
  `{:ok, %{rows: [%{monitor_id, monitor, key, labels, ts, metrics: %{metric => value}}], truncated}}`, at most
  `f.limit` (default 200, ≤ 2000) rows. `f.monitor_ids` narrows.
  """
  @spec table(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def table(env_id, kind, f, opts \\ []) do
    now = f[:now] || System.os_time(:millisecond)
    since = now - (f[:lookback_ms] || @latest_lookback_ms)
    limit = min(f[:limit] || 200, 2000)

    with {match, keys} <- Map.get(@tables, kind, :error),
         {:ok, ed} <- ed(env_id, opts),
         {:ok, mons} <- uuids(f[:monitor_ids]),
         {:ok, rows} <-
           OtelRead.run(
             opts,
             statement(:table, ed, %{match: match, monitors: mons, since: since})
           ) do
      names = names_of(env_id)
      out = rows |> shape(keys, names) |> join_targets(kind)

      # the SQL keeps one row per series; at the cap some series (and so whole metrics) are missing
      truncated = length(out) > limit or length(rows) >= @max_rows
      {:ok, %{rows: Enum.take(out, limit), truncated: truncated}}
    else
      :error -> {:error, Error.new(:invalid_input, "kind is one of #{Enum.join(tables(), ", ")}")}
      e -> e
    end
  end

  defp shape(rows, keys, names) do
    rows
    # one row per series: its newest point
    |> Enum.group_by(fn [metric, mon, hash | _] -> {metric, mon, hash} end)
    |> Enum.map(fn {{metric, mon, _hash}, [[_, _, _, labels, ts, value]]} ->
      {metric, monitor_id(mon), decode(labels), Rollup.int(ts), Rollup.num(value)}
    end)
    |> Enum.group_by(fn {_m, id, labels, _ts, _v} -> {id, Map.new(keys, &{&1, labels[&1]})} end)
    |> Enum.map(fn {{id, key}, members} ->
      %{
        monitor_id: id,
        monitor: names[id],
        key: key,
        labels: members |> Enum.map(&elem(&1, 2)) |> Enum.reduce(%{}, &Map.merge/2),
        ts: members |> Enum.map(&elem(&1, 3)) |> Enum.max(),
        metrics: Map.new(members, fn {m, _, _, _, v} -> {m, v} end)
      }
    end)
    |> Enum.sort_by(&{&1.monitor || "", Enum.map(keys, fn k -> to_string(&1.key[k]) end)})
  end

  # what KRM says of a target or read from its endpoint has no pid: with one process it belongs to that one, with
  # several `krm.runtime.up` goes to each and the rest stays a row of its own
  defp join_targets(rows, "runtimes") do
    {loose, rows} = Enum.split_with(rows, &(&1.key["process.pid"] == nil))
    group = &{&1.monitor_id, &1.key["runtime"], &1.key["target"]}
    loose = Map.new(loose, &{group.(&1), &1})
    counts = Enum.frequencies_by(rows, group)

    joined =
      Enum.map(rows, fn row ->
        extra = Map.get(loose, group.(row), %{metrics: %{}}).metrics
        extra = if counts[group.(row)] == 1, do: extra, else: Map.take(extra, ["krm.runtime.up"])
        %{row | metrics: Map.merge(extra, row.metrics)}
      end)

    left =
      for {g, row} <- loose,
          counts[g] == nil or
            (counts[g] > 1 and map_size(Map.delete(row.metrics, "krm.runtime.up")) > 0),
          do: row

    Enum.sort_by(
      joined ++ left,
      &{&1.monitor || "", &1.key["target"] || "", &1.key["process.pid"] || ""}
    )
  end

  defp join_targets(rows, _kind), do: rows

  # ---- insights --------------------------------------------------------------------------------------------------

  @doc """
  Checks a stored `krm_metric` insight query (26 §15.1): `kind`, `metric` (required), `monitors` (refs),
  `filters` (`[%{key, value}]` label filters), `group_by` (label keys or `monitor`), `group_agg`, `aggregation`
  (`Ket.Krm.Read.aggs/0`), `interval` (`minute`, `hour`, `day`), `range` (`1h`, `24h`, `7d`, `30d`, `90d`), `viz`.
  """
  @spec check_insight(map()) :: {:ok, map()} | {:error, Error.t()}
  def check_insight(q) when is_map(q) do
    q = q |> Jason.encode!() |> Jason.decode!()

    checks = [
      {map_size(Map.drop(q, @insight_keys)) == 0,
       "a KRM metric insight takes #{Enum.join(@insight_keys, ", ")}"},
      {metric?(q["metric"]), "metric is the metric name"},
      {opt?(q["aggregation"], &(&1 in Read.aggs())),
       "aggregation is one of #{Enum.join(Read.aggs(), ", ")}"},
      {opt?(q["group_agg"], &(&1 in Read.group_aggs())),
       "group_agg is one of #{Enum.join(Read.group_aggs(), ", ")}"},
      {opt?(q["interval"], &Map.has_key?(@intervals, &1)), "interval is minute, hour or day"},
      {opt?(q["range"], &Map.has_key?(@ranges, &1)), "range is 1h, 24h, 7d, 30d or 90d"},
      {opt?(q["monitors"], &strings?(&1, 100)),
       "monitors is a list of monitor ids, names or globs"},
      {opt?(q["group_by"], &strings?(&1, 10)), "group_by is a list of at most 10 label keys"},
      {opt?(q["filters"], &filters?/1), "filters is a list of at most 20 {key, value} strings"},
      {opt?(q["viz"], &is_map/1), "viz is an object"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, q}
      {_, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  def check_insight(_q), do: {:error, Error.new(:invalid_input, "query must be an object")}

  defp opt?(nil, _check), do: true
  defp opt?(v, check), do: check.(v)

  defp strings?(l, max),
    do: is_list(l) and length(l) <= max and Enum.all?(l, &(is_binary(&1) and &1 != ""))

  defp filters?(fs),
    do:
      is_list(fs) and length(fs) <= 20 and
        Enum.all?(fs, &(is_map(&1) and is_binary(&1["key"]) and is_binary(&1["value"])))

  @doc """
  Runs a `krm_metric` insight query over `[from, to)` (DateTime): `{:ok, trends_result}`. The interval is the
  query's, coarsened when the window would hold more than 1500 buckets, else picked from the window.
  """
  @spec insight(String.t(), map(), {DateTime.t(), DateTime.t()}, keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def insight(env_id, q, {from, to}, opts \\ []) do
    started = System.monotonic_time(:millisecond)
    span = max(DateTime.diff(to, from), 1)
    interval = pick_interval(q["interval"], span)

    spec = %{
      metric: q["metric"],
      monitors: q["monitors"],
      labels: Map.new(q["filters"] || [], &{&1["key"], &1["value"]}),
      group_by: q["group_by"],
      group_agg: q["group_agg"],
      agg: q["aggregation"] || "avg",
      step: @intervals[interval],
      from: DateTime.to_unix(from, :millisecond),
      to: DateTime.to_unix(to, :millisecond)
    }

    with {:ok, res} <- query(env_id, spec, opts),
         do: {:ok, trends(res, Map.merge(spec, %{interval: interval, started: started}))}
  end

  @doc "The window of a stored range (`1h` … `90d`, default a day) in seconds."
  def range_s(range), do: Map.get(@ranges, range, 86_400)

  defp pick_interval(i, span) do
    if i && span / @intervals[i] <= 1500, do: i, else: auto(span)
  end

  defp auto(s) when s <= 6 * 3600, do: "minute"
  defp auto(s) when s <= 7 * 86_400, do: "hour"
  defp auto(_s), do: "day"

  @doc """
  A query result in the trends shape (`kind: "trends"`, `series[].data[]` of `%{bucket, ts, value}`): one series per
  result series, labelled by its monitor and labels. `spec`: `metric`, `agg`, `step`, `from` / `to` (ms),
  `interval`, `started` (monotonic ms).
  """
  @spec trends(map(), map()) :: map()
  def trends(res, spec) do
    step = spec.step
    first = div(spec.from, 1000) - rem(div(spec.from, 1000), step)
    buckets = Enum.to_list(first..max(first, div(spec.to, 1000) - 1)//step)

    series =
      res.series
      |> Enum.with_index()
      |> Enum.map(fn {s, i} ->
        pts = Map.new(s.points, fn [ts, v] -> {div(ts, 1000), v} end)

        data =
          for b <- buckets,
              do: %{
                bucket: DateTime.to_iso8601(DateTime.from_unix!(b)),
                ts: b,
                value: Map.get(pts, b)
              }

        values = for %{value: v} when is_number(v) <- data, do: v

        %{
          series: i,
          label: label(s, spec.metric),
          event: spec.metric,
          math: spec.agg,
          breakdown: breakdown(s),
          total: total(spec.agg, values),
          data: data
        }
      end)

    %{
      kind: "trends",
      interval: spec[:interval] || "minute",
      timezone: "UTC",
      series: series,
      formula: nil,
      compare: nil,
      meta: %{
        query_ms: System.monotonic_time(:millisecond) - (spec[:started] || 0),
        cached: false,
        truncated: res[:truncated] || false
      }
    }
  end

  defp label(s, metric) do
    parts =
      [s[:monitor] | s.labels |> Enum.sort() |> Enum.map(fn {k, v} -> "#{k}=#{v}" end)]
      |> Enum.reject(&(&1 in [nil, ""]))

    if parts == [], do: metric, else: Enum.join(parts, " ")
  end

  defp breakdown(s) do
    b = s.labels |> Enum.sort() |> Enum.map_join(",", fn {_k, v} -> v end)
    b = Enum.join(Enum.reject([s[:monitor], b], &(&1 in [nil, ""])), ",")
    if b == "", do: nil, else: b
  end

  defp total(_agg, []), do: nil
  defp total(agg, vs) when agg in ~w(sum count increase), do: Enum.sum(vs)
  defp total("max", vs), do: Enum.max(vs)
  defp total("min", vs), do: Enum.min(vs)
  defp total("last", vs), do: List.last(vs)
  defp total(_agg, vs), do: Enum.sum(vs) / length(vs)

  # ---- the query builder preset ----------------------------------------------------------------------------------

  @doc """
  The query builder state of the "Node metrics" source preset (26 §15.1): one metric (`metric`) at a resolution
  (`raw` from `krm_samples`, else `1m`, `1h` or `1d` from `krm_rollups`), optionally of some monitors (`krm_` ids),
  over the last `hours` (default 24), bucketed by `unit` (default by the resolution) and grouped by monitor, with
  avg, min and max. Label filters are not part of the state: the builder has no map access, so a series' labels
  narrow through `krm_metric` insights or KetQL (`labels['mountpoint'] = '/'`).
  """
  @spec preset(map()) :: {:ok, map()} | {:error, Error.t()}
  def preset(p) do
    res = p[:resolution] || "1m"
    hours = p[:hours] || 24

    checks = [
      {metric?(p[:metric]), "metric is the metric name"},
      {Map.has_key?(@resolutions, res), "resolution is raw, 1m, 1h or 1d"},
      {is_integer(hours) and hours in 1..8760, "hours is 1..8760"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, preset_state(p[:metric], res, p[:monitor_ids] || [], hours, p[:unit])}
      {_, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  defp metric?(m), do: is_binary(m) and byte_size(m) in 1..255

  defp preset_state(metric, res, monitors, hours, unit) do
    {src, avg, min, max, extra} =
      if res == "raw",
        do: {"krm_samples", "value", "value", "value", []},
        else:
          {"krm_rollups", "v_avg", "v_min", "v_max",
           [%{"ref" => "krm_rollups.res", "op" => "eq", "value" => @resolutions[res]}]}

    col = &"#{src}.#{&1}"
    unit = unit || bucket_unit(res, hours)

    mons =
      if monitors == [],
        do: [],
        else: [%{"ref" => col.("monitor_id"), "op" => "in", "value" => monitors}]

    %{
      "source" => src,
      "filters" => %{
        "all" =>
          [
            %{"ref" => col.("metric"), "op" => "eq", "value" => metric},
            %{
              "ref" => col.("timestamp"),
              "op" => "in_last",
              "value" => %{"n" => hours, "unit" => "hour"}
            }
          ] ++ extra ++ mons
      },
      "summarize" => %{
        "measures" => [
          %{"fn" => "avg", "ref" => col.(avg), "as" => "avg"},
          %{"fn" => "min", "ref" => col.(min), "as" => "min"},
          %{"fn" => "max", "ref" => col.(max), "as" => "max"}
        ],
        "group_by" => [%{"ref" => col.("monitor_id")}],
        "bucket" => %{"ref" => col.("timestamp"), "unit" => unit}
      },
      # the bucket's output column is named by its unit
      "sort" => [%{"ref" => unit, "dir" => "asc"}],
      "limit" => 10_000,
      "viz" => %{"type" => "line"}
    }
  end

  defp bucket_unit("1d", _hours), do: "day"
  defp bucket_unit("1h", _hours), do: "hour"
  defp bucket_unit(_res, hours) when hours > 72, do: "hour"
  defp bucket_unit(_res, _hours), do: "minute"

  # ---- statements ------------------------------------------------------------------------------------------------

  @doc """
  The statement (`%{sql, params, settings}`) of `:names`, `:label_keys`, `:label_values`, `:series` or `:table` for
  `{env_uuid, database}` and the read's filters (`monitors` a list of UUIDs or nil).
  """
  @spec statement(atom(), {String.t(), String.t()}, map()) :: map()
  def statement(:names, {env, db}, f) do
    d = Analytics.dialect()
    {conds, params} = common(f)

    {q, params} =
      if f[:q] in [nil, ""],
        do: {conds, params},
        else:
          {conds ++ ["positionCaseInsensitiveUTF8(metric, {q:String}) > 0"],
           Map.put(params, "q", f[:q])}

    sql = """
    SELECT metric, any(kind), any(unit), #{d.uniq("series_hash", :exact, nil)}, #{d.uniq("monitor_id", :exact, nil)},
           toUnixTimestamp64Milli(max(last_seen))
    FROM #{db}.krm_series
    WHERE #{where(q)}
    GROUP BY metric ORDER BY metric LIMIT 1000
    """

    stmt(sql, Map.merge(params, %{"env" => env}))
  end

  def statement(:label_keys, {env, db}, f) do
    {conds, params} = common(f)

    sql = """
    SELECT DISTINCT k FROM #{db}.krm_series #{Analytics.dialect().array_join("mapKeys(labels)", "k")}
    WHERE #{where(conds)}
    ORDER BY k LIMIT 1000
    """

    stmt(sql, Map.merge(params, %{"env" => env}))
  end

  def statement(:label_values, {env, db}, f) do
    {conds, params} = common(f)
    v = Read.label_expr("lk")

    {conds, params} =
      if f[:q] in [nil, ""],
        do: {conds, params},
        else:
          {conds ++ ["positionCaseInsensitiveUTF8(#{v}, {q:String}) > 0"],
           Map.put(params, "q", f[:q])}

    sql = """
    SELECT DISTINCT #{v} AS v FROM #{db}.krm_series
    WHERE #{where(conds ++ ["#{v} != ''"])}
    ORDER BY v LIMIT 1000
    """

    stmt(sql, Map.merge(params, %{"env" => env, "lk" => f[:label]}))
  end

  def statement(:series, {env, db}, f) do
    {conds, params} = common(f)
    {conds, params} = label_conds(f[:labels], conds, params)

    {conds, params} =
      case f[:cursor] do
        {mon, hash} ->
          {conds ++
             [
               "(monitor_id > {cm:UUID} OR (monitor_id = {cm:UUID} AND series_hash > {ch:UInt64}))"
             ], Map.merge(params, %{"cm" => mon, "ch" => hash})}

        nil ->
          {conds, params}
      end

    sql = """
    SELECT toString(monitor_id), toString(series_hash), metric, toJSONString(labels), kind, unit,
           toUnixTimestamp64Milli(first_seen), toUnixTimestamp64Milli(last_seen)
    FROM #{Analytics.dialect().final("#{db}.krm_series")}
    WHERE #{where(conds)}
    ORDER BY monitor_id, series_hash LIMIT {limit:UInt32}
    """

    stmt(sql, Map.merge(params, %{"env" => env, "limit" => f[:limit] || 101}))
  end

  def statement(:table, {env, db}, f) do
    {conds, params} = monitor_conds(f[:monitors], [], %{})

    {match, params} =
      case f.match do
        {:prefix, p} -> {"metric LIKE {pat:String}", Map.put(params, "pat", p <> "%")}
        {:label, k} -> {"indexOf(mapKeys(labels), {lk:String}) > 0", Map.put(params, "lk", k)}
      end

    d = Analytics.dialect()

    sql = """
    SELECT metric, toString(monitor_id), toString(series_hash), #{d.arg_max("toJSONString(labels)", "ts", nil)},
           toUnixTimestamp64Milli(max(ts)), #{d.arg_max("value", "ts", nil)}
    FROM #{Analytics.dialect().final("#{db}.krm_samples")}
    WHERE #{where(["ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')", match | conds])}
    GROUP BY metric, monitor_id, series_hash
    ORDER BY metric, monitor_id, series_hash
    LIMIT #{@max_rows}
    """

    stmt(sql, Map.merge(params, %{"env" => env, "since" => f.since}))
  end

  # env, optional metric, monitors, since (default 7 days) of the series-catalog reads
  defp common(f) do
    since = f[:since] || System.os_time(:millisecond) - 7 * 86_400_000
    conds = ["last_seen >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')"]

    {conds, params} =
      if f[:metric] in [nil, ""],
        do: {conds, %{"since" => since}},
        else: {conds ++ ["metric = {metric:String}"], %{"since" => since, "metric" => f[:metric]}}

    monitor_conds(f[:monitors], conds, params)
  end

  defp monitor_conds([_ | _] = ms, conds, params) do
    names = for i <- 0..(length(ms) - 1), do: "{mon#{i}:UUID}"

    {conds ++ ["monitor_id IN (#{Enum.join(names, ", ")})"],
     Map.merge(params, ms |> Enum.with_index() |> Map.new(fn {m, i} -> {"mon#{i}", m} end))}
  end

  defp monitor_conds(_ms, conds, params), do: {conds, params}

  defp label_conds(labels, conds, params) do
    (labels || %{})
    |> Enum.sort()
    |> Enum.with_index()
    |> Enum.reduce({conds, params}, fn {{k, v}, i}, {cs, ps} ->
      {cs ++ [Read.label_expr("lk#{i}") <> " = {lv#{i}:String}"],
       Map.merge(ps, %{"lk#{i}" => to_string(k), "lv#{i}" => v})}
    end)
  end

  defp where(conds), do: Enum.join(["env_id = {env:UUID}" | conds], " AND ")

  defp stmt(sql, params), do: %{sql: sql, params: params, settings: []}

  # ---- helpers ---------------------------------------------------------------------------------------------------

  defp ed(env_id, opts) do
    with {:ok, env} <- uuid(env_id, "env"),
         {:ok, db} <- OtelRead.database(opts),
         do: {:ok, {env, db}}
  end

  defp uuids(nil), do: {:ok, nil}

  defp uuids(ids) when is_list(ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case uuid(id, "krm") do
        {:ok, u} -> {:cont, {:ok, acc ++ [u]}}
        e -> {:halt, e}
      end
    end)
  end

  defp uuid(id, prefix) do
    with {:ok, bin} <- Ket.ID.decode(id, prefix), {:ok, u} <- Ecto.UUID.load(bin) do
      {:ok, u}
    else
      _ -> {:error, Error.new(:invalid_id, "invalid #{prefix}_ id")}
    end
  end

  defp monitor_id(uuid), do: Ket.ID.encode("krm", Ecto.UUID.dump!(uuid))

  defp decode(nil), do: %{}
  defp decode(s) when is_binary(s), do: Jason.decode!(s)
  defp decode(m) when is_map(m), do: m
end
