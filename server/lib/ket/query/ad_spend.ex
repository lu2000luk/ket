defmodule Ket.Query.AdSpend do
  @moduledoc """
  The analytics statements of `ad_spend.report` (22 §10.1-§10.4, #423), on ClickHouse, DuckDB and Doris through the
  `Ket.Analytics` dialects. `Ket.AdSpend.Report` maps and joins their rows in Elixir (22 §10.2: the mapping is
  evaluated at query time, so a new map or alias needs no backfill).

    * `:spend_conversions` - every conversion of every goal in the range, credited to one touch by the report's
      model (05 §13.2, as `Ket.Query.Attribution`: the converting user's sessions within `lookback` days before it,
      bots left out; no touch is `Direct`). Rows: goal index, touch (`touch/0` fields joined by tabs, or `Direct`),
      local day of the conversion, conversions, value (reporting currency), users. Goals are `:event` (an event with
      insight filters, `total` or the first per user) or `:table` (rows of an analytics table with a column map;
      rows without a person are their own touch from their UTM columns).
    * `:spend_sessions` - the touches of the web sessions that started in the range with their session counts: a
      spend campaign that no touch maps to is Unattributed spend.
    * `:spend_rows` - the env's `ad_spend` rows of the range's local days (`FINAL`), summed per day and key.
    * `:revenue_events` (#544, not in the default set) - the 5 events of the range that carry a `revenue`
      property most often, with their counts: the `add_goal` fix of the readiness checklist.

  As built (#423): one statement per side and the join in Elixir rather than one `FULL OUTER JOIN` template; the
  tables are small (campaign aggregates and grouped touches, ≤ 50 000 rows each, `truncated` when a cap is hit).
  """
  alias Ket.Query.{Channels, Compiled, Ctx, Filter, Limits, Params, Prop, Range, Web}

  @zero "toUUID('00000000-0000-0000-0000-000000000000')"
  # a person that matches no session: rows of a table goal without a (resolved) person
  @none "toUUID('ffffffff-ffff-ffff-ffff-ffffffffffff')"
  @max_rows 50_000
  @max_touches 10_000
  @touch ~w(channel campaign source medium content term click utm_id)a
  @kinds [:spend_conversions, :spend_sessions, :spend_rows]

  @doc "The fields of a touch value, in order."
  def touch, do: @touch

  @doc "The row cap of each statement."
  def max_rows, do: @max_rows

  @doc "The cap of `:spend_sessions`."
  def max_touches, do: @max_touches

  @doc """
  The web query parts (`Ket.Query.Web.prepare/2`, interval `day`): `params` takes `date_range`, `filters` and
  `exclude_test_accounts`. `{:ok, q, prep, ctx}`.
  """
  @spec prepare(map, keyword) :: {:ok, map, map, Ctx.t()} | {:error, Ket.Error.t()}
  def prepare(params, ctx_opts) do
    params
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.take(~w(date_range filters exclude_test_accounts))
    |> Map.put("interval", "day")
    |> Web.prepare(ctx_opts)
  end

  @doc """
  The statements `kinds` (default all three) of one period (`:current` or `:previous`). `opts`: `goals` (the
  compile form of `Ket.AdSpend.Goals.compile/3`), `model`, `lookback`, `fx` (`%{currency => rate to the
  reporting currency}`); `:spend_sessions` and `:spend_rows` need none of them.
  """
  @spec compile(map, map, Ctx.t(), :current | :previous, map, [atom]) :: [Compiled.t()]
  def compile(q, prep, ctx, period, opts, kinds \\ @kinds),
    do: Enum.map(kinds, &statement(&1, q, prep, ctx, period, opts))

  defp statement(kind, q, prep, ctx, period, opts) do
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, prep.interval, period, params)
    {body, params} = body(kind, q, prep, ctx, opts, params)

    %Compiled{
      kind: kind,
      sql: "WITH #{with_sql}\n" <> body,
      params: params.map,
      settings: Limits.settings(ctx.limits, Jason.encode!(%{env_id: ctx.env_id, op: ctx.op})),
      period: period,
      interval: prep.interval,
      timezone: prep.timezone,
      plans: [:raw]
    }
  end

  defp d, do: Ket.Analytics.dialect()

  defp day(x), do: d().local_date(d().to_tz(x, "{tz:String}"))

  defp body(:spend_conversions, q, prep, ctx, opts, params) do
    {conv, params} = conversions(q, prep, ctx, opts, params)
    within = "t.st <= c.ts AND t.st >= addDays(c.ts, -#{opts.lookback})"

    model =
      case opts.model do
        "first_touch" -> "ft"
        "last_touch" -> "lt"
        _ -> "ln"
      end

    sids = """
    SELECT session_id FROM #{ctx.database}.events
          WHERE env_id = {env:UUID} AND ts >= addDays(from_ts, -#{opts.lookback}) AND ts < to_ts
            AND session_id != #{@zero} AND #{ctx.canon_fn}(user_id) IN (SELECT u FROM (#{conv}))\
    """

    sql = """
    SELECT g, touch, cday, count() AS conversions, sum(val) AS amount, #{d().uniq("u", :approx, nil)} AS users
    FROM (
      SELECT cg AS g, cu AS u, cv AS val, #{day("cts")} AS cday,
             if(cown != '', cown, if(coalesce(#{model}, '') = '', 'Direct', #{model})) AS touch
      FROM (
        SELECT c.cid AS cid, any(c.g) AS cg, any(c.u) AS cu, any(c.ts) AS cts, any(c.val) AS cv,
               any(c.own) AS cown,
               #{d().arg_min("t.tv", "t.st", within)} AS ft,
               #{d().arg_max("t.tv", "t.st", within)} AS lt,
               #{d().arg_max("t.tv", "t.st", "#{within} AND t.chan != 'Direct'")} AS ln
        FROM (#{conv}) AS c
        LEFT JOIN (#{touches(ctx, sids)}) AS t ON t.u = c.u
        GROUP BY c.cid
      )
    )
    GROUP BY g, touch, cday
    ORDER BY g, conversions DESC, touch, cday
    LIMIT #{@max_rows + 1}
    """

    {sql, params}
  end

  defp body(:spend_sessions, _q, _prep, ctx, _opts, params) do
    sids = """
    SELECT session_id FROM #{ctx.database}.events
          WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < addDays(to_ts, 1) AND session_id != #{@zero}\
    """

    sql = """
    SELECT tv AS touch, count() AS sessions
    FROM (#{touches(ctx, sids)})
    WHERE st >= from_ts AND st < to_ts
    GROUP BY touch
    ORDER BY sessions DESC, touch
    LIMIT #{@max_touches + 1}
    """

    {sql, params}
  end

  defp body(:revenue_events, _q, _prep, ctx, _opts, params) do
    sql = """
    SELECT event, count() AS n
    FROM #{ctx.database}.events
    WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND properties.`revenue` IS NOT NULL
    GROUP BY event
    ORDER BY n DESC, event
    LIMIT 5
    """

    {sql, params}
  end

  defp body(:spend_rows, _q, _prep, ctx, _opts, params) do
    keys =
      ~w(date source_id platform campaign_id ad_group_id ad_id utm_source utm_medium utm_campaign utm_content utm_term)

    sql = """
    SELECT date, toString(source_id) AS source, platform, campaign_id, max(campaign_name) AS campaign_name,
           ad_group_id, max(ad_group_name) AS ad_group_name, ad_id, utm_source, utm_medium, utm_campaign,
           utm_content, utm_term, sum(spend_reporting_micros) AS spend, sum(impressions) AS impressions,
           sum(clicks) AS clicks, sum(platform_conversions) AS reported_conversions,
           sum(platform_conversion_value_reporting_micros) AS reported_value
    FROM #{d().final("#{ctx.database}.ad_spend")}
    WHERE env_id = {env:UUID} AND date >= #{day("from_ts")}
      AND date <= #{day("to_ts - toIntervalMillisecond(1)")}
    GROUP BY #{Enum.join(keys, ", ")}
    ORDER BY #{Enum.join(keys, ", ")}
    LIMIT #{@max_rows + 1}
    """

    {sql, params}
  end

  # every goal's conversions in the range: cid, g, u (canonical), ts, val, own (the touch of a person-less row)
  defp conversions(q, prep, ctx, opts, params) do
    {parts, params} =
      Enum.map_reduce(opts.goals, params, &goal_sql(&1, q, prep, ctx, opts.fx, &2))

    {Enum.join(parts, "\n      UNION ALL\n      "), params}
  end

  defp goal_sql(%{kind: :event} = g, q, prep, ctx, fx, params) do
    {name, params} = Params.bind(params, g.event, "String")
    {fpreds, params} = Enum.map_reduce(g.filters, params, &Filter.sql(&1, ctx, &2))
    {where, params} = Web.events_where(["event = #{name}" | fpreds], q, prep, ctx, params)
    val = value_sql(g, fx)

    sql =
      if g.unique do
        """
        SELECT concat('#{g.idx}:', toString(#{d().arg_min("uuid", "ets", nil)})) AS cid, #{g.idx} AS g, u,
                 min(ets) AS ts, #{d().arg_min("ev", "ets", nil)} AS val, '' AS own
          FROM (SELECT uuid, #{ctx.canon_fn}(user_id) AS u, ts AS ets, #{val} AS ev FROM #{ctx.database}.events
                WHERE #{where})
          GROUP BY u\
        """
      else
        """
        SELECT concat('#{g.idx}:', toString(uuid)) AS cid, #{g.idx} AS g, #{ctx.canon_fn}(user_id) AS u, ts,
                 #{val} AS val, '' AS own
          FROM #{ctx.database}.events WHERE #{where}\
        """
      end

    {sql, params}
  end

  defp goal_sql(%{kind: :table} = g, _q, _prep, ctx, fx, params) do
    col = fn
      nil -> "''"
      c -> "toString(t.#{c})"
    end

    utm = Map.new(~w(source medium campaign content term)a, &{&1, col.(g.utm[&1])})
    chan = Channels.sql("''", utm.source, utm.medium, "''")

    own =
      "concat(#{chan}, '\\t', #{utm.campaign}, '\\t', #{utm.source}, '\\t', #{utm.medium}, '\\t', " <>
        "#{utm.content}, '\\t', #{utm.term}, '\\t', '', '\\t', '')"

    {wpreds, params} = Enum.map_reduce(g.where, params, &where_sql/2)
    ts = "t.#{g.ts}"

    # a subquery: ClickHouse puts FINAL after the alias, Doris' soft-delete form is already aliased
    from = "(SELECT * FROM #{d().final("#{ctx.database}.#{g.table}")})"

    base =
      ["t.env_id = {env:UUID}", "#{ts} >= from_ts", "#{ts} < to_ts" | wpreds]
      |> Enum.join(" AND ")

    {person, join, resolved} = person(g, ctx, from, base)
    val = table_value_sql(g, fx)

    key =
      Enum.join(
        ["toString(#{ts})" | Enum.map(~w(source medium campaign content term)a, &utm[&1])] ++
          [col.(g.value), col.(g.user)],
        ", '|', "
      )

    hash = "toString(#{d().hash64("concat(#{key})")})"

    rows = """
    SELECT concat('#{g.idx}:', #{hash}) AS cid, #{g.idx} AS g, if(#{resolved}, #{person}, #{@none}) AS u,
                 #{ts} AS ts, #{val} AS val, if(#{resolved}, '', #{own}) AS own
            FROM #{from} AS t#{join}
            WHERE #{base}\
    """

    sql =
      if g.unique do
        """
        SELECT #{d().arg_min("rcid", "rts", nil)} AS cid, #{g.idx} AS g, u, min(rts) AS ts,
                 #{d().arg_min("rval", "rts", nil)} AS val, #{d().arg_min("rown", "rts", nil)} AS own
          FROM (SELECT cid AS rcid, u, ts AS rts, val AS rval, own AS rown FROM (#{rows}))
          GROUP BY u, if(u = #{@none}, rcid, '')\
        """
      else
        rows
      end

    {sql, params}
  end

  # the canonical person of a table row and whether it has one
  defp person(%{user: nil}, _ctx, _from, _base), do: {@none, "", "0"}

  defp person(%{user: c, user_kind: :user_id}, ctx, _from, _base),
    do: {"#{ctx.canon_fn}(t.#{c})", "", "t.#{c} != #{@zero}"}

  # a distinct id resolves through the events that carried it
  defp person(%{user: c, user_kind: :distinct_id}, ctx, from, base) do
    join = """

                 LEFT JOIN (SELECT distinct_id AS did, any(user_id) AS uid FROM #{ctx.database}.events
                   WHERE env_id = {env:UUID} AND distinct_id IN (SELECT toString(t.#{c}) FROM #{from} AS t WHERE #{base})
                   GROUP BY did) AS dm ON dm.did = toString(t.#{c})\
    """

    {"#{ctx.canon_fn}(dm.uid)", join, "coalesce(dm.uid, #{@zero}) != #{@zero}"}
  end

  defp where_sql(%{column: c, op: op, value: v}, params) when op in ~w(gt gte lt lte) do
    {p, params} = Params.bind(params, v * 1.0, "Float64")
    cmp = %{"gt" => ">", "gte" => ">=", "lt" => "<", "lte" => "<="}[op]
    {"#{Prop.numeric("toString(t.#{c})")} #{cmp} #{p}", params}
  end

  defp where_sql(%{column: c, op: op, value: v}, params) when op in ~w(in nin) do
    {p, params} = Params.bind(params, Enum.map(v, &to_string/1), "Array(String)")
    neg = if op == "nin", do: "NOT ", else: ""
    {"#{neg}has(#{p}, toString(t.#{c}))", params}
  end

  defp where_sql(%{column: c, op: op, value: v}, params) do
    {p, params} = Params.bind(params, to_string(v), "String")
    {"toString(t.#{c}) #{if op == "neq", do: "!=", else: "="} #{p}", params}
  end

  # the conversion value in the reporting currency
  defp value_sql(%{value_property: nil}, _fx), do: "toFloat64(0)"

  defp value_sql(g, fx) do
    v = d().if_null(Prop.numeric("toString(properties.`#{g.value_property}`)"), "0")
    cur = if g.currency_property, do: "upper(toString(properties.`#{g.currency_property}`))"
    "toFloat64(#{v} * #{fx_sql(cur, g.currency, fx)})"
  end

  defp table_value_sql(%{value: nil}, _fx), do: "toFloat64(0)"

  defp table_value_sql(g, fx) do
    v = d().if_null(Prop.numeric("toString(t.#{g.value})"), "0")
    cur = if g.currency_column, do: "upper(toString(t.#{g.currency_column}))"
    "toFloat64(#{v} * #{fx_sql(cur, g.currency, fx)})"
  end

  # a currency column/property converts per row; a constant currency is one rate
  defp fx_sql(nil, nil, _fx), do: "1.0"
  defp fx_sql(nil, const, fx), do: float(Map.get(fx, const, 1.0))

  defp fx_sql(_cur, _const, fx) when map_size(fx) == 0, do: "1.0"

  defp fx_sql(cur, _const, fx) do
    # codes are validated ISO 4217 and rates numbers from the env's settings: literals, never user text
    cases =
      fx
      |> Enum.filter(fn {c, r} -> c =~ ~r/\A[A-Z]{3}\z/ and is_number(r) end)
      |> Enum.sort()
      |> Enum.map_join(", ", fn {c, r} -> "#{cur} = '#{c}', #{float(r)}" end)

    "multiIf(#{cases}, 1.0)"
  end

  defp float(r), do: :erlang.float_to_binary(r * 1.0, [:short])

  # sessions as touches: u, st, chan, tv (`touch/0` joined by tabs; the UTM id is the session's first `$utm_id`)
  defp touches(ctx, sids) do
    db = ctx.database
    m = &d().merge(:arg_min, &1)
    chan = Channels.sql("d_ref", "d_src", "d_med", "d_click")

    ids = """
    SELECT session_id AS sid,
                 #{d().arg_min("toString(properties.`$utm_id`)", "ts", "properties.`$utm_id` IS NOT NULL")} AS uid
              FROM #{db}.events
              WHERE env_id = {env:UUID} AND session_id IN (#{sids}) AND properties.`$utm_id` IS NOT NULL
              GROUP BY session_id\
    """

    """
    SELECT s.u AS u, s.st AS st, s.chan AS chan,
             concat(s.chan, '\\t', s.d_cmp, '\\t', s.d_src, '\\t', s.d_med, '\\t', s.d_cnt, '\\t', s.d_trm, '\\t',
                    s.d_click, '\\t', coalesce(x.uid, '')) AS tv
          FROM (
            SELECT session_id AS sid, #{ctx.canon_fn}(any(user_id)) AS u, min(start_ts) AS st, max(is_bot) AS bot,
                   #{m.("referring_domain")} AS d_ref, #{m.("utm_source")} AS d_src, #{m.("utm_medium")} AS d_med,
                   #{m.("utm_campaign")} AS d_cmp, #{m.("utm_content")} AS d_cnt, #{m.("utm_term")} AS d_trm,
                   #{m.("click_id")} AS d_click, #{chan} AS chan
              FROM #{db}.sessions
              WHERE env_id = {env:UUID} AND session_id IN (#{sids})
              GROUP BY session_id
              HAVING bot = 0
          ) AS s
          LEFT JOIN (#{ids}) AS x ON x.sid = s.sid\
    """
  end
end
