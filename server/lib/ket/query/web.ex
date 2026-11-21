defmodule Ket.Query.Web do
  @moduledoc """
  Web analytics (02 §1 "web analytics rollups", §7.4 sessions, §7.5 `web_hourly`, §10.4 "web dashboard tiles"):
  the tiles of the web dashboard as a few statements per period.

    * `:web_overview` - pageviews, visitors (`$pageview` events), sessions, bounces, average session duration
    * `:web_series` - pageviews, visitors and sessions per bucket (`WITH FILL`)
    * `:web_pages` - top pathnames by visitors, then pageviews
    * `:web_tables` - per session dimension (entry and exit page, referring domain, UTM source / medium /
      campaign, device type, browser, OS, country), the top values by visitors, then sessions, with bounces

  With `compare: "previous_period"` the overview and the series also run for the previous period.

  Definitions:

    * visitors are canonical users (`ket_canon`), so merged identities count once. A cookieless visitor
      carries a daily id (06 §5.3.3), so it counts once per day it was seen, and its events have no session.
    * a session is a `sessions` row (02 §7.4) with at least one pageview that started in the range; it
      belongs wholly to the bucket and period of its start, also when it runs past midnight in the timezone.
      Its dimensions are first-touch (entry) values; the exit page is the path of its last event's URL.
    * bounce (02 §7.4): `pageview_count + screen_count <= 1 AND duration < 10 s`.
    * `filters` are insight filters on the `$pageview` events. Session tiles keep the sessions with at least
      one pageview that matches them (and is not a test account's).

  Plan (02 §10.4): pageviews and visitors come from the `web_hourly` rollup when every filter is an event
  filter on one of its columns, bots are excluded, no test-account filter applies and the range is
  hour-aligned in a whole-hour timezone (as `Ket.Query.Plan`); otherwise from raw `events`. The rollup's visitor
  sketch holds pre-merge ids, so rollup visitors count a merged user once per id. Session tiles always read
  `sessions`, pruned by the UUIDv7 time of the session id with one day of slack either side.
  """
  require OpenApiSpex
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Limits, Params, Prop, Range, Validate, Vocab}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "WebAnalyticsQuery",
    type: :object,
    properties: %{
      date_range: Ast.DateRange.schema(),
      interval: %Schema{type: :string, enum: Vocab.intervals(), nullable: true},
      filters: %Schema{type: :array, items: Ast.Filter.schema(), nullable: true},
      exclude_bots: %Schema{type: :boolean, nullable: true},
      exclude_test_accounts: %Schema{type: :boolean, nullable: true},
      compare: %Schema{type: :string, enum: ["previous_period"], nullable: true},
      limit: %Schema{
        type: :integer,
        minimum: 1,
        nullable: true,
        description: "rows per table (default 10, at most the breakdown limit, 25)"
      }
    },
    required: [:date_range],
    additionalProperties: false
  })

  @dims [
    {"entry_pages", "d_entry"},
    {"exit_pages", "d_exit"},
    {"referrers", "d_ref"},
    {"utm_sources", "d_src"},
    {"utm_mediums", "d_med"},
    {"utm_campaigns", "d_cmp"},
    {"device_types", "d_dev"},
    {"browsers", "d_brw"},
    {"os", "d_os"},
    {"countries", "d_ctry"}
  ]
  @rollup_cols ~w(host pathname referring_domain utm_source utm_medium utm_campaign country_code device_type
                  browser os)

  @doc "Table names of `:web_tables`, in order."
  def dims, do: Enum.map(@dims, &elem(&1, 0))

  @doc "Casts (a map or `%Ket.Query.Web{}`), validates against the limits and builds the context."
  @spec prepare(map | t, keyword) :: {:ok, t, map, Ctx.t()} | {:error, Error.t()}
  def prepare(params, ctx_opts) do
    with {:ok, ctx} <- Ctx.new(ctx_opts),
         {:ok, q} <- cast(params),
         {:ok, q, prep} <- validate(q, ctx) do
      {:ok, q, prep, ctx}
    end
  end

  defp cast(%__MODULE__{} = q), do: {:ok, q}

  defp cast(params) when is_map(params) do
    case OpenApiSpex.cast_value(params, schema()) do
      {:ok, q} ->
        {:ok, q}

      {:error, errors} ->
        errors =
          for e <- errors,
              do: %{
                path: OpenApiSpex.Cast.Error.path_to_string(e),
                message: OpenApiSpex.Cast.Error.message(e)
              }

        {:error, Error.new(:invalid_input, "invalid web analytics query", %{errors: errors})}
    end
  end

  defp cast(_), do: {:error, Error.new(:invalid_input, "web analytics query must be an object")}

  defp validate(q, %Ctx{limits: limits} = ctx) do
    interval = q.interval || "day"
    tz = q.date_range.timezone || ctx.timezone
    limit = q.limit || limits.default_breakdown

    with :ok <- Ctx.timezone(tz),
         {:ok, range, from, to} <- Validate.range(q.date_range, interval, ctx, limits),
         {:ok, filters} <- Validate.filters(q.filters || [], limits),
         {:ok, tests} <- Validate.filters(ctx.test_account_filters, limits),
         buckets = Range.bucket_count(from, to, interval),
         :ok <- check(buckets <= limits.max_buckets, "range and interval give too many buckets"),
         :ok <- check(limit <= limits.max_breakdown, "limit must be 1..#{limits.max_breakdown}") do
      q = %{
        q
        | interval: interval,
          filters: filters,
          limit: limit,
          exclude_bots: q.exclude_bots != false,
          exclude_test_accounts: q.exclude_test_accounts != false
      }

      {:ok, q,
       %{timezone: tz, interval: interval, range: range, from: from, to: to, test_filters: tests}}
    end
  end

  defp check(true, _), do: :ok
  defp check(false, msg), do: {:error, Error.new(:invalid_input, msg)}

  @doc "The statements: overview, series, pages, tables for the current period, then overview and series of the previous one."
  @spec compile(t, map, Ctx.t()) :: [Compiled.t()]
  def compile(q, prep, %Ctx{} = ctx) do
    rollup = rollup?(q, prep, ctx)
    current = for k <- [:web_overview, :web_series, :web_pages, :web_tables], do: {k, :current}
    previous = if q.compare, do: [{:web_overview, :previous}, {:web_series, :previous}], else: []

    for {kind, period} <- current ++ previous do
      params = Params.new(ctx.env_id, prep.timezone, ctx.now)
      {with_sql, params} = Range.with_sql(prep.range, prep.interval, period, params)
      {body, params} = body(kind, rollup, q, prep, ctx, params)
      comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

      %Compiled{
        kind: kind,
        sql: "WITH #{with_sql}\n" <> body,
        params: params.map,
        settings: Limits.settings(ctx.limits, comment),
        period: period,
        interval: prep.interval,
        timezone: prep.timezone,
        plans: [if(rollup and kind != :web_tables, do: :rollup, else: :raw)]
      }
    end
  end

  @doc false
  def rollup?(q, prep, ctx) do
    ctx.prefer != :raw and q.exclude_bots and
      (not q.exclude_test_accounts or prep.test_filters == []) and
      Enum.all?(q.filters, &rollup_filter?/1) and window_ok?(prep, ctx)
  end

  defp window_ok?(%{range: {from, to}} = prep, ctx) do
    prep.interval != "minute" and Range.hour_aligned?(from) and Range.hour_aligned?(to) and
      (prep.timezone == "UTC" or ctx.rollup_tz_ok)
  end

  defp rollup_filter?(%{scope: "event", prop: p}),
    do: match?({:ok, {:column, c}} when c in @rollup_cols, Prop.resolve("event", p))

  defp rollup_filter?(_), do: false

  # ---- statements ----

  defp body(:web_overview, rollup, q, prep, ctx, params) do
    {pv, params} = pageviews(rollup, q, prep, ctx, params)
    {ses, params} = sessions(q, prep, ctx, params)

    sql = """
    SELECT p.pvs, p.vis, s.ses, s.bounces, s.avg_dur
    FROM (SELECT #{pv.pvs} AS pvs, #{pv.vis} AS vis FROM #{pv.from} WHERE #{pv.where}) AS p
    CROSS JOIN (
      SELECT count() AS ses, countIf(bounce) AS bounces, avg(dur_ms) / 1000 AS avg_dur FROM (#{ses})
    ) AS s
    """

    {sql, params}
  end

  defp body(:web_series, rollup, q, prep, ctx, params) do
    {pv, params} = pageviews(rollup, q, prep, ctx, params)
    {ses, params} = sessions(q, prep, ctx, params)
    b = &"toDateTime(#{Range.bucket_sql(prep.interval, &1)}, {tz:String})"

    sql = """
    SELECT toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket, pvs, vis, ses
    FROM (
      SELECT b, sum(pvs) AS pvs, sum(vis) AS vis, sum(ses) AS ses FROM (
        SELECT #{b.(pv.t)} AS b, toUInt64(#{pv.pvs}) AS pvs, toUInt64(#{pv.vis}) AS vis, toUInt64(0) AS ses
        FROM #{pv.from} WHERE #{pv.where} GROUP BY b
        UNION ALL
        SELECT #{b.("st")} AS b, toUInt64(0) AS pvs, toUInt64(0) AS vis, toUInt64(count()) AS ses
        FROM (#{ses}) GROUP BY b
      )
      GROUP BY b
      ORDER BY b WITH FILL FROM from_fill TO to_fill STEP INTERVAL 1 #{Range.interval_sql(prep.interval)}
    )
    """

    {sql, params}
  end

  defp body(:web_pages, rollup, q, prep, ctx, params) do
    {pv, params} = pageviews(rollup, q, prep, ctx, params)

    sql = """
    SELECT pathname AS value, #{pv.vis} AS vis, #{pv.pvs} AS pvs
    FROM #{pv.from} WHERE #{pv.where}
    GROUP BY value ORDER BY vis DESC, pvs DESC, value LIMIT #{q.limit}
    """

    {sql, params}
  end

  defp body(:web_tables, _rollup, q, prep, ctx, params) do
    {ses, params} = sessions(q, prep, ctx, params)
    pairs = Enum.map_join(@dims, ", ", fn {name, col} -> "('#{name}', toString(#{col}))" end)

    sql = """
    SELECT d.1 AS dim, d.2 AS value, uniq(u) AS vis, count() AS ses, countIf(bounce) AS bounces
    FROM (#{ses})
    ARRAY JOIN [#{pairs}] AS d
    GROUP BY dim, value
    ORDER BY dim, vis DESC, ses DESC, value
    LIMIT #{q.limit} BY dim
    """

    {sql, params}
  end

  # `$pageview` events in the range: the rollup or raw events
  defp pageviews(true, q, _prep, ctx, params) do
    {preds, params} = Enum.map_reduce(q.filters, params, &Filter.sql(&1, ctx, &2))
    where = ["env_id = {env:UUID}", "hour >= from_ts", "hour < to_ts" | preds]

    {%{
       from: "#{ctx.database}.web_hourly",
       where: Enum.join(where, " AND "),
       pvs: "sum(pageviews)",
       vis: "uniqMerge(visitors)",
       t: "hour"
     }, params}
  end

  defp pageviews(false, q, prep, ctx, params) do
    {preds, params} = event_preds(q, prep, ctx, params)
    bots = if q.exclude_bots, do: ["is_bot = 0"], else: []
    where = ["env_id = {env:UUID}", "event = '$pageview'", "ts >= from_ts", "ts < to_ts"]

    {%{
       from: "#{ctx.database}.events",
       where: Enum.join(where ++ bots ++ preds, " AND "),
       pvs: "count()",
       vis: "uniq(#{ctx.canon_fn}(user_id))",
       t: "ts"
     }, params}
  end

  # the filters and the negated test-account filters, as predicates over events
  defp event_preds(q, prep, ctx, params) do
    {preds, params} = Enum.map_reduce(q.filters, params, &Filter.sql(&1, ctx, &2))

    tests = if q.exclude_test_accounts, do: prep.test_filters, else: []

    {neg, params} =
      Enum.map_reduce(tests, params, fn f, params ->
        {sql, params} = Filter.sql(f, ctx, params)
        {"NOT (#{sql})", params}
      end)

    {preds ++ neg, params}
  end

  # one row per web session that started in the range: u (canonical), st, dur_ms, bounce, d_* dimensions
  defp sessions(q, prep, ctx, params) do
    {preds, params} = event_preds(q, prep, ctx, params)

    match =
      if preds == [],
        do: "",
        else: """
          AND session_id IN (
            SELECT session_id FROM #{ctx.database}.events
            WHERE env_id = {env:UUID} AND event = '$pageview' AND ts >= from_ts AND ts < addDays(to_ts, 1)
              AND #{Enum.join(preds, " AND ")}
          )
        """

    bots = if q.exclude_bots, do: " AND bot = 0", else: ""

    sql = """
    SELECT #{ctx.canon_fn}(any(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
             sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
             toUnixTimestamp64Milli(et) - toUnixTimestamp64Milli(st) AS dur_ms,
             pv + sc <= 1 AND dur_ms < 10000 AS bounce,
             argMinMerge(entry_pathname) AS d_entry, path(argMaxMerge(exit_url)) AS d_exit,
             argMinMerge(referring_domain) AS d_ref, argMinMerge(utm_source) AS d_src,
             argMinMerge(utm_medium) AS d_med, argMinMerge(utm_campaign) AS d_cmp,
             argMinMerge(device_type) AS d_dev, argMinMerge(browser) AS d_brw, argMinMerge(os) AS d_os,
             argMinMerge(country_code) AS d_ctry
      FROM #{ctx.database}.sessions
      WHERE env_id = {env:UUID}
        AND toDate(UUIDv7ToDateTime(session_id)) >= toDate(subtractDays(from_ts, 1))
        AND toDate(UUIDv7ToDateTime(session_id)) <= toDate(addDays(to_ts, 1))
      #{match}
      GROUP BY session_id
      HAVING st >= from_ts AND st < to_ts AND pv > 0#{bots}
    """

    {sql, params}
  end
end
