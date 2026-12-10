defmodule Ket.Query.Web do
  @moduledoc """
  Web analytics (02 §1 "web analytics rollups", §7.4 sessions, §7.5 `web_hourly`, §10.4 "web dashboard tiles"):
  the tiles of the web dashboard as a few statements per period.

    * `:web_overview` - pageviews, visitors (`$pageview` events), sessions, bounces, average session duration
    * `:web_series` - pageviews, visitors and sessions per bucket (`WITH FILL`)
    * `:web_pages` - top pathnames by visitors, then pageviews
    * `:web_tables` - per session dimension (`dims/0`: entry and exit page, referring domain, channel type, UTM
      source / medium / campaign / content / term, device type, browser, OS, screen size, country, region, city,
      language, hostname), the top values by visitors, then sessions, with bounces (and conversions with `goals`)
    * `:web_vitals` - LCP, INP, CLS, FCP, TTFB percentiles and Good / Needs improvement / Poor shares from
      `$web_vitals` (02 §3.1), overall and per page
    * `:web_engagement` - scroll depth and time on page from `$pageleave` (`$prev_pageview_max_scroll_pct`,
      `$prev_pageview_duration_ms`), overall and per page
    * `:web_outbound` - outbound link clicks: `$autocapture` clicks whose `$elements_chain` has an absolute
      `href` on another domain than the page (`www.` ignored)
    * `:web_not_found` - pages whose `$pageview` `$title` contains `404` (not inside a longer number) or
      `not found` (any case); the SDK sends no HTTP status, so the title is the signal
    * `:web_goals` (with `goals`) - per goal the converting visitors and the conversion count

  With `compare: "previous_period"` every statement also runs for the previous period. `sections` (`kinds/1`)
  runs only the statements of the listed parts (`goals` also runs the overview); the default is every part.

  Definitions:

    * visitors are canonical users (`ket_canon`), so merged identities count once. A cookieless visitor
      carries a daily id (06 §5.3.3), so it counts once per day it was seen, and its events have no session.
    * a session is a `sessions` row (02 §7.4) with at least one pageview that started in the range; it
      belongs wholly to the bucket and period of its start, also when it runs past midnight in the timezone.
      Its dimensions are first-touch (entry) values; the entry and exit pages are its first and last `$pageview`
      path or `$screen` name. Sessions are found through their pageview events (pruned by event time), so a
      client clock that skews the session id's UUIDv7 time does not hide a session.
    * bounce (02 §7.4): `pageview_count + screen_count <= 1 AND duration < 10 s`.
    * channel type (`Ket.Query.Channels`): of the session's first referrer, UTM source and medium and click id.
    * `filters` are insight filters, and `path_prefix` keeps pathnames starting with it. They select the events
      of every tile (`$pageview`, `$web_vitals`, `$pageleave`, clicks, goal events); session tiles keep the
      sessions with at least one matching pageview (and not a test account's). The event property
      `$channel_type` is the channel of the event's own referrer and UTM values.
    * `bots`: `exclude` (default; `exclude_bots: false` is `include`), `include` or `only` (`is_bot > 0`).
    * a goal (`goals`, at most 10) is an event name (`event`) or a `$pageview` whose pathname matches `path`, a
      glob where `*` is any run of characters except `/` and `**` any run. With goals, session table rows carry
      `conversions` (sessions with a goal event) and the overview the goals' converting visitors.

  Plan (02 §10.4): pageviews and visitors come from the `web_hourly` rollup when every filter is an event
  filter on one of its columns, bots are excluded, no test-account filter applies and the range is
  hour-aligned in a whole-hour timezone (as `Ket.Query.Plan`); otherwise from raw `events`. The rollup's visitor
  sketch holds pre-merge ids, so rollup visitors count a merged user once per id. The other tiles read raw
  `events` and `sessions`.
  """
  require OpenApiSpex
  alias Ket.Error
  alias Ket.Query.{Ast, Channels, Compiled, Ctx, Filter, Limits, Params, Prop, Range}
  alias Ket.Query.{Validate, Vocab}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "WebAnalyticsQuery",
    type: :object,
    properties: %{
      date_range: Ast.DateRange.schema(),
      interval: %Schema{type: :string, enum: Vocab.intervals(), nullable: true},
      filters: %Schema{type: :array, items: Ast.Filter.schema(), nullable: true},
      path_prefix: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 1024,
        nullable: true,
        description: "only pathnames starting with this"
      },
      exclude_bots: %Schema{type: :boolean, nullable: true},
      bots: %Schema{
        type: :string,
        enum: ["exclude", "include", "only"],
        nullable: true,
        description: "bot traffic (`is_bot > 0`): exclude (default), include, or only bots"
      },
      exclude_test_accounts: %Schema{type: :boolean, nullable: true},
      source: %Schema{
        type: :string,
        maxLength: 64,
        pattern: "^(sdk|all|import:[a-z][a-z0-9_]{0,31}|int_[0-9a-z]{26})$",
        nullable: true,
        description:
          "which collector's events count: sdk, all, import:<kind> or an import integration `int_...`; " <>
            "default the environment's primary analytics source"
      },
      compare: %Schema{type: :string, enum: ["previous_period"], nullable: true},
      goals: %Schema{
        type: :array,
        maxItems: 10,
        nullable: true,
        items: %Schema{
          type: :object,
          properties: %{
            name: %Schema{type: :string, minLength: 1, maxLength: 100},
            event: %Schema{type: :string, minLength: 1, maxLength: 200, nullable: true},
            path: %Schema{
              type: :string,
              minLength: 1,
              maxLength: 1024,
              nullable: true,
              description: "pathname glob: `*` within a segment, `**` across segments"
            }
          },
          required: [:name],
          additionalProperties: false
        }
      },
      limit: %Schema{
        type: :integer,
        minimum: 1,
        nullable: true,
        description: "rows per table (default 10, at most the breakdown limit, 25)"
      },
      sections: %Schema{
        type: :array,
        minItems: 1,
        uniqueItems: true,
        nullable: true,
        items: %Schema{
          type: :string,
          enum: ~w(overview series pages tables vitals engagement outbound not_found goals)
        },
        description: "only these parts (default all): a dashboard tile asks for what it draws"
      }
    },
    required: [:date_range],
    additionalProperties: false
  })

  @dims [
    {"entry_pages", "d_entry"},
    {"exit_pages", "d_exit"},
    {"referrers", "d_ref"},
    {"channel_types", "d_chan"},
    {"utm_sources", "d_src"},
    {"utm_mediums", "d_med"},
    {"utm_campaigns", "d_cmp"},
    {"utm_contents", "d_cnt"},
    {"utm_terms", "d_trm"},
    {"device_types", "d_dev"},
    {"browsers", "d_brw"},
    {"os", "d_os"},
    {"screen_sizes", "d_scr"},
    {"countries", "d_ctry"},
    {"regions", "concat(d_ctry, '\\t', d_reg)"},
    {"cities", "concat(d_ctry, '\\t', d_city)"},
    {"languages", "d_lang"},
    {"hostnames", "d_host"}
  ]
  @rollup_cols ~w(host pathname referring_domain utm_source utm_medium utm_campaign country_code device_type
                  browser os)
  @kinds [
    :web_overview,
    :web_series,
    :web_pages,
    :web_tables,
    :web_vitals,
    :web_engagement,
    :web_outbound,
    :web_not_found
  ]
  # `sections` → the statements each needs (`tables` are the session tables)
  @section_kinds %{
    "overview" => [:web_overview],
    "series" => [:web_series],
    "pages" => [:web_pages],
    "tables" => [:web_tables],
    "vitals" => [:web_vitals],
    "engagement" => [:web_engagement],
    "outbound" => [:web_outbound],
    "not_found" => [:web_not_found],
    "goals" => [:web_goals]
  }
  @zero "toUUID('00000000-0000-0000-0000-000000000000')"
  # the realtime tables' dimensions, as an array of (dim, value) pairs
  @live_dims "[('pages', pathname), ('referrers', toString(referring_domain)),
            ('countries', toString(country_code))]"

  # Web vitals (02 §3.1): property, Good upper bound, Poor lower bound (web.dev thresholds)
  @vitals [
    {"lcp", 2500, 4000},
    {"inp", 200, 500},
    {"cls", 0.1, 0.25},
    {"fcp", 1800, 3000},
    {"ttfb", 800, 1800}
  ]

  @doc "Table names of `:web_tables`, in order."
  def dims, do: Enum.map(@dims, &elem(&1, 0))

  @doc "The tables whose value is `country<TAB>name` (`Ket.Insights.Web` splits it)."
  def country_dims, do: ~w(regions cities)

  @doc "`{metric, good, poor}` of the web vitals, in order."
  def vitals, do: @vitals

  @doc "Casts (a map or `%Ket.Query.Web{}`), validates against the limits and builds the context."
  @spec prepare(map | t, keyword) :: {:ok, t, map, Ctx.t()} | {:error, Error.t()}
  def prepare(params, ctx_opts) do
    with {:ok, ctx} <- Ctx.new(ctx_opts),
         {:ok, q} <- cast(params, schema(), "web analytics query"),
         {:ok, q, prep} <- validate(q, ctx) do
      {:ok, q, prep, ctx}
    end
  end

  @doc false
  def cast(%_{} = q, _schema, _what), do: {:ok, q}

  def cast(params, schema, what) when is_map(params) do
    case OpenApiSpex.cast_value(params, schema) do
      {:ok, q} ->
        {:ok, q}

      {:error, errors} ->
        errors =
          for e <- errors,
              do: %{
                path: OpenApiSpex.Cast.Error.path_to_string(e),
                message: OpenApiSpex.Cast.Error.message(e)
              }

        {:error, Error.new(:invalid_input, "invalid #{what}", %{errors: errors})}
    end
  end

  def cast(_, _, what), do: {:error, Error.new(:invalid_input, "#{what} must be an object")}

  defp validate(q, %Ctx{limits: limits} = ctx) do
    interval = q.interval || "day"
    tz = q.date_range.timezone || ctx.timezone
    limit = q.limit || limits.default_breakdown

    with :ok <- Ctx.timezone(tz),
         {:ok, range, from, to} <- Validate.range(q.date_range, interval, ctx, limits),
         {:ok, filters} <- Validate.filters(q.filters || [], limits),
         {:ok, source} <-
           Validate.filters(Validate.source_filters(q.source, ctx.primary_source), limits),
         filters = filters ++ source,
         :ok <- group_types(filters, ctx),
         {:ok, tests} <- Validate.filters(ctx.test_account_filters, limits),
         {:ok, goals} <- goals(q.goals || []),
         buckets = Range.bucket_count(from, to, interval),
         :ok <- check(buckets <= limits.max_buckets, "range and interval give too many buckets"),
         :ok <- check(limit <= limits.max_breakdown, "limit must be 1..#{limits.max_breakdown}") do
      q = %{
        q
        | interval: interval,
          filters: filters,
          limit: limit,
          goals: goals,
          bots: q.bots || if(q.exclude_bots == false, do: "include", else: "exclude"),
          exclude_bots: q.bots in [nil, "exclude"] and q.exclude_bots != false,
          exclude_test_accounts: q.exclude_test_accounts != false
      }

      {:ok, q,
       %{timezone: tz, interval: interval, range: range, from: from, to: to, test_filters: tests}}
    end
  end

  defp check(true, _), do: :ok
  defp check(false, msg), do: {:error, Error.new(:invalid_input, msg)}

  defp group_types(filters, %Ctx{group_types: types}) do
    case Enum.find(
           filters,
           &(&1.scope == "group" and is_binary(&1.group_type) and
               not is_map_key(types, &1.group_type))
         ) do
      %{group_type: t} ->
        {:error, Error.new(:invalid_input, "unknown group type", %{group_type: t})}

      _ ->
        :ok
    end
  end

  # each goal is an event or a path glob (compiled to an anchored regex here)
  defp goals(goals) do
    Enum.reduce_while(goals, {:ok, []}, fn g, {:ok, acc} ->
      case {g[:event], g[:path]} do
        {e, nil} when is_binary(e) -> {:cont, {:ok, acc ++ [%{name: g.name, event: e}]}}
        {nil, p} when is_binary(p) -> {:cont, {:ok, acc ++ [%{name: g.name, regex: glob(p)}]}}
        _ -> {:halt, {:error, Error.new(:invalid_input, "a goal needs event or path, not both")}}
      end
    end)
  end

  @doc false
  def glob(pattern) do
    body =
      pattern
      |> String.split("**")
      |> Enum.map_join(".*", fn part ->
        part |> String.split("*") |> Enum.map_join("[^/]*", &re_escape/1)
      end)

    "^" <> body <> "$"
  end

  # RE2 escapes: a backslash before each metacharacter (Regex.escape also escapes spaces, which RE2 rejects)
  defp re_escape(s), do: Regex.replace(~r/[.^$|?+()\[\]{}\\]/, s, "\\\\\\0")

  @doc "The statements of every tile for the current period, then the previous one (with `compare`)."
  @spec compile(t, map, Ctx.t()) :: [Compiled.t()]
  def compile(q, prep, %Ctx{} = ctx) do
    rollup = rollup?(q, prep, ctx)
    kinds = kinds(q)
    periods = if q.compare, do: [:current, :previous], else: [:current]

    for period <- periods, kind <- kinds do
      params = Params.new(ctx.env_id, prep.timezone, ctx.now)
      {with_sql, params} = Range.with_sql(prep.range, prep.interval, period, params)
      {body, params} = body(kind, rollup, q, prep, ctx, params)

      %Compiled{
        kind: kind,
        sql: "WITH #{with_sql}\n" <> body,
        params: params.map,
        settings: Limits.settings(ctx.limits, comment(ctx)),
        period: period,
        interval: prep.interval,
        timezone: prep.timezone,
        plans: [
          if(rollup and kind in [:web_overview, :web_series, :web_pages], do: :rollup, else: :raw)
        ]
      }
    end
  end

  defp comment(ctx),
    do: Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

  @doc "The statement kinds `q` asks for: its `sections` (goals need the overview's visitors), else all of them."
  @spec kinds(t | map) :: [atom]
  def kinds(q) do
    all = if q.goals != [], do: @kinds ++ [:web_goals], else: @kinds

    case Map.get(q, :sections) do
      [_ | _] = s ->
        wanted =
          s
          |> Enum.flat_map(&Map.get(@section_kinds, &1, []))
          |> then(&if(:web_goals in &1, do: [:web_overview | &1], else: &1))

        Enum.filter(all, &(&1 in wanted))

      _ ->
        all
    end
  end

  defp d, do: Ket.Analytics.dialect()
  defp uniq(x), do: d().uniq(x, :approx, nil)

  @doc false
  def rollup?(q, prep, ctx) do
    ctx.prefer != :raw and q.bots == "exclude" and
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

    series = """
      SELECT b, sum(pvs) AS pvs, sum(vis) AS vis, sum(ses) AS ses FROM (
        SELECT #{b.(pv.t)} AS b, toUInt64(#{pv.pvs}) AS pvs, toUInt64(#{pv.vis}) AS vis, toUInt64(0) AS ses
        FROM #{pv.from} WHERE #{pv.where} GROUP BY b
        UNION ALL
        SELECT #{b.("st")} AS b, toUInt64(0) AS pvs, toUInt64(0) AS vis, toUInt64(count()) AS ses
        FROM (#{ses}) GROUP BY b
      )
      GROUP BY b\
    """

    sql = """
    SELECT toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket, pvs, vis, ses
    FROM (
    #{d().fill(series, [], "b", Range.interval_sql(prep.interval), [{"pvs", "0"}, {"vis", "0"}, {"ses", "0"}], "\n  ")}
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
    SELECT d.1 AS dim, d.2 AS value, #{uniq("u")} AS vis, count() AS ses, countIf(bounce) AS bounces,
           countIf(conv) AS convs
    FROM (#{ses})
    #{d().array_join("[#{pairs}]", "d")}
    GROUP BY dim, value
    ORDER BY dim, vis DESC, ses DESC, value
    LIMIT #{q.limit} BY dim
    """

    {sql, params}
  end

  defp body(:web_vitals, _rollup, q, prep, ctx, params) do
    {where, params} = events_where(["event = '$web_vitals'"], q, prep, ctx, params)

    aggs =
      Enum.map_join(@vitals, ",\n       ", fn {m, good, poor} ->
        v = Prop.numeric("toString(properties.`$#{m}`)")

        "quantilesIf(0.5, 0.75, 0.9, 0.99)(ifNull(#{v}, 0), isNotNull(#{v})), count(#{v}), " <>
          "countIf(ifNull(#{v} <= #{good}, 0)), countIf(ifNull(#{v} > #{poor}, 0))"
      end)

    {rollup_by_page(ctx.database, where, aggs, q.limit), params}
  end

  defp body(:web_engagement, _rollup, q, prep, ctx, params) do
    {where, params} = events_where(["event = '$pageleave'"], q, prep, ctx, params)
    scroll = Prop.numeric("toString(properties.`$prev_pageview_max_scroll_pct`)")
    dur = Prop.numeric("toString(properties.`$prev_pageview_duration_ms`)")

    aggs =
      "avgOrNull(#{scroll}), countIf(ifNull(#{scroll} >= 75, 0)), count(#{scroll}), avgOrNull(#{dur}) / 1000"

    {rollup_by_page(ctx.database, where, aggs, q.limit), params}
  end

  defp body(:web_outbound, _rollup, q, prep, ctx, params) do
    href = "extract(toString(properties.`$elements_chain`), 'href=\"(https?://[^\"]+)\"')"

    own =
      "[domainWithoutWWW(url), replaceRegexpOne(toString(host), '^www[.]', ''), " <>
        "domainWithoutWWW(toString(properties.`$current_url`))]"

    {where, params} =
      events_where(
        [
          "event = '$autocapture'",
          "toString(properties.`$event_type`) = 'click'",
          "value != ''",
          "NOT has(#{own}, domainWithoutWWW(value))"
        ],
        q,
        prep,
        ctx,
        params
      )

    sql = """
    SELECT #{href} AS value, #{uniq("#{ctx.canon_fn}(user_id)")} AS vis, count() AS clicks
    FROM #{ctx.database}.events WHERE #{where}
    GROUP BY value ORDER BY vis DESC, clicks DESC, value LIMIT #{q.limit}
    """

    {sql, params}
  end

  defp body(:web_not_found, _rollup, q, prep, ctx, params) do
    title = "toString(properties.`$title`)"

    {where, params} =
      events_where(
        [
          "event = '$pageview'",
          "match(#{title}, '(^|[^0-9])404([^0-9]|$)|(?i:not found)')"
        ],
        q,
        prep,
        ctx,
        params
      )

    sql = """
    SELECT pathname AS value, #{uniq("#{ctx.canon_fn}(user_id)")} AS vis, count() AS pvs
    FROM #{ctx.database}.events WHERE #{where}
    GROUP BY value ORDER BY vis DESC, pvs DESC, value LIMIT #{q.limit}
    """

    {sql, params}
  end

  defp body(:web_goals, _rollup, q, prep, ctx, params) do
    {preds, params} = Enum.map_reduce(q.goals, params, &goal_pred/2)
    {where, params} = events_where(["(#{Enum.join(preds, " OR ")})"], q, prep, ctx, params)
    u = "#{ctx.canon_fn}(user_id)"
    cols = Enum.map_join(preds, ", ", &"#{d().uniq(u, :approx, &1)}, countIf(#{&1})")
    {"SELECT #{cols} FROM #{ctx.database}.events WHERE #{where}", params}
  end

  # one overall row (`overall` = 1, value '') and the top `limit` pages by events, the same aggregates for both
  defp rollup_by_page(db, where, aggs, limit) do
    """
    SELECT * FROM (
      SELECT 1 AS overall, '' AS value, count() AS n, #{aggs}
      FROM #{db}.events WHERE #{where}
      UNION ALL
      SELECT * FROM (
        SELECT 0 AS overall, pathname AS value, count() AS n, #{aggs}
        FROM #{db}.events WHERE #{where}
        GROUP BY value ORDER BY n DESC, value LIMIT #{limit}
      )
    )
    ORDER BY overall DESC, n DESC, value
    """
  end

  @doc false
  def goal_pred(%{event: e}, params) do
    {p, params} = Params.bind(params, e, "String")
    {"(event = #{p})", params}
  end

  def goal_pred(%{regex: r}, params) do
    {p, params} = Params.bind(params, r, "String")
    {"(event = '$pageview' AND match(pathname, #{p}))", params}
  end

  @doc false
  # the predicates over raw events of one tile: env, range, bots, filters, path prefix, test accounts (also
  # `Ket.Query.Attribution`'s conversions)
  def events_where(extra, q, prep, ctx, params) do
    {preds, params} = event_preds(q, prep, ctx, params)

    where =
      ["env_id = {env:UUID}", "ts >= from_ts", "ts < to_ts"] ++
        extra ++ bot_preds(q, "is_bot") ++ preds

    {Enum.join(where, " AND "), params}
  end

  defp bot_preds(%{bots: "exclude"}, col), do: ["#{col} = 0"]
  defp bot_preds(%{bots: "only"}, col), do: ["#{col} > 0"]
  defp bot_preds(_, _), do: []

  # `$pageview` events in the range: the rollup or raw events
  defp pageviews(true, q, _prep, ctx, params) do
    {preds, params} = Enum.map_reduce(q.filters, params, &Filter.sql(&1, ctx, &2))
    {prefix, params} = prefix_preds(q, params)
    where = ["env_id = {env:UUID}", "hour >= from_ts", "hour < to_ts" | preds ++ prefix]

    {%{
       from: "#{ctx.database}.web_hourly",
       where: Enum.join(where, " AND "),
       pvs: "sum(pageviews)",
       vis: d().merge(:uniq, "visitors"),
       t: "hour"
     }, params}
  end

  defp pageviews(false, q, prep, ctx, params) do
    {where, params} = events_where(["event = '$pageview'"], q, prep, ctx, params)

    {%{
       from: "#{ctx.database}.events",
       where: where,
       pvs: "count()",
       vis: uniq("#{ctx.canon_fn}(user_id)"),
       t: "ts"
     }, params}
  end

  defp prefix_preds(%{path_prefix: nil}, params), do: {[], params}

  defp prefix_preds(%{path_prefix: p}, params) do
    {b, params} = Params.bind(params, p, "String")
    {["startsWith(pathname, #{b})"], params}
  end

  # the filters, the path prefix and the negated test-account filters, as predicates over events
  defp event_preds(q, prep, ctx, params) do
    {preds, params} = Enum.map_reduce(q.filters, params, &Filter.sql(&1, ctx, &2))
    {prefix, params} = prefix_preds(q, params)

    tests = if q.exclude_test_accounts, do: prep.test_filters, else: []

    {neg, params} =
      Enum.map_reduce(tests, params, fn f, params ->
        {sql, params} = Filter.sql(f, ctx, params)
        {"NOT (#{sql})", params}
      end)

    {preds ++ prefix ++ neg, params}
  end

  @doc false
  # one row per web session that started in the range: u (canonical), st, dur_ms, bounce, conv, d_* dimensions
  # (also the campaign and landing-page reports of `Ket.Query.Attribution`)
  def sessions(q, prep, ctx, params) do
    {preds, params} = event_preds(q, prep, ctx, params)

    # a session that starts in the range has its pageviews within a day of it (sessions end at 24 h)
    window =
      "env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != #{@zero}"

    sids =
      "SELECT session_id FROM #{ctx.database}.events WHERE #{window} AND event = '$pageview'" <>
        Enum.map_join(preds, "", &" AND #{&1}")

    {conv, params} =
      case q.goals do
        [] ->
          {"0", params}

        goals ->
          {gp, params} = Enum.map_reduce(goals, params, &goal_pred/2)

          {"session_id IN (SELECT session_id FROM #{ctx.database}.events WHERE #{window} " <>
             "AND (#{Enum.join(gp, " OR ")})#{Enum.map_join(preds, "", &" AND #{&1}")})", params}
      end

    bots = Enum.map_join(bot_preds(q, "bot"), "", &" AND #{&1}")
    chan = Channels.sql("d_ref", "d_src", "d_med", "d_click")

    sql = """
    SELECT #{ctx.canon_fn}(any(user_id)) AS u, min(start_ts) AS st, max(end_ts) AS et,
             sum(pageview_count) AS pv, sum(screen_count) AS sc, max(is_bot) AS bot,
             toUnixTimestamp64Milli(et) - toUnixTimestamp64Milli(st) AS dur_ms,
             pv + sc <= 1 AND dur_ms < 10000 AS bounce, #{conv} AS conv,
             #{d().merge(:arg_min, "entry_page")} AS ep, #{d().merge(:arg_max, "exit_page")} AS xp,
             if(ep = '', #{d().merge(:arg_min, "entry_pathname")}, ep) AS d_entry,
             if(xp = '', path(#{d().merge(:arg_max, "exit_url")}), xp) AS d_exit,
             #{d().merge(:arg_min, "referring_domain")} AS d_ref, #{d().merge(:arg_min, "utm_source")} AS d_src,
             #{d().merge(:arg_min, "utm_medium")} AS d_med, #{d().merge(:arg_min, "utm_campaign")} AS d_cmp,
             #{d().merge(:arg_min, "utm_content")} AS d_cnt, #{d().merge(:arg_min, "utm_term")} AS d_trm,
             #{d().merge(:arg_min, "click_id")} AS d_click, #{chan} AS d_chan,
             #{d().merge(:arg_min, "device_type")} AS d_dev, #{d().merge(:arg_min, "browser")} AS d_brw, #{d().merge(:arg_min, "os")} AS d_os,
             #{d().merge(:arg_min, "screen")} AS d_scr, #{d().merge(:arg_min, "country_code")} AS d_ctry,
             #{d().merge(:arg_min, "region")} AS d_reg, #{d().merge(:arg_min, "city")} AS d_city, #{d().merge(:arg_min, "locale")} AS d_lang,
             #{d().merge(:arg_min, "host")} AS d_host
      FROM #{ctx.database}.sessions
      WHERE env_id = {env:UUID}
        AND toDate(UUIDv7ToDateTime(session_id)) IN (SELECT toDate(UUIDv7ToDateTime(session_id)) FROM (#{sids}))
        AND session_id IN (#{sids})
      GROUP BY session_id
      HAVING st >= from_ts AND st < to_ts AND pv > 0#{bots}
    """

    {sql, params}
  end

  # ---- realtime (`insights.web_live`) ----

  @live_schema %Schema{
    title: "WebLiveQuery",
    type: :object,
    properties: %{
      minutes: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 60,
        nullable: true,
        description: "the window, last N minutes (default 5)"
      },
      limit: %Schema{type: :integer, minimum: 1, maximum: 25, nullable: true}
    },
    additionalProperties: false
  }

  @doc "The schema of a realtime query."
  def live_schema, do: @live_schema

  @doc """
  Realtime ("current visitors"): `:web_live` counts the canonical users and sessions with any human event and
  the pageviews in the last `minutes` (default 5, at most 60) before the query clock; `:web_live_tables` the top
  pages, referring domains and countries of those pageviews by visitors.
  """
  @spec compile_live(map, keyword) :: {:ok, [Compiled.t()], Ctx.t()} | {:error, Error.t()}
  def compile_live(params, ctx_opts) do
    with {:ok, ctx} <- Ctx.new(Keyword.put_new(ctx_opts, :op, "insights.web_live")),
         {:ok, q} <- cast(params, @live_schema, "realtime query") do
      minutes = q[:minutes] || 5
      limit = q[:limit] || 10
      u = "#{ctx.canon_fn}(user_id)"

      win =
        "WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts, now_ts - toIntervalMinute(#{minutes}) AS from_ts\n"

      where = "env_id = {env:UUID} AND ts > from_ts AND ts <= now_ts AND is_bot = 0"

      live = """
      SELECT #{uniq(u)}, #{d().uniq("session_id", :approx, "session_id != #{@zero}")}, countIf(event = '$pageview')
      FROM #{ctx.database}.events WHERE #{where}
      """

      tables = """
      SELECT d.1 AS dim, d.2 AS value, #{uniq(u)} AS vis, count() AS pvs
      FROM #{ctx.database}.events
      #{d().array_join(@live_dims, "d")}
      WHERE #{where} AND event = '$pageview'
      GROUP BY dim, value ORDER BY dim, vis DESC, pvs DESC, value LIMIT #{limit} BY dim
      """

      compiled =
        for {kind, sql} <- [web_live: live, web_live_tables: tables] do
          %Compiled{
            kind: kind,
            sql: win <> sql,
            params: Params.new(ctx.env_id, "UTC", ctx.now).map,
            settings: Limits.settings(ctx.limits, comment(ctx)),
            period: :current,
            interval: "minute",
            timezone: "UTC",
            plans: [:raw]
          }
        end

      {:ok, compiled, ctx}
    end
  end

  # ---- release adoption (02 §3.3) ----

  @release_keys ~w(date_range interval filters path_prefix exclude_bots bots exclude_test_accounts limit)

  @doc """
  Release adoption (02 §3.3): per bucket, the active canonical users by the `app_version` of their last event in
  the bucket (users whose events carry no version are left out), for the top `limit` versions by user-buckets;
  the rest are `$other`. Takes the web query's `date_range`, `interval`, `filters`, `path_prefix`, bots and
  test-account options and `limit`. One statement, kind `:release_adoption`.
  """
  @spec compile_releases(map, keyword) ::
          {:ok, [Compiled.t()], map, Ctx.t()} | {:error, Error.t()}
  def compile_releases(params, ctx_opts) do
    ctx_opts = Keyword.put_new(ctx_opts, :op, "insights.release_adoption")

    with :ok <- release_keys(params),
         {:ok, q, prep, ctx} <- prepare(params, ctx_opts) do
      p = Params.new(ctx.env_id, prep.timezone, ctx.now)
      {with_sql, p} = Range.with_sql(prep.range, prep.interval, :current, p)

      {where, p} =
        events_where(["app_version != ''"], %{q | goals: []}, prep, ctx, p)

      b = "toDateTime(#{Range.bucket_sql(prep.interval, "ts")}, {tz:String})"

      ud = """
      SELECT #{b} AS b, #{ctx.canon_fn}(user_id) AS u, #{d().arg_max("app_version", "ts", nil)} AS v
      FROM #{ctx.database}.events WHERE #{where} GROUP BY b, u
      """

      sql = """
      WITH #{with_sql}
      SELECT toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket,
             if(v IN (SELECT v FROM (#{ud}) GROUP BY v ORDER BY count() DESC, v LIMIT #{q.limit}), v, '$other')
               AS version,
             count() AS users
      FROM (#{ud})
      GROUP BY b, version ORDER BY b, users DESC, version
      """

      c = %Compiled{
        kind: :release_adoption,
        sql: sql,
        params: p.map,
        settings: Limits.settings(ctx.limits, comment(ctx)),
        period: :current,
        interval: prep.interval,
        timezone: prep.timezone,
        plans: [:raw]
      }

      {:ok, [c], prep, ctx}
    end
  end

  defp release_keys(params) when is_map(params) do
    case Enum.find(Map.keys(params), &(to_string(&1) not in @release_keys)) do
      nil -> :ok
      k -> {:error, Error.new(:invalid_input, "unknown field #{inspect(to_string(k))}")}
    end
  end

  defp release_keys(_), do: {:error, Error.new(:invalid_input, "query must be an object")}
end
