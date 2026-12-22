defmodule Ket.Insights.Aggregates do
  @moduledoc """
  Trends and web analytics of aggregate-only sources (12 §9.5, #245): reads `imported_aggregates`
  (`Ket.Integrations.Imports.Aggregates` has the row format) and answers the rows the event compilers would, so
  `Ket.Insights` and `Ket.Insights.Web` shape them as always.

    * A series is `$pageview` (`total` pageviews, `unique_users` and `dau` visitors, `unique_sessions` visits), a goal
      by its name (`total` events, `unique_users` and `dau` visitors), or any imported metric as
      `$imported:<metric>` (`total`). A `$pageview` series breaks down by the imported dimensions.
    * Hour buckets are UTC instants. Day and longer buckets add up days of the source site's own calendar, whatever
      the query's timezone: visitors of a longer range are the sum of its daily visitors, because the source has no
      visitor ids to count once.
    * Web tables always cover the whole days the range touches.
    * What needs events or users (filters, other insight kinds, sessions of one visitor) is refused with the reason
      `aggregate_only`; web parts the source does not have are left out and named in `meta.unavailable`.
  """
  alias Ket.{Error, Insights}
  alias Ket.Query.{Compiled, Limits, Result, Web}

  @table "imported_aggregates"
  @props %{
    "$pathname" => "page",
    "$host" => "hostname",
    "host" => "hostname",
    "$referring_domain" => "source",
    "$channel_type" => "channel",
    "utm_source" => "utm_source",
    "utm_medium" => "utm_medium",
    "utm_campaign" => "utm_campaign",
    "utm_content" => "utm_content",
    "utm_term" => "utm_term",
    "$device_type" => "device",
    "$browser" => "browser",
    "$os" => "os",
    "$geo_country" => "country",
    "$country_code" => "country",
    "$geo_region" => "region",
    "$geo_city" => "city"
  }
  # web table → dimension
  @tables %{
    "entry_pages" => "entry_page",
    "exit_pages" => "exit_page",
    "referrers" => "source",
    "channel_types" => "channel",
    "utm_sources" => "utm_source",
    "utm_mediums" => "utm_medium",
    "utm_campaigns" => "utm_campaign",
    "utm_contents" => "utm_content",
    "utm_terms" => "utm_term",
    "device_types" => "device",
    "browsers" => "browser",
    "os" => "os",
    "countries" => "country",
    "regions" => "region",
    "cities" => "city",
    "hostnames" => "hostname"
  }
  @web_metrics ~w(visitors visits pageviews bounces duration_s)
  @max_pages 10_000

  @type source :: %{ids: [String.t()], kind: String.t(), name: String.t()}

  @doc "The error of a feature that needs events: `what` names it."
  @spec unsupported(String.t(), source() | nil) :: {:error, Error.t()}
  def unsupported(what, src \\ nil) do
    of = if src, do: " (" <> src.name <> ")"

    {:error,
     Error.new(
       :invalid_input,
       "#{what} is not available for aggregate-only sources#{of}; " <>
         "pick a source with events, for example Ket's SDK",
       %{reason: "aggregate_only", what: what}
     )}
  end

  @doc "What `meta` says about the source of an answer."
  @spec meta(source(), [String.t()]) :: map()
  def meta(src, unavailable \\ []),
    do: %{
      aggregate_only: true,
      source: %{kind: src.kind, name: src.name},
      unavailable: unavailable,
      sampled: nil
    }

  # --- trends -------------------------------------------------------------------------------------------------------

  @doc "The statements' results of a prepared trends AST, as `{compiled, result}` per period."
  @spec trends(struct(), map(), struct(), source(), keyword()) ::
          {:ok, [{Compiled.t(), Result.t()}]} | {:error, Error.t()}
  def trends(ast, prep, ctx, src, opts) do
    with :ok <- supported(ast, prep, src),
         {:ok, specs} <- specs(ast, src) do
      periods =
        if ast.compare == "previous_period" or prep[:compare_to] != nil,
          do: [:current, :previous],
          else: [:current]

      env = {prep, ctx, src, opts}
      each(periods, &trend(&1, specs, ast, env))
    end
  end

  defp supported(ast, prep, src) do
    cond do
      ast.kind != "trends" -> unsupported("the insight kind #{ast.kind}", src)
      ast.filters != [] -> unsupported("filtering", src)
      Enum.any?(ast.series, &(&1.filters not in [nil, []])) -> unsupported("filtering", src)
      prep.interval == "minute" -> unsupported("the interval minute", src)
      true -> :ok
    end
  end

  # per series `{metric, dimension, value of a goal}`
  defp specs(ast, src) do
    with {:ok, dim} <- breakdown(ast.breakdown, src) do
      specs = Enum.map(ast.series, &spec(&1, dim))

      case List.keyfind(specs, :error, 0) do
        nil -> {:ok, Enum.map(specs, &elem(&1, 1))}
        {:error, what} -> unsupported(what, src)
      end
    end
  end

  defp breakdown(nil, _src), do: {:ok, nil}

  defp breakdown(%{scope: "event", prop: p}, src) do
    case @props[p] do
      nil -> unsupported("a breakdown by #{p}", src)
      dim -> {:ok, dim}
    end
  end

  defp breakdown(_, src), do: unsupported("a breakdown by user or group", src)

  @pageview %{
    "total" => "pageviews",
    "unique_users" => "visitors",
    "dau" => "visitors",
    "unique_sessions" => "visits"
  }
  @goal %{"total" => "events", "unique_users" => "visitors", "dau" => "visitors"}

  defp spec(%{event: "$pageview", math: m}, dim) when is_map_key(@pageview, m),
    do: {:ok, {@pageview[m], dim, nil}}

  defp spec(%{event: "$imported:" <> metric, math: "total"}, dim), do: {:ok, {metric, dim, nil}}
  defp spec(%{event: "$imported:" <> _, math: m}, _), do: {:error, "the math #{m}"}
  defp spec(%{event: "$pageview", math: m}, _), do: {:error, "the math #{m}"}
  defp spec(_goal, dim) when dim != nil, do: {:error, "a breakdown of a goal"}

  defp spec(%{event: goal, math: m}, _) when is_map_key(@goal, m),
    do: {:ok, {@goal[m], "goal", goal}}

  defp spec(%{math: m}, _), do: {:error, "the math #{m}"}

  defp trend(period, specs, ast, {prep, _, _, _} = env) do
    range = range(prep, period)
    buckets = buckets(prep.interval, range, prep.timezone)
    limit = (ast.breakdown && ast.breakdown.limit) || 10

    specs
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {spec, i}, {:ok, acc} ->
      case series(spec, i, range, period, buckets, limit, env) do
        {:ok, part} -> {:cont, {:ok, [part | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, parts} ->
        rows = parts |> Enum.reverse() |> Enum.flat_map(& &1.rows)
        {:ok, {compiled(:trends, period, env), %Result{rows: rows, meta: meta_of(parts)}}}

      error ->
        error
    end
  end

  defp series({metric, dim, value}, i, range, period, buckets, limit, {prep, _, _, _} = env) do
    top? = dim != nil and value == nil
    values = if value, do: [dims(dim, value)]

    with {:ok, top} <-
           if(top?, do: top(metric, dim, range, period, limit, env), else: {:ok, values}),
         {:ok, r} <- points(metric, top, range, period, env) do
      # one line per value of the breakdown, or one line (of zeros without data)
      by =
        if top?,
          do: Enum.group_by(r.rows, &label(hd(&1), dim)),
          else: %{"" => r.rows}

      rows =
        for {bd, points} <- by,
            sums = by_bucket(points, prep),
            {key, ts, iso} <- buckets,
            do: [i, bd, ts, iso, Map.get(sums, key, 0) * 1.0]

      {:ok, %{r | rows: rows}}
    end
  end

  defp by_bucket(rows, prep) do
    rows
    |> Enum.group_by(&bucket(prep.interval, Enum.at(&1, 1), prep.timezone), &List.last/1)
    |> Map.new(fn {k, values} -> {k, Enum.sum(values)} end)
  end

  # the biggest values of a dimension over the range; the rest is not summed up into `$other`
  defp top(metric, dim, range, period, limit, env) do
    {name, from, to} = scope(metric, range, env)

    sql = """
    SELECT dims, sum(value) AS v FROM #{from()}
    WHERE #{where()} AND metric = {metric:String} AND dims LIKE {dim:String}
    GROUP BY dims ORDER BY v DESC, dims LIMIT #{limit}
    """

    params = params(from, to, %{"metric" => name, "dim" => like(dim)}, env)

    with {:ok, [%{rows: rows}]} <- execute([{:trends_top, sql, params}], period, env),
         do: {:ok, Enum.map(rows, &hd/1)}
  end

  # `dims`: the exact `dims` texts, nil for the totals
  defp points(_metric, [], _range, _period, _env), do: {:ok, %Result{rows: [], meta: %{}}}

  defp points(metric, dims, range, period, env) do
    {name, from, to} = scope(metric, range, env)

    sql = """
    SELECT dims, bucket_start, sum(value) AS v FROM #{from()}
    WHERE #{where()} AND metric = {metric:String} AND dims IN {dims:Array(String)}
    GROUP BY dims, bucket_start ORDER BY dims, bucket_start
    """

    params = params(from, to, %{"metric" => name, "dims" => dims || ["{}"]}, env)
    with {:ok, [r]} <- execute([{:trends, sql, params}], period, env), do: {:ok, r}
  end

  # hour buckets read the hourly rows, longer ones the daily rows of the same metric
  defp scope(metric, range, {%{interval: "hour"}, _, _, _}), do: {metric, range.from, range.to}

  defp scope(metric, range, _env),
    do: {metric <> "_day", midnight(range.first), after_day(range.last)}

  defp midnight(date), do: DateTime.new!(date, ~T[00:00:00.000])
  defp after_day(date), do: date |> Date.add(1) |> midnight()

  # --- web analytics ------------------------------------------------------------------------------------------------

  @doc "The results of a prepared web query as `{compiled, result}` pairs, and the parts the source does not have."
  @spec web(struct(), map(), struct(), source(), keyword()) ::
          {:ok, [{Compiled.t(), Result.t()}], [String.t()]} | {:error, Error.t()}
  def web(q, prep, ctx, src, opts) do
    kinds = Web.kinds(q)
    env = {prep, ctx, src, opts}

    cond do
      q.filters != [] or q.path_prefix != nil -> unsupported("filtering", src)
      q.bots == "only" -> unsupported("bot traffic", src)
      prep.interval == "minute" -> unsupported("the interval minute", src)
      true -> web_periods(q, kinds, env)
    end
  end

  @absent %{
    web_vitals: "vitals",
    web_engagement: "engagement",
    web_outbound: "outbound_links",
    web_not_found: "not_found_pages"
  }

  defp web_periods(q, kinds, env) do
    periods = if q.compare, do: [:current, :previous], else: [:current]

    with {:ok, lists} <- each(periods, &web_period(&1, q, kinds, env)) do
      absent = for k <- kinds, name = @absent[k], do: name
      tables = if :web_tables in kinds, do: Web.dims() -- Map.keys(@tables), else: []
      {:ok, List.flatten(lists), absent ++ tables}
    end
  end

  defp web_period(period, q, kinds, env) do
    range = range(elem(env, 0), period)

    kinds
    |> Enum.reject(&is_map_key(@absent, &1))
    |> each(fn kind ->
      with {:ok, r} <- web_part(kind, q, range, period, env),
           do: {:ok, {compiled(kind, period, env), r}}
    end)
  end

  defp web_part(:web_overview, _q, range, period, env) do
    # a range inside a day has no daily row of its own: its hours add up instead
    {suffix, from, to} =
      if range.whole?,
        do: {"_day", midnight(range.first), after_day(range.last)},
        else: {"", range.from, range.to}

    sql = """
    SELECT metric, sum(value) AS v FROM #{from()}
    WHERE #{where()} AND metric IN {metrics:Array(String)} AND dims = '{}'
    GROUP BY metric ORDER BY metric
    """

    params = params(from, to, %{"metrics" => Enum.map(@web_metrics, &(&1 <> suffix))}, env)

    with {:ok, [r]} <- execute([{:web_overview, sql, params}], period, env) do
      m = Map.new(r.rows, fn [k, v] -> {String.replace_suffix(k, "_day", ""), v} end)
      visits = round(m["visits"] || 0)
      avg = if visits > 0, do: (m["duration_s"] || 0) / visits

      {:ok,
       %{r | rows: [[int(m["pageviews"]), int(m["visitors"]), visits, int(m["bounces"]), avg]]}}
    end
  end

  defp web_part(:web_series, _q, range, period, {prep, _, _, _} = env) do
    parts = each(~w(pageviews visitors visits), &points(&1, nil, range, period, env))

    with {:ok, parts} <- parts do
      sums = Enum.map(parts, &by_bucket(&1.rows, prep))

      rows =
        for {key, ts, iso} <- buckets(prep.interval, range, prep.timezone),
            do: [ts, iso | Enum.map(sums, &int(Map.get(&1, key)))]

      {:ok, %Result{rows: rows, meta: meta_of(parts)}}
    end
  end

  defp web_part(:web_pages, q, range, period, env) do
    with {:ok, [r]} <- execute([table("page", q.limit, range, env)], period, env) do
      {:ok,
       %{
         r
         | rows: for([d, vis, _, pvs | _] <- r.rows, do: [label(d, "page"), int(vis), int(pvs)])
       }}
    end
  end

  defp web_part(:web_tables, q, range, period, env) do
    names = Enum.filter(Web.dims(), &is_map_key(@tables, &1))

    with {:ok, rs} <-
           execute(Enum.map(names, &table(@tables[&1], q.limit, range, env)), period, env) do
      rows =
        for {name, r} <- Enum.zip(names, rs), [d, vis, ses, _, bounces] <- r.rows do
          [name, web_label(d, @tables[name]), int(vis), int(ses), int(bounces), 0]
        end

      {:ok, %Result{rows: rows, meta: meta_of(rs)}}
    end
  end

  # an event goal is the source's goal of that name; a path goal adds up the matching pages
  defp web_part(:web_goals, q, range, period, env) do
    names = for %{event: e} <- q.goals, do: dims("goal", e)
    paths? = Enum.any?(q.goals, &is_map_key(&1, :regex))

    stmts =
      if(names != [], do: [goals(names, range, env)], else: []) ++
        if(paths?, do: [table("page", @max_pages, range, env)], else: [])

    with {:ok, rs} <- execute(stmts, period, env) do
      rows = Enum.flat_map(rs, & &1.rows)

      {:ok, %Result{rows: [Enum.flat_map(q.goals, &goal_counts(&1, rows))], meta: meta_of(rs)}}
    end
  end

  # visitors and conversions of one goal
  defp goal_counts(%{event: e}, rows) do
    dims = dims("goal", e)

    for m <- ["visitors_day", "events_day"],
        do: Enum.find_value(rows, 0, &if(match?([^dims, ^m, _], &1), do: int(List.last(&1))))
  end

  defp goal_counts(%{regex: re}, rows) do
    hits =
      for [d, vis, _, pvs, _] <- rows, Regex.match?(~r/#{re}/, label(d, "page")), do: {vis, pvs}

    {visitors, views} = Enum.unzip(hits)
    [int(Enum.sum(visitors)), int(Enum.sum(views))]
  end

  defp goals(names, range, env) do
    sql = """
    SELECT dims, metric, sum(value) AS v FROM #{from()}
    WHERE #{where()} AND metric IN {metrics:Array(String)} AND dims IN {dims:Array(String)}
    GROUP BY dims, metric ORDER BY dims, metric
    """

    extra = %{"metrics" => ["visitors_day", "events_day"], "dims" => names}
    {:web_goals, sql, params(midnight(range.first), after_day(range.last), extra, env)}
  end

  # top values of one dimension over the days of the range: dims, visitors, visits, pageviews, bounces
  defp table(dim, limit, range, env) do
    sums =
      Enum.map_join(~w(visitors visits pageviews bounces), ", ", fn m ->
        "sum(CASE WHEN metric = '#{m}_day' THEN value ELSE 0 END) AS #{m}"
      end)

    sql = """
    SELECT dims, #{sums} FROM #{from()}
    WHERE #{where()} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
    GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT #{limit}
    """

    metrics = Enum.map(~w(visitors visits pageviews bounces), &(&1 <> "_day"))
    extra = %{"metrics" => metrics, "dim" => like(dim)}
    {:web_table, sql, params(midnight(range.first), after_day(range.last), extra, env)}
  end

  # --- statements ---------------------------------------------------------------------------------------------------

  defp from, do: Ket.Analytics.dialect().final(@table)

  defp where,
    do:
      "env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND " <>
        "bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)}"

  defp params(from, to, extra, {_, ctx, src, _}),
    do: Map.merge(extra, %{"env" => ctx.env_id, "ids" => src.ids, "from" => from, "to" => to})

  defp execute([], _period, _env), do: {:ok, []}

  defp execute(stmts, period, {prep, ctx, _, opts} = env) do
    stmts
    |> Enum.map(fn {kind, sql, params} ->
      %{compiled(kind, period, env) | sql: sql, params: params}
    end)
    |> Insights.run_compiled(prep, ctx, opts)
  end

  defp compiled(kind, period, {prep, ctx, _, _}) do
    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    %Compiled{
      kind: kind,
      params: %{},
      settings: Limits.settings(ctx.limits, comment),
      period: period,
      interval: prep.interval,
      timezone: prep.timezone,
      plans: [:aggregate]
    }
  end

  defp meta_of(results) do
    metas = Enum.map(results, & &1.meta)
    sum = fn k -> metas |> Enum.map(&Map.get(&1, k, 0)) |> Enum.sum() end
    at = for %{computed_at: at} <- metas, do: at

    base = %{
      query_ms: sum.(:query_ms),
      rows_read: sum.(:rows_read),
      bytes_read: sum.(:bytes_read),
      cached: metas != [] and Enum.all?(metas, & &1[:cached])
    }

    if at == [], do: base, else: Map.put(base, :computed_at, Enum.min(at, DateTime))
  end

  defp each(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn x, {:ok, acc} ->
      case fun.(x) do
        {:ok, r} -> {:cont, {:ok, acc ++ [r]}}
        error -> {:halt, error}
      end
    end)
  end

  # --- dimensions ---------------------------------------------------------------------------------------------------

  defp dims(dim, value), do: "{" <> Jason.encode!(dim) <> ":" <> Jason.encode!(value) <> "}"

  # `_` of a dimension name also matches any character, which no other name differs by
  defp like(dim), do: "{" <> Jason.encode!(dim) <> ":%"

  defp label(json, dim) do
    case Jason.decode(json) do
      {:ok, %{^dim => v}} -> v
      _ -> ""
    end
  end

  # regions and cities as `Ket.Insights.Web` splits them: country, tab, name
  defp web_label(json, dim) when dim in ["region", "city"] do
    case Jason.decode(json) do
      {:ok, m} -> "#{m["within"]}\t#{m[dim]}"
      _ -> "\t"
    end
  end

  defp web_label(json, dim), do: label(json, dim)

  defp int(nil), do: 0
  defp int(v), do: round(v)

  # --- time ---------------------------------------------------------------------------------------------------------

  # `from`/`to` (instants, `to` exclusive), the local days they touch, and whether they are whole days
  defp range(%{range: {f, t}, timezone: tz, now: now} = prep, period) do
    from = resolve(f, :from, now, tz)
    to = Enum.min([resolve(t, :to, now, tz), local(now, tz)], NaiveDateTime)
    {from, to} = shift(prep, period, from, to)

    %{
      from: utc(from, tz),
      to: to |> utc(tz) |> next_hour(),
      first: NaiveDateTime.to_date(from),
      last: to |> NaiveDateTime.add(-1, :millisecond) |> NaiveDateTime.to_date(),
      whole?: midnight?(from) and (midnight?(to) or to == local(now, tz))
    }
  end

  defp shift(_prep, :current, from, to), do: {from, to}

  defp shift(%{compare_to: {n, unit}}, :previous, from, to),
    do: {back(from, n, unit), back(to, n, unit)}

  # the span before, from the start of its bucket
  defp shift(prep, :previous, from, to) do
    span = NaiveDateTime.diff(to, from, :millisecond)
    {from |> NaiveDateTime.add(-span, :millisecond) |> floor_to(prep.interval), from}
  end

  defp resolve(:now, _side, now, tz), do: local(now, tz)

  defp resolve({:rel, n, unit}, side, now, tz) do
    start = now |> local(tz) |> back(n, unit) |> floor_to(unit)
    if side == :from, do: start, else: back(start, -1, unit)
  end

  defp resolve({:date, d}, side, _now, _tz),
    do: NaiveDateTime.new!(if(side == :to, do: Date.add(d, 1), else: d), ~T[00:00:00])

  defp resolve({:local, n}, _side, _now, _tz), do: n
  defp resolve({:instant, dt}, _side, _now, tz), do: local(dt, tz)

  @units Map.new(~w(minute hour day week month year)a, &{Atom.to_string(&1), &1})
  defp back(naive, n, unit), do: NaiveDateTime.shift(naive, [{@units[unit], -n}])

  defp floor_to(n, "minute"), do: %{n | second: 0, microsecond: {0, 0}}
  defp floor_to(n, "hour"), do: %{n | minute: 0, second: 0, microsecond: {0, 0}}

  defp floor_to(n, unit),
    do: n |> NaiveDateTime.to_date() |> day_bucket(unit) |> NaiveDateTime.new!(~T[00:00:00])

  defp day_bucket(d, "week"), do: Date.beginning_of_week(d)
  defp day_bucket(d, "month"), do: Date.beginning_of_month(d)
  defp day_bucket(d, "year"), do: %{d | month: 1, day: 1}
  defp day_bucket(d, _day), do: d

  # `{key, epoch seconds, ISO 8601}` of every bucket of the range
  defp buckets("hour", range, tz) do
    from = div(DateTime.to_unix(range.from), 3600) * 3600

    for ts <- from..(DateTime.to_unix(range.to) - 1)//3600 do
      {ts, ts, ts |> DateTime.from_unix!() |> DateTime.shift_zone!(tz) |> DateTime.to_iso8601()}
    end
  end

  defp buckets(unit, range, tz) do
    Date.range(range.first, range.last)
    |> Enum.map(&day_bucket(&1, unit))
    |> Enum.dedup()
    |> Enum.map(fn d ->
      at = d |> NaiveDateTime.new!(~T[00:00:00]) |> zoned(tz)
      {d, DateTime.to_unix(at), DateTime.to_iso8601(at)}
    end)
  end

  defp bucket("hour", at, _tz), do: div(DateTime.to_unix(stamp(at)), 3600) * 3600
  defp bucket(unit, at, _tz), do: at |> stamp() |> DateTime.to_date() |> day_bucket(unit)

  # the backends decode a UTC timestamp in their own ways
  defp stamp(%DateTime{} = d), do: d
  defp stamp(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")

  defp stamp(s) when is_binary(s),
    do: s |> String.trim_trailing("Z") |> NaiveDateTime.from_iso8601!() |> stamp()

  defp local(dt, tz), do: dt |> DateTime.shift_zone!(tz) |> DateTime.to_naive()

  defp utc(naive, tz),
    do: naive |> zoned(tz) |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:millisecond)

  defp zoned(naive, tz) do
    case DateTime.from_naive(naive, tz) do
      {:ok, dt} -> dt
      {:ambiguous, first, _} -> first
      {:gap, _, later} -> later
    end
  end

  # the running hour is one bucket, so an hour's queries share a cache entry
  defp next_hour(dt),
    do:
      dt
      |> DateTime.to_unix()
      |> Kernel.+(3599)
      |> div(3600)
      |> Kernel.*(3600)
      |> DateTime.from_unix!()

  defp midnight?(n),
    do: NaiveDateTime.to_time(n) |> Time.to_seconds_after_midnight() |> elem(0) == 0
end
