defmodule Ket.Otel.Metrics do
  @moduledoc """
  Reads of `otel_metrics` (12 §6.4, #237): `names/3` (the metrics an environment received, with their kind, unit,
  services and attribute keys) and `query/3` (one metric as time series, the `otel_metric` insight source). The
  result of `query/3` has the trends shape (`kind: "trends"`, `series[].data[]` of `%{bucket, ts, value}`), so
  insight charts and dashboard tiles draw it as they draw a trend.

  Aggregations: `avg`, `sum`, `min`, `max`, `count` (data points; observations for histograms and summaries),
  `last` (the newest point), `p50` / `p90` / `p99` (over the points' values) and `increase` (for a cumulative sum:
  each series' rise within the bucket, summed over series; a delta sum just sums). For a histogram or summary the
  point value is its mean (`sum / count`), and `sum` / `count` / `min` / `max` read its own fields.
  `group_by` takes a point attribute key or `service.name`; at most 10 series, the largest first.

  Statements are ClickHouse-flavoured and run on every analytics backend (`Ket.Otel.Read.run/2`);
  `statement/3` builds them for the goldens.
  """

  alias Ket.Analytics
  alias Ket.Error
  alias Ket.Otel.Read

  @aggregations ~w(avg sum min max count last p50 p90 p99 increase)
  @intervals %{"minute" => 60, "hour" => 3600, "day" => 86_400}
  @max_buckets 1500
  @max_series 10
  @hist ~w(histogram exp_histogram summary)

  @doc "The aggregations `query/3` takes."
  def aggregations, do: @aggregations

  @doc "The intervals `query/3` takes."
  def intervals, do: Map.keys(@intervals)

  @doc """
  Metrics of `env_id` seen since `filters.since` (DateTime, default 7 days ago), by name: `{:ok, [%{name, kind,
  unit, temporality, monotonic, services, series, last_seen, attribute_keys}]}` (at most 1000; `q` filters by a
  case-insensitive name substring).
  """
  @spec names(String.t(), map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def names(env_id, filters, opts \\ []) do
    since = filters[:since] || DateTime.add(DateTime.utc_now(), -7, :day)

    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- Read.database(opts),
         {:ok, rows} <-
           Read.run(opts, statement(:names, {env, db}, %{since: since, q: filters[:q]})),
         {:ok, keys} <-
           Read.run(opts, statement(:keys, {env, db}, %{since: since, q: filters[:q]})) do
      keys = Enum.group_by(keys, &hd/1, &List.last/1)
      {:ok, Enum.map(rows, &name_row(&1, keys))}
    end
  end

  defp name_row([name, kind, unit, temporality, monotonic, services, series, last], keys) do
    %{
      name: name,
      kind: kind,
      unit: unit,
      temporality: temporality(temporality),
      monotonic: monotonic == 1,
      services: Enum.sort(services),
      series: series,
      last_seen: DateTime.from_unix!(last, :millisecond),
      attribute_keys: keys |> Map.get(name, []) |> Enum.sort()
    }
  end

  defp temporality(1), do: "delta"
  defp temporality(2), do: "cumulative"
  defp temporality(_), do: nil

  @doc """
  One metric of `env_id` as series. `spec`: `name` (required), `aggregation` (default `avg`), `group_by`,
  `filters` (`[%{key, value}]`, point attributes that must equal; key `service.name` is the service), `from` / `to`
  (DateTime, required), `interval` (`minute`, `hour`, `day`; default by the range). `{:ok, trends_result}`.
  """
  @spec query(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def query(env_id, spec, opts \\ []) do
    started = System.monotonic_time(:millisecond)

    with {:ok, spec} <- check(spec),
         {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- Read.database(opts),
         {:ok, shape} <- shape(opts, {env, db}, spec),
         {:ok, rows} <- Read.run(opts, statement(:query, {env, db}, Map.merge(spec, shape))) do
      {:ok, result(rows, spec, System.monotonic_time(:millisecond) - started)}
    end
  end

  @doc "Checks and normalizes a metric query spec (the `otel_metric` insight's stored form uses the same keys)."
  @spec check(map()) :: {:ok, map()} | {:error, Error.t()}
  def check(spec),
    do: spec |> Map.new(fn {k, v} -> {to_string(k), v} end) |> validate() |> with_range()

  defp validate(spec) do
    agg = spec["aggregation"] || "avg"
    group = spec["group_by"]

    checks = [
      {text?(spec["name"], 1), "name is the metric name"},
      {agg in @aggregations, "aggregation is one of #{Enum.join(@aggregations, ", ")}"},
      {group == nil or text?(group, 0), "group_by is an attribute key"},
      {valid_filters?(spec["filters"]), "filters is a list of at most 20 {key, value} strings"},
      {spec["interval"] in [nil | Map.keys(@intervals)], "interval is minute, hour or day"}
    ]

    case Enum.find(checks, fn {ok, _} -> not ok end) do
      {_, message} ->
        bad(message)

      nil ->
        {:ok,
         %{
           name: spec["name"],
           aggregation: agg,
           group_by: blank(group),
           filters:
             for(f <- spec["filters"] || [], do: {f["key"] || f[:key], f["value"] || f[:value]}),
           from: time(spec["from"]),
           to: time(spec["to"]),
           interval: spec["interval"]
         }}
    end
  end

  defp text?(v, min), do: is_binary(v) and byte_size(v) in min..255

  defp time(%DateTime{} = t), do: t

  defp time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> t
      _ -> nil
    end
  end

  defp time(_), do: nil

  defp with_range({:ok, %{from: %DateTime{} = from, to: %DateTime{} = to} = s}) do
    span = DateTime.diff(to, from)

    # an interval too fine for the window (a stored insight on a long dashboard range) gives way to the window's own
    interval =
      if s.interval && span / @intervals[s.interval] <= @max_buckets,
        do: s.interval,
        else: auto(span)

    cond do
      DateTime.compare(to, from) != :gt -> bad("to is after from")
      span / @intervals[interval] > @max_buckets -> bad("more than #{@max_buckets} daily buckets")
      true -> {:ok, %{s | interval: interval}}
    end
  end

  defp with_range({:ok, _s}), do: bad("from and to are timestamps")
  defp with_range(error), do: error

  defp auto(seconds) when seconds <= 6 * 3600, do: "minute"
  defp auto(seconds) when seconds <= 7 * 86_400, do: "hour"
  defp auto(_seconds), do: "day"

  defp valid_filters?(nil), do: true

  defp valid_filters?(fs) when is_list(fs) and length(fs) <= 20,
    do:
      Enum.all?(fs, fn f ->
        is_map(f) and is_binary(f["key"] || f[:key]) and is_binary(f["value"] || f[:value])
      end)

  defp valid_filters?(_fs), do: false

  # the metric's kind and temporality in the range decide the value expression
  defp shape(opts, ed, spec) do
    case Read.run(opts, statement(:shape, ed, spec)) do
      {:ok, [[kind, temporality, n]]} when n > 0 -> {:ok, %{kind: kind, temporality: temporality}}
      {:ok, _} -> {:ok, %{kind: "gauge", temporality: 0}}
      error -> error
    end
  end

  # ---- statements ----

  @doc """
  The statement (`%{sql, params, settings}`) of `:names`, `:keys`, `:shape` or `:query` for `{env_uuid,
  database}` and the read's arguments (`:query` takes the checked spec merged with its `kind` and `temporality`).
  """
  @spec statement(atom(), {String.t(), String.t()}, map()) :: map()
  def statement(:names, {env, db}, %{since: since} = f) do
    {q, params} = name_filter(f[:q])

    sql = """
    SELECT name, any(kind), any(unit), any(temporality), any(monotonic), groupUniqArray(20)(service_name),
           #{Analytics.dialect().uniq("series_hash", :exact, nil)}, toUnixTimestamp64Milli(max(ts))
    FROM #{db}.otel_metrics
    WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')#{q}
    GROUP BY name ORDER BY name LIMIT 1000
    """

    stmt(sql, Map.merge(params, %{"env" => env, "since" => ms(since)}))
  end

  def statement(:keys, {env, db}, %{since: since} = f) do
    {q, params} = name_filter(f[:q])

    sql = """
    SELECT DISTINCT name, k FROM #{db}.otel_metrics #{Analytics.dialect().array_join("mapKeys(attrs)", "k")}
    WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')#{q}
    ORDER BY name, k LIMIT 10000
    """

    stmt(sql, Map.merge(params, %{"env" => env, "since" => ms(since)}))
  end

  def statement(:shape, {env, db}, spec) do
    sql = """
    SELECT any(kind), any(temporality), count() FROM #{db}.otel_metrics
    WHERE env_id = {env:UUID} AND name = {name:String}
      AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
    """

    stmt(sql, %{"env" => env, "name" => spec.name, "from" => ms(spec.from), "to" => ms(spec.to)})
  end

  def statement(:query, {env, db}, spec) do
    {conds, params} = point_filters(spec.filters)
    {group, params} = group_expr(spec.group_by, params)
    step = @intervals[spec.interval]

    where =
      Enum.join(
        [
          "env_id = {env:UUID}",
          "name = {name:String}",
          "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
          "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')" | conds
        ],
        " AND "
      )

    bucket = "intDiv(toUnixTimestamp(ts), {step:UInt32}) * {step:UInt32}"

    sql =
      if spec.aggregation == "increase" and spec.temporality == 2 do
        """
        SELECT b, g, sum(d) AS v FROM (
          SELECT #{bucket} AS b, #{group} AS g, series_hash, max(value) - min(value) AS d
          FROM #{db}.otel_metrics WHERE #{where}
          GROUP BY b, g, series_hash
        ) AS t
        GROUP BY b, g ORDER BY g, b
        """
      else
        """
        SELECT #{bucket} AS b, #{group} AS g, #{value_expr(spec.aggregation, spec.kind)} AS v
        FROM #{db}.otel_metrics WHERE #{where}
        GROUP BY b, g ORDER BY g, b
        """
      end

    stmt(
      sql,
      Map.merge(params, %{
        "env" => env,
        "name" => spec.name,
        "from" => ms(spec.from),
        "to" => ms(spec.to),
        "step" => step
      })
    )
  end

  defp stmt(sql, params), do: %{sql: sql, params: params, settings: []}

  defp name_filter(nil), do: {"", %{}}
  defp name_filter(""), do: {"", %{}}
  defp name_filter(q), do: {" AND positionCaseInsensitiveUTF8(name, {q:String}) > 0", %{"q" => q}}

  defp value_expr(agg, kind) when kind in @hist do
    case agg do
      "sum" -> "sum(sum)"
      "count" -> "sum(count)"
      "min" -> "min(min)"
      "max" -> "max(max)"
      "increase" -> "sum(count)"
      _ -> "if(sum(count) > 0, sum(sum) / sum(count), 0)"
    end
  end

  @point_exprs %{
    "sum" => "sum(value)",
    "increase" => "sum(value)",
    "count" => "count()",
    "min" => "min(value)",
    "max" => "max(value)",
    "p50" => "quantile(0.5)(value)",
    "p90" => "quantile(0.9)(value)",
    "p99" => "quantile(0.99)(value)"
  }

  defp value_expr("last", _kind), do: Analytics.dialect().arg_max("value", "ts", nil)
  defp value_expr(agg, _kind), do: Map.get(@point_exprs, agg, "avg(value)")

  defp group_expr(nil, params), do: {"''", params}
  defp group_expr("service.name", params), do: {"service_name", params}

  defp group_expr(key, params), do: {attr("gk"), Map.put(params, "gk", key)}

  defp point_filters(filters) do
    filters
    |> Enum.with_index()
    |> Enum.reduce({[], %{}}, fn
      {{"service.name", v}, i}, {cs, p} ->
        {cs ++ ["service_name = {fv#{i}:String}"], Map.put(p, "fv#{i}", v)}

      {{k, v}, i}, {cs, p} ->
        {cs ++ [attr("fk#{i}") <> " = {fv#{i}:String}"],
         Map.merge(p, %{"fk#{i}" => k, "fv#{i}" => v})}
    end)
  end

  defp attr(name), do: "coalesce(mapValues(attrs)[indexOf(mapKeys(attrs), {#{name}:String})], '')"

  # ---- result ----

  defp result(rows, spec, query_ms) do
    step = @intervals[spec.interval]
    from = ms(spec.from) |> div(1000) |> then(&(&1 - rem(&1, step)))
    to = ms(spec.to) |> div(1000)
    buckets = Enum.to_list(from..max(from, to - 1)//step)

    series =
      rows
      |> Enum.group_by(&Enum.at(&1, 1), fn [b, _g, v] -> {trunc(b), num(v)} end)
      |> Enum.map(fn {g, points} -> {g, Map.new(points)} end)
      |> Enum.sort_by(fn {g, pts} ->
        {-(pts |> Map.values() |> Enum.map(&abs(&1 || 0)) |> Enum.sum()), g}
      end)
      |> Enum.take(@max_series)
      |> Enum.with_index()
      |> Enum.map(fn {{g, pts}, i} -> series(i, g, pts, buckets, spec) end)

    %{
      kind: "trends",
      interval: spec.interval,
      timezone: "UTC",
      series: series,
      formula: nil,
      compare: nil,
      meta: %{query_ms: query_ms, cached: false}
    }
  end

  defp series(i, g, pts, buckets, spec) do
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
      label: if(spec.group_by, do: if(g == "", do: "(none)", else: g), else: spec.name),
      event: spec.name,
      math: spec.aggregation,
      breakdown: if(spec.group_by, do: g),
      total: total(spec.aggregation, values),
      data: data
    }
  end

  # a total that means something for the aggregation: sums add up, the rest is their mean
  defp total(_agg, []), do: nil
  defp total(agg, vs) when agg in ~w(sum count increase), do: Enum.sum(vs)
  defp total("max", vs), do: Enum.max(vs)
  defp total("min", vs), do: Enum.min(vs)
  defp total("last", vs), do: List.last(vs)
  defp total(_agg, vs), do: Enum.sum(vs) / length(vs)

  defp num(nil), do: nil
  defp num(v) when is_number(v), do: v
  defp num(%Decimal{} = d), do: Decimal.to_float(d)

  defp num(v) when is_binary(v) do
    case Float.parse(v) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp blank(""), do: nil
  defp blank(v), do: v

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}

  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

  defp env_uuid(env_id) do
    with {:ok, bin} <- Ket.ID.decode(env_id, "env"), {:ok, uuid} <- Ecto.UUID.load(bin) do
      {:ok, uuid}
    else
      _ -> {:error, Error.new(:invalid_id, "invalid environment id")}
    end
  end
end
