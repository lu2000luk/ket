defmodule Ket.Obs.ES.Aggs do
  @moduledoc """
  Elasticsearch aggregations (21 §5.3.5) over an index's table, nested at most two bucket levels deep:
  `date_histogram` (`fixed_interval`, `calendar_interval`, the legacy `interval`, `min_doc_count`,
  `extended_bounds`, `format`), `histogram`, `terms` (`size` ≤ 1000, `order` by `_count`, `_key` or a metric
  sub-aggregation, `min_doc_count`, `missing`), `filters`, `range`, and the metrics `avg`, `sum`, `min`, `max`,
  `value_count`, `cardinality` (approximate), `percentiles`, `stats` and `top_hits` (size ≤ 100).

  Each bucket level is one grouped statement (`count()` and the level's metrics per key); `filters` and `range`
  run one statement per bucket with the bucket's condition added, and `top_hits` one `LIMIT n BY` statement.
  More than 65 536 rows in a statement is a `too_many_buckets_exception`. `parse/2` validates the request,
  `run/3` answers the `aggregations` object; the caller passes `run` (a statement to rows) and the base
  condition. Errors are thrown as `{:es, type, reason}`.
  """

  alias Ket.Obs.ES.Query

  @buckets ~w(date_histogram histogram terms filters range)
  @metrics ~w(avg sum min max value_count cardinality percentiles stats top_hits)
  @max_rows 65_536
  @calendar %{
    "minute" => "minute",
    "1m" => "minute",
    "hour" => "hour",
    "1h" => "hour",
    "day" => "day",
    "1d" => "day",
    "week" => "week",
    "1w" => "week",
    "month" => "month",
    "1M" => "month",
    "year" => "year",
    "1y" => "year"
  }

  @doc "Parses an `aggs` object into `[%{name, type, params, subs}]`; `depth` is the bucket levels above."
  @spec parse(map() | nil, non_neg_integer()) :: [map()]
  def parse(nil, _depth), do: []

  def parse(aggs, depth) when is_map(aggs) do
    Enum.map(aggs, fn {name, spec} -> one(name, spec, depth) end)
  end

  def parse(_aggs, _depth), do: Query.fail("aggregations must be an object")

  defp one(name, spec, depth) when is_map(spec) do
    subs = spec["aggs"] || spec["aggregations"]
    types = spec |> Map.drop(["aggs", "aggregations", "meta"]) |> Map.keys()

    case types do
      [type] when type in @buckets ->
        if depth >= 2, do: Query.fail("aggregations nest at most two bucket levels deep")
        %{name: name, type: type, params: spec[type], subs: parse(subs, depth + 1)}

      [type] when type in @metrics ->
        if subs, do: Query.fail("[#{type}] aggregation cannot have sub-aggregations")
        %{name: name, type: type, params: spec[type], subs: []}

      [type] ->
        Query.fail(
          "Unknown aggregation type [#{type}] did you mean one of #{Enum.join(@buckets ++ @metrics, ", ")}?"
        )

      _ ->
        Query.fail("aggregation [#{name}] names one type")
    end
  end

  defp one(name, _spec, _depth), do: Query.fail("aggregation [#{name}] must be an object")

  @doc """
  The `aggregations` object of `aggs` (parsed). `ctx`: `run` (`fn sql, params -> rows`), `from` (the FROM and
  WHERE text without conditions), `cond` (the query's condition), `st` (the compile state after it), `hits`
  (`fn select, order, limit_by -> {sql_columns, row_to_hit}` for top_hits).
  """
  @spec run([map()], map()) :: map()
  def run([], _ctx), do: %{}

  def run(aggs, ctx) do
    results = level(aggs, %{keys: [], conds: [ctx.cond]}, ctx)
    results |> Map.get({}, %{values: empty(aggs)}) |> Map.fetch!(:values)
  end

  # one bucket level: `%{key_tuple => %{doc_count, values}}` for the keys of `lv`
  defp level(aggs, lv, ctx) do
    {metric_aggs, bucket_aggs} = Enum.split_with(aggs, &(&1.type in @metrics))
    {top, metric_aggs} = Enum.split_with(metric_aggs, &(&1.type == "top_hits"))
    {exprs, st} = Enum.map_reduce(metric_aggs, ctx.st, &metric_sql/2)
    ctx = %{ctx | st: st}

    base =
      lv
      |> grouped(Enum.concat(exprs), ctx)
      |> Map.new(fn row ->
        {keys, [n | vals]} = Enum.split(row, length(lv.keys))
        {List.to_tuple(keys), %{doc_count: to_int(n), values: metric_values(metric_aggs, vals)}}
      end)

    base = Enum.reduce(top, base, &add_top_hits(&1, &2, lv, ctx))
    Enum.reduce(bucket_aggs, base, &add_bucket(&1, &2, lv, ctx))
  end

  defp grouped(lv, exprs, ctx) do
    keys = lv.keys |> Enum.with_index() |> Enum.map(fn {k, i} -> "#{k} AS k#{i}" end)

    group =
      if lv.keys == [],
        do: "",
        else: "\nGROUP BY " <> Enum.map_join(0..(length(lv.keys) - 1), ", ", &"k#{&1}")

    select = Enum.join(keys ++ ["count() AS n" | exprs], ", ")

    sql = """
    SELECT #{select}
    #{ctx.from} AND #{Enum.join(lv.conds, " AND ")}#{group}
    LIMIT #{@max_rows + 1}
    """

    rows = ctx.run.(sql, ctx.st.params)
    if length(rows) > @max_rows, do: too_many()
    rows
  end

  defp too_many,
    do:
      throw(
        {:es, :too_many_buckets_exception,
         "Trying to create too many buckets. Must be less than or equal to: [#{@max_rows}]"}
      )

  # ---- metrics ----

  defp metric_sql(%{type: type, params: p}, st) do
    {x, ftype, st} = field!(p, st)
    {metric_exprs(type, x, ftype, p), st}
  end

  defp metric_exprs(type, x, ftype, _p) when type in ~w(avg sum min max),
    do: ["#{type}(#{numeric(x, ftype)})"]

  defp metric_exprs("value_count", x, ftype, _p),
    do: [if(ftype in [:keyword, :text], do: "countIf(#{x} != '')", else: "count(#{x})")]

  defp metric_exprs("cardinality", x, _ftype, _p),
    do: [Ket.Analytics.dialect().uniq(x, :approx, nil)]

  defp metric_exprs("percentiles", x, ftype, p) do
    qs = p |> percents() |> Enum.map(&(&1 / 100))
    [Ket.Analytics.dialect().quantiles(numeric(x, ftype), qs, nil, :approx)]
  end

  defp metric_exprs("stats", x, ftype, _p) do
    nx = numeric(x, ftype)
    ["count(#{nx})", "min(#{nx})", "max(#{nx})", "avg(#{nx})", "sum(#{nx})"]
  end

  defp field!(%{"field" => f}, st) do
    case Query.field(f, st) do
      {:unmapped, st} -> {"NULL", :double, st}
      found -> found
    end
  end

  defp field!(_p, _st), do: Query.fail("aggregation needs a field")

  defp numeric(x, type) when type in [:long, :double], do: x
  defp numeric(x, :date), do: "toUnixTimestamp64Milli(#{x})"
  defp numeric("NULL", _type), do: "NULL"
  defp numeric(x, _type), do: "toFloat64OrNull(#{x})"

  defp percents(p), do: p["percents"] || [1, 5, 25, 50, 75, 95, 99]

  defp metric_values(aggs, vals) do
    {out, []} =
      Enum.reduce(aggs, {%{}, vals}, fn a, {acc, vals} ->
        n = if a.type == "stats", do: 5, else: 1
        {mine, rest} = Enum.split(vals, n)
        {Map.put(acc, a.name, render_metric(a, mine)), rest}
      end)

    out
  end

  defp render_metric(%{type: t}, [v]) when t in ["avg", "min", "max"], do: %{value: num(v)}

  defp render_metric(%{type: t}, [v]) when t in ["sum", "value_count", "cardinality"],
    do: %{value: num(v) || 0}

  defp render_metric(%{type: "percentiles", params: p}, [vs]) do
    vs = List.wrap(vs)

    values =
      p
      |> percents()
      |> Enum.with_index()
      |> Map.new(fn {pct, i} -> {Float.to_string(pct * 1.0), num(Enum.at(vs, i))} end)

    %{values: values}
  end

  defp render_metric(%{type: "stats"}, [c, mn, mx, avg, sum]),
    do: %{count: to_int(c), min: num(mn), max: num(mx), avg: num(avg), sum: num(sum) || 0}

  defp empty(aggs), do: Map.new(aggs, &{&1.name, empty_one(&1)})

  defp empty_one(%{type: t}) when t in ["avg", "min", "max"], do: %{value: nil}
  defp empty_one(%{type: t}) when t in ["sum", "value_count", "cardinality"], do: %{value: 0}

  defp empty_one(%{type: "percentiles", params: p}),
    do: %{values: Map.new(percents(p), &{Float.to_string(&1 * 1.0), nil})}

  defp empty_one(%{type: "stats"}), do: %{count: 0, min: nil, max: nil, avg: nil, sum: 0}

  defp empty_one(%{type: "top_hits"}),
    do: %{hits: %{total: %{value: 0, relation: "eq"}, max_score: nil, hits: []}}

  defp empty_one(%{type: "terms"}),
    do: %{doc_count_error_upper_bound: 0, sum_other_doc_count: 0, buckets: []}

  defp empty_one(%{type: "filters", params: p} = a) do
    case p["filters"] do
      %{} = named ->
        %{buckets: Map.new(named, fn {k, _} -> {k, Map.put(empty(a.subs), :doc_count, 0)} end)}

      list ->
        %{buckets: Enum.map(list, fn _ -> Map.put(empty(a.subs), :doc_count, 0) end)}
    end
  end

  defp empty_one(_a), do: %{buckets: []}

  # ---- top_hits ----

  defp add_top_hits(a, base, lv, ctx) do
    p = a.params || %{}
    size = p["size"] || 3
    if not is_integer(size) or size < 0 or size > 100, do: Query.fail("[top_hits] size is 0..100")
    {select, order, to_hit, st} = ctx.hits.(p, ctx.st)
    keys = lv.keys |> Enum.with_index() |> Enum.map(fn {k, i} -> "#{k} AS k#{i}" end)
    names = Enum.map_join(0..(length(lv.keys) - 1)//1, ", ", &"k#{&1}")
    limit = if lv.keys == [], do: "LIMIT #{size}", else: "LIMIT #{size} BY #{names}"
    order = if lv.keys == [], do: order, else: names <> ", " <> order

    sql = """
    SELECT #{Enum.join(keys ++ [select], ", ")}
    #{ctx.from} AND #{Enum.join(lv.conds, " AND ")}
    ORDER BY #{order} #{limit}
    """

    rows = ctx.run.(sql, st.params)

    hits =
      Enum.group_by(
        rows,
        &List.to_tuple(Enum.take(&1, length(lv.keys))),
        &to_hit.(Enum.drop(&1, length(lv.keys)))
      )

    Map.new(base, fn {k, entry} ->
      found = Map.get(hits, k, [])

      v = %{
        hits: %{total: %{value: entry.doc_count, relation: "eq"}, max_score: nil, hits: found}
      }

      {k, put_in(entry, [:values, a.name], v)}
    end)
  end

  # ---- bucket aggregations ----

  defp add_bucket(%{type: t} = a, base, lv, ctx) when t in ["filters", "range"] do
    {named, conds, st} = fan_out(a, ctx.st)
    ctx = %{ctx | st: st}

    per_bucket =
      Enum.map(conds, fn c -> level(a.subs, %{lv | conds: lv.conds ++ [c]}, ctx) end)

    Map.new(base, fn {k, entry} ->
      buckets =
        named
        |> Enum.zip(per_bucket)
        |> Enum.map(fn {meta, res} ->
          {meta, Map.get(res, k, %{doc_count: 0, values: empty(a.subs)})}
        end)

      {k, put_in(entry, [:values, a.name], render_fan(a, buckets))}
    end)
  end

  defp add_bucket(a, base, lv, ctx) do
    {key_sql, st} = key_sql(a, ctx.st)
    ctx = %{ctx | st: st}
    child = level(a.subs, %{lv | keys: lv.keys ++ [key_sql]}, ctx)
    n = length(lv.keys)

    by_parent =
      Enum.group_by(
        child,
        fn {k, _} -> k |> Tuple.to_list() |> Enum.take(n) |> List.to_tuple() end,
        fn {k, e} ->
          {elem(k, n), e}
        end
      )

    Map.new(base, fn {k, entry} ->
      buckets = Map.get(by_parent, k, []) |> Enum.reject(fn {key, _} -> key in [nil, ""] end)
      {k, put_in(entry, [:values, a.name], render_buckets(a, buckets, entry.doc_count))}
    end)
  end

  defp fan_out(%{type: "filters", params: %{"filters" => fs}}, st) do
    {pairs, st} =
      case fs do
        %{} = named ->
          Enum.map_reduce(Enum.sort(named), st, fn {k, q}, st -> compile_named(k, q, st) end)

        list when is_list(list) ->
          Enum.map_reduce(list, st, fn q, st -> compile_named(nil, q, st) end)

        _ ->
          Query.fail("[filters] needs filters")
      end

    {Enum.map(pairs, &elem(&1, 0)), Enum.map(pairs, &elem(&1, 1)), st}
  end

  defp fan_out(%{type: "range", params: %{"ranges" => ranges} = p}, st) when is_list(ranges) do
    {x, type, st} = field!(p, st)

    {pairs, st} =
      Enum.map_reduce(ranges, st, fn r, st ->
        bounds = Enum.reject([{">=", r["from"]}, {"<", r["to"]}], fn {_, v} -> v == nil end)

        {c, st} =
          if x == "NULL",
            do: {"false", st},
            else: Query.range_sql(x, type, bounds, p["format"], st)

        {{range_meta(r), c}, st}
      end)

    {Enum.map(pairs, &elem(&1, 0)), Enum.map(pairs, &elem(&1, 1)), st}
  end

  defp fan_out(%{type: t}, _st), do: Query.fail("[#{t}] aggregation malformed")

  defp compile_named(name, q, st) do
    {c, st} = Query.compile(q, st)
    {{name, c}, st}
  end

  defp range_meta(r) do
    key = r["key"] || "#{bound_text(r["from"])}-#{bound_text(r["to"])}"
    %{key: key, from: r["from"], to: r["to"]}
  end

  defp bound_text(nil), do: "*"
  defp bound_text(v) when is_number(v), do: Float.to_string(v * 1.0)
  defp bound_text(v), do: to_string(v)

  defp render_fan(%{type: "filters", params: %{"filters" => %{}}}, buckets),
    do: %{buckets: Map.new(buckets, fn {name, e} -> {name, bucket_body(e)} end)}

  defp render_fan(%{type: "filters"}, buckets),
    do: %{buckets: Enum.map(buckets, fn {_, e} -> bucket_body(e) end)}

  defp render_fan(%{type: "range", params: p}, buckets) do
    list =
      Enum.map(buckets, fn {meta, e} ->
        meta |> Map.reject(fn {_, v} -> v == nil end) |> Map.merge(bucket_body(e))
      end)

    if p["keyed"] == true,
      do: %{buckets: Map.new(list, &{&1.key, Map.delete(&1, :key)})},
      else: %{buckets: list}
  end

  defp bucket_body(e), do: Map.put(e.values, :doc_count, e.doc_count)

  # ---- keys ----

  defp key_sql(%{type: "terms", params: p}, st) do
    {x, _type, st} = field!(p, st)

    case p["missing"] do
      nil ->
        {x, st}

      m ->
        {pm, st} = Query.param(st, "String", Query.text(m))
        {Ket.Analytics.dialect().if_("#{x} != ''", x, pm), st}
    end
  end

  defp key_sql(%{type: "histogram", params: p}, st) do
    {x, type, st} = field!(p, st)
    iv = p["interval"]
    if not is_number(iv) or iv <= 0, do: Query.fail("[histogram] needs a positive interval")
    {pi, st} = Query.param(st, "Float64", iv * 1.0)
    {"floor(#{numeric(x, type)} / #{pi}) * #{pi}", st}
  end

  defp key_sql(%{type: "date_histogram", params: p}, st) do
    check_date_histogram(p)

    case interval(p) do
      {:fixed, ms} ->
        {pi, st} = Query.param(st, "Int64", ms)
        {"intDiv(toUnixTimestamp64Milli(ts), #{pi}) * #{pi}", st}

      {:calendar, unit} ->
        d = Ket.Analytics.dialect()
        {d.time_ms(d.time_bucket(unit, "ts")), %{st | params: Map.put(st.params, "tz", "UTC")}}
    end
  end

  defp check_date_histogram(p) do
    if p["field"] != "@timestamp",
      do: Query.fail("[date_histogram] reads the date field @timestamp")

    if p["time_zone"] not in [nil, "UTC", "utc", "Z", "+00:00", "Etc/UTC"],
      do: Query.fail("[date_histogram] supports time_zone UTC only")

    if p["offset"] not in [nil, "0", "+0", "0s", 0],
      do: Query.fail("[date_histogram] offset is not supported")
  end

  defp interval(%{"fixed_interval" => i}) when is_binary(i), do: {:fixed, fixed_ms(i)}

  defp interval(%{"calendar_interval" => i}) when is_binary(i) do
    case @calendar[i] do
      nil ->
        Query.fail(
          "The supplied calendar interval [#{i}] could not be parsed as a calendar interval."
        )

      u when u in ["minute", "hour"] ->
        {:fixed, if(u == "minute", do: 60_000, else: 3_600_000)}

      u ->
        {:calendar, u}
    end
  end

  # the legacy `interval`: a calendar unit when it names one, else fixed
  defp interval(%{"interval" => i}) when is_binary(i) do
    case @calendar[i] do
      u when u in ["day", "week", "month", "year"] and i not in ["1d"] -> {:calendar, u}
      _ -> {:fixed, fixed_ms(i)}
    end
  end

  defp interval(_p), do: Query.fail("[date_histogram] needs fixed_interval or calendar_interval")

  defp fixed_ms(i) do
    case Regex.run(~r/\A(\d+)(ms|s|m|h|d)\z/, i) do
      [_, n, u] ->
        ms =
          String.to_integer(n) *
            %{"ms" => 1, "s" => 1000, "m" => 60_000, "h" => 3_600_000, "d" => 86_400_000}[u]

        if ms > 0, do: ms, else: Query.fail("the interval must be positive")

      nil ->
        Query.fail("failed to parse setting [fixed_interval] with value [#{i}]")
    end
  end

  # ---- rendering bucket lists ----

  defp render_buckets(%{type: "terms", params: p}, buckets, parent_count) do
    size = p["size"] || 10
    if not is_integer(size) or size < 1 or size > 1000, do: Query.fail("[terms] size is 1..1000")
    min = p["min_doc_count"] || 1

    kept =
      buckets
      |> Enum.filter(fn {_k, e} -> e.doc_count >= min end)
      |> Enum.sort(order(p["order"]))
      |> Enum.take(size)

    rest = parent_count - Enum.reduce(kept, 0, fn {_, e}, acc -> acc + e.doc_count end)

    %{
      doc_count_error_upper_bound: 0,
      sum_other_doc_count: max(rest, 0),
      buckets: Enum.map(kept, fn {k, e} -> e |> bucket_body() |> Map.put(:key, key_out(k)) end)
    }
  end

  defp render_buckets(%{type: type, params: p} = a, buckets, _parent_count) do
    min = p["min_doc_count"] || 0
    map = Map.new(buckets, fn {k, e} -> {num(k) * 1.0, e} end)
    keys = fill_keys(a, Map.keys(map), min)

    list =
      Enum.flat_map(keys, fn k ->
        e = Map.get(map, k, %{doc_count: 0, values: empty(a.subs)})

        if e.doc_count >= min,
          do: [e |> bucket_body() |> Map.put(:key, histo_key(type, k)) |> key_string(type, p, k)],
          else: []
      end)

    %{buckets: list}
  end

  defp histo_key("date_histogram", k), do: trunc(k)
  defp histo_key(_type, k), do: k * 1.0

  defp key_string(b, "date_histogram", p, k) do
    s =
      if p["format"] == "epoch_millis",
        do: Integer.to_string(trunc(k)),
        else: k |> trunc() |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    Map.put(b, :key_as_string, s)
  end

  defp key_string(b, _type, _p, _k), do: b

  # min_doc_count 0: every key between the first and last (or the extended bounds)
  defp fill_keys(_a, [], _min), do: []
  defp fill_keys(_a, keys, min) when min > 0, do: Enum.sort(keys)

  defp fill_keys(a, keys, 0) do
    {lo, hi} = bounds(a, Enum.min(keys), Enum.max(keys))
    step = step_fun(a)
    first = align(a, lo)

    Stream.iterate(first, step)
    |> Stream.take_while(&(&1 <= hi))
    |> Enum.take(@max_rows + 1)
    |> tap(&if(length(&1) > @max_rows, do: too_many()))
  end

  defp bounds(%{params: p} = a, lo, hi) do
    case p["extended_bounds"] do
      %{} = b -> {min(lo, ext(a, b["min"], lo)), max(hi, ext(a, b["max"], hi))}
      _ -> {lo, hi}
    end
  end

  defp ext(_a, nil, dflt), do: dflt

  defp ext(%{type: "date_histogram", params: p}, v, _),
    do: Query.date_ms(v, p["format"], System.os_time(:millisecond), :floor) * 1.0

  defp ext(_a, v, _) when is_number(v), do: v * 1.0
  defp ext(_a, _v, dflt), do: dflt

  defp align(%{type: "histogram", params: %{"interval" => iv}}, x), do: Float.floor(x / iv) * iv

  defp align(%{type: "date_histogram", params: p}, x) do
    case interval(p) do
      {:fixed, ms} -> div(trunc(x), ms) * ms * 1.0
      {:calendar, _} -> x
    end
  end

  defp step_fun(%{type: "histogram", params: %{"interval" => iv}}), do: &(&1 + iv)

  defp step_fun(%{type: "date_histogram", params: p}) do
    case interval(p) do
      {:fixed, ms} ->
        &(&1 + ms)

      {:calendar, unit} ->
        &(&1
          |> trunc()
          |> DateTime.from_unix!(:millisecond)
          |> next_unit(unit)
          |> DateTime.to_unix(:millisecond)
          |> Kernel.*(1.0))
    end
  end

  defp next_unit(at, "day"), do: DateTime.add(at, 86_400, :second)
  defp next_unit(at, "week"), do: DateTime.add(at, 7 * 86_400, :second)
  defp next_unit(at, "month"), do: DateTime.shift(at, month: 1)
  defp next_unit(at, "year"), do: DateTime.shift(at, year: 1)

  defp order(nil), do: order(%{"_count" => "desc"})
  defp order(list) when is_list(list), do: list |> Enum.reduce(%{}, &Map.merge(&2, &1)) |> order()

  defp order(%{} = o) do
    [{by, dir}] = o |> Map.to_list() |> Enum.take(1)
    desc? = String.downcase(to_string(dir)) == "desc"

    fn {ka, ea}, {kb, eb} ->
      a = sort_value(by, ka, ea)
      b = sort_value(by, kb, eb)

      cond do
        a == b -> compare_keys(ka, kb)
        desc? -> a > b
        true -> a < b
      end
    end
  end

  defp sort_value(by, k, _e) when by in ["_key", "_term"], do: k
  defp sort_value("_count", _k, e), do: e.doc_count

  defp sort_value(metric, _k, e) do
    case String.split(metric, ".", parts: 2) do
      [name, field] -> get_in(e.values, [name, String.to_existing_atom(field)])
      [name] -> get_in(e.values, [name, :value])
    end
  rescue
    ArgumentError -> nil
  end

  defp compare_keys(a, b), do: a <= b

  defp key_out(k) when is_float(k), do: if(k == trunc(k), do: trunc(k), else: k)
  defp key_out(k), do: k

  # ---- values ----

  defp num(nil), do: nil
  defp num(n) when is_number(n), do: n

  defp num(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp num(%Decimal{} = d), do: Decimal.to_float(d)
  defp num(_v), do: nil

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_float(n), do: trunc(n)
  defp to_int(s) when is_binary(s), do: String.to_integer(s)
  defp to_int(_), do: 0
end
