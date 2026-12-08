defmodule Ket.Query.Attribution do
  @moduledoc """
  Attribution, campaign and landing-page reports (05 §13.2-§13.3, R-28): statements over raw `events` and the
  `sessions` table, built on the web analytics definitions of `Ket.Query.Web` (canonical visitors, a session's
  first-touch dimensions, `Ket.Query.Channels` for its channel, goals as events or path globs, filters, bots and
  test accounts).

    * `:attribution` - every goal event in the range is a conversion of its canonical user. Its touchpoints are the
      user's sessions that started within `lookback_days` (default 30) before it. `credits_sql/4` credits each
      conversion per model: `first_touch` (the earliest touch), `last_touch` (the latest), `last_non_direct` (the
      latest whose channel is not Direct), `linear`, `time_decay` and `position_based` (22 §10.5). A conversion
      without a touch (or, for `last_non_direct`, without a non-direct one) is credited to `Direct`. Rows: `model`,
      `touch` (`channel<TAB>campaign<TAB>source<TAB>medium`), conversions (the sum of the credits), revenue (credit
      times the conversion events' numeric `revenue_property`, default `revenue`), converting users.
    * `:attribution_caps` - the conversions and touchpoints left out by the per-user caps (`cap/0`).
    * `:campaign_sessions` - per (UTM campaign, channel) of sessions started in the range: visitors, sessions,
      bounces, sessions with a goal event. `Ket.Insights` joins the attributed conversions and revenue of one model.
    * `:landing_pages` - per (entry page, channel): visitors, sessions, bounces, sessions with a goal.

  As built (#119): touchpoints include Direct sessions, so first and last touch can be Direct while
  last non-direct skips them (the plan's touch list was non-Direct only, which makes last touch and last
  non-direct the same). Linear, position-based and time-decay are #540.
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Channels, Compiled, Ctx, Limits, Params, Prop, Range, Web}
  alias OpenApiSpex.Schema

  @models ~w(first_touch last_touch last_non_direct linear time_decay position_based)
  @group_by ~w(channel campaign source source_medium channel_campaign)
  @revenue ~r/\A\$?[A-Za-z_][A-Za-z0-9_]{0,99}\z/
  @zero "toUUID('00000000-0000-0000-0000-000000000000')"
  @max_limit 200
  @cap 500

  @goal %Schema{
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

  @doc "The attribution models."
  def models, do: @models

  @doc "The newest touchpoints and conversions per user that a report credits (22 §10.5)."
  def cap, do: @cap

  @doc "The `group_by` values of `attribution.report`."
  def group_bys, do: @group_by

  @doc "The common query properties (date range, filters, goals, bots, test accounts, limit)."
  def properties,
    do: %{
      date_range: Ast.DateRange.schema(),
      filters: %Schema{
        type: :array,
        items: Ast.Filter.schema(),
        nullable: true,
        description: "insight filters on the conversion and session events"
      },
      goals: %Schema{
        type: :array,
        minItems: 1,
        maxItems: 10,
        items: @goal,
        description: "conversions: an event name or a `$pageview` path glob each"
      },
      exclude_test_accounts: %Schema{type: :boolean, nullable: true},
      limit: %Schema{
        type: :integer,
        minimum: 1,
        maximum: @max_limit,
        nullable: true,
        description: "rows (default 50)"
      }
    }

  @doc "The attribution-only properties: lookback, revenue property, models."
  def attribution_properties,
    do: %{
      lookback_days: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 90,
        nullable: true,
        description: "touchpoint window before a conversion (default 30)"
      },
      half_life_days: half_life_schema(),
      revenue_property: %Schema{
        type: :string,
        pattern: "^\\$?[A-Za-z_][A-Za-z0-9_]{0,99}$",
        nullable: true,
        description: "numeric event property summed as revenue (default `revenue`)"
      }
    }

  @doc "The `half_life_days` input of the `time_decay` model."
  def half_life_schema,
    do: %Schema{
      type: :integer,
      minimum: 1,
      maximum: 90,
      nullable: true,
      description: "time_decay half-life in days (default 7)"
    }

  @doc """
  Prepares a report: the web query parts (`Ket.Query.Web.prepare/2`, interval `day`) plus `lookback_days`,
  `revenue_property`, `half_life_days` and `limit`. `{:ok, q, prep, ctx}` where `q` is the web query with
  `:lookback`, `:half_life`, `:revenue` and `:rows` added.
  """
  @spec prepare(map, keyword) :: {:ok, map, map, Ctx.t()} | {:error, Error.t()}
  def prepare(params, ctx_opts) do
    params = Map.new(params, fn {k, v} -> {to_string(k), v} end)
    web = Map.take(params, ~w(date_range filters goals exclude_test_accounts))

    with :ok <- check(is_list(params["goals"]) and params["goals"] != [], "goals are required"),
         {:ok, lookback} <- int(params["lookback_days"], 30, 1..90, "lookback_days"),
         {:ok, half_life} <- int(params["half_life_days"], 7, 1..90, "half_life_days"),
         {:ok, rows} <- int(params["limit"], 50, 1..@max_limit, "limit"),
         {:ok, revenue} <- revenue(params["revenue_property"]),
         {:ok, q, prep, ctx} <- Web.prepare(Map.put(web, "interval", "day"), ctx_opts) do
      {:ok,
       Map.merge(q, %{lookback: lookback, half_life: half_life, revenue: revenue, rows: rows}),
       prep, ctx}
    end
  end

  defp int(nil, default, _range, _name), do: {:ok, default}

  defp int(n, _default, first..last//_, name) do
    if is_integer(n) and n in first..last,
      do: {:ok, n},
      else: {:error, Error.new(:invalid_input, "#{name} must be #{first}..#{last}")}
  end

  defp revenue(nil), do: {:ok, "revenue"}

  defp revenue(p) when is_binary(p) do
    if Regex.match?(@revenue, p),
      do: {:ok, p},
      else: {:error, Error.new(:invalid_input, "revenue_property is not a property name")}
  end

  defp revenue(_), do: {:error, Error.new(:invalid_input, "revenue_property must be a string")}

  defp check(true, _), do: :ok
  defp check(false, msg), do: {:error, Error.new(:invalid_input, msg)}

  @doc "The statements of one report: `:attribution`, `:campaigns` or `:landing_pages`."
  @spec compile(:attribution | :campaigns | :landing_pages, map, map, Ctx.t()) :: [Compiled.t()]
  def compile(:attribution, q, prep, ctx),
    do: [statement(:attribution, q, prep, ctx), statement(:attribution_caps, q, prep, ctx)]

  def compile(:campaigns, q, prep, ctx),
    do: [
      statement(:campaign_sessions, q, prep, ctx),
      statement(:attribution, q, prep, ctx),
      statement(:attribution_caps, q, prep, ctx)
    ]

  def compile(:landing_pages, q, prep, ctx), do: [statement(:landing_pages, q, prep, ctx)]

  defp statement(kind, q, prep, ctx) do
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, prep.interval, :current, params)
    {body, params} = body(kind, q, prep, ctx, params)

    %Compiled{
      kind: kind,
      sql: "WITH #{with_sql}\n" <> body,
      params: params.map,
      settings: Limits.settings(ctx.limits, Jason.encode!(%{env_id: ctx.env_id, op: ctx.op})),
      period: :current,
      interval: prep.interval,
      timezone: prep.timezone,
      plans: [:raw]
    }
  end

  defp d, do: Ket.Analytics.dialect()

  defp body(:attribution, q, prep, ctx, params) do
    {conv, params} = conversions(q, prep, ctx, params)

    credits =
      credits_sql(conv, touches(q, ctx, conv), @models, %{
        lookback: q.lookback,
        half_life: q.half_life,
        carry: ["rev"]
      })

    sql = """
    SELECT model, mtouch AS touch, sum(credit) AS conversions, sum(credit * rev) AS revenue,
           #{d().uniq("u", :approx, nil)} AS users
    FROM (#{credits})
    GROUP BY model, touch
    ORDER BY model, conversions DESC, touch
    """

    {sql, params}
  end

  defp body(:attribution_caps, q, prep, ctx, params) do
    {conv, params} = conversions(q, prep, ctx, params)
    {caps_sql(conv, touches(q, ctx, conv), "u"), params}
  end

  defp body(:campaign_sessions, q, prep, ctx, params),
    do: session_table(q, prep, ctx, params, "d_cmp")

  defp body(:landing_pages, q, prep, ctx, params),
    do: session_table(q, prep, ctx, params, "d_entry")

  @doc """
  The `{model_credit_fn}` of 05 §13.2 (22 §10.5): one row per credited (conversion, touch, model) with columns
  `cid`, `u`, `ts`, the `carry` columns, `model`, `mtouch` (the touch value, or `Direct` without one) and
  `credit` (> 0; a conversion's credits sum to 1 per model).

  `conv` selects `cid`, `u`, `ts` and the `carry` columns; `touches` selects `u`, `st`, `chan` and `tv`. Touches
  count when they start within `lookback` days before the conversion. `opts`: `lookback`, `half_life` (days),
  `carry` (column names) and `cap_key` (the partition of the conversion cap, default `u`). Only the newest
  `cap/0` conversions per `cap_key` and touches per user are credited.

  For touches `t1 … tn` (oldest first): `linear` gives `1/n` each, `time_decay` `2^(-Δ/h)` normalized to 1 (Δ the
  days between touch and conversion), `position_based` 40 % first, 40 % last and 20 % shared by the middle (`n =
  1`: 1, `n = 2`: 0.5 each).
  """
  @spec credits_sql(String.t(), String.t(), [String.t()], map) :: String.t()
  def credits_sql(conv, touches, models, opts) do
    within = "t.st <= c.ts AND t.st >= addDays(c.ts, -#{opts.lookback})"
    carry = Map.get(opts, :carry, [])
    key = Map.get(opts, :cap_key, "u")
    age = d().date_diff("second", "t.st", "c.ts")

    tuples =
      Enum.map_join(models, ", ", fn m ->
        "('#{m}', #{model_touch(m)}, toFloat64(#{model_credit(m)}))"
      end)

    """
    SELECT cid, u, ts#{Enum.map_join(carry, "", &", #{&1}")}, m.1 AS model, m.2 AS mtouch, m.3 AS credit
      FROM (
        SELECT *, sum(ok) OVER (PARTITION BY cid) AS n, sum(okd) OVER (PARTITION BY cid) AS nd,
               sum(w) OVER (PARTITION BY cid) AS ws,
               row_number() OVER (PARTITION BY cid ORDER BY ok DESC, st, tv) AS rk,
               row_number() OVER (PARTITION BY cid ORDER BY okd DESC, st DESC, tv) AS rkd
          FROM (
            SELECT c.cid AS cid, c.u AS u, c.ts AS ts#{Enum.map_join(carry, "", &", c.#{&1} AS #{&1}")},
                   t.tv AS tv, t.st AS st, if(#{within}, 1, 0) AS ok,
                   if(#{within} AND t.chan != 'Direct', 1, 0) AS okd,
                   if(#{within}, pow(2, -(#{age}) / #{opts.half_life * 86_400}.0), 0) AS w
              FROM (#{capped(conv, key, "ts DESC, cid DESC")}) AS c
              LEFT JOIN (#{capped(touches, "u", "st DESC, tv")}) AS t ON t.u = c.u
          )
      )
      #{d().array_join("[#{tuples}]", "m")}
      WHERE m.3 > 0\
    """
  end

  # n: in-window touches, rk: their rank oldest first (out-of-window rows after them); nd/rkd: non-direct, newest
  # first. A conversion without a touch gives its one credit on its rk = 1 row to `Direct`.
  defp model_touch("last_non_direct"), do: "if(nd > 0, tv, 'Direct')"
  defp model_touch(_), do: "if(n > 0, tv, 'Direct')"

  defp model_credit("first_touch"), do: "if(rk = 1, 1, 0)"
  defp model_credit("last_touch"), do: "if(rk = greatest(n, 1), 1, 0)"
  defp model_credit("last_non_direct"), do: "if(nd > 0, if(rkd = 1, 1, 0), if(rk = 1, 1, 0))"
  defp model_credit("linear"), do: "if(n = 0, if(rk = 1, 1, 0), ok / n)"
  defp model_credit("time_decay"), do: "if(n = 0, if(rk = 1, 1, 0), w / ws)"

  defp model_credit("position_based"),
    do:
      "if(n = 0, if(rk = 1, 1, 0), ok * multiIf(n = 1, 1, n = 2, 0.5, rk = 1 OR rk = n, 0.4, " <>
        "0.2 / greatest(n - 2.0, 1.0)))"

  @doc "The newest `cap/0` rows of `sql` per `key` in `order`."
  def capped(sql, key, order),
    do:
      "SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY #{key} ORDER BY #{order}) AS cap_rn " <>
        "FROM (#{sql})) WHERE cap_rn <= #{@cap}"

  @doc """
  The rows the caps of `credits_sql/4` leave out: one row `conversions`, `touchpoints` (`conv` and `touches` as
  there, `key` the conversion cap's partition).
  """
  @spec caps_sql(String.t(), String.t(), String.t()) :: String.t()
  def caps_sql(conv, touches, key) do
    """
    SELECT sum(cx) AS conversions, sum(tx) AS touchpoints
    FROM (
      SELECT greatest(count(), #{@cap}) - #{@cap} AS cx, 0 AS tx FROM (#{conv}) GROUP BY #{key}
      UNION ALL
      SELECT 0 AS cx, greatest(count(), #{@cap}) - #{@cap} AS tx FROM (#{touches}) GROUP BY u
    )
    """
  end

  # goal events in the range (bots, filters and test accounts excluded): cid, canonical u, ts, revenue
  defp conversions(q, prep, ctx, params) do
    {preds, params} = Enum.map_reduce(q.goals, params, &Web.goal_pred/2)

    {where, params} =
      Web.events_where(["(#{Enum.join(preds, " OR ")})"], q, prep, ctx, params)

    rev = Prop.numeric("toString(properties.`#{q.revenue}`)")

    sql = """
    SELECT uuid AS cid, #{ctx.canon_fn}(user_id) AS u, ts, #{d().if_null(rev, "0")} AS rev
        FROM #{ctx.database}.events WHERE #{where}\
    """

    {sql, params}
  end

  # the converting users' sessions from `lookback` days before the range: u, st, chan, tv (the touch value)
  defp touches(q, ctx, conv) do
    db = ctx.database
    m = &d().merge(:arg_min, &1)
    chan = Channels.sql("d_ref", "d_src", "d_med", "d_click")

    sids = """
    SELECT session_id FROM #{db}.events
          WHERE env_id = {env:UUID} AND ts >= addDays(from_ts, -#{q.lookback}) AND ts < to_ts
            AND session_id != #{@zero} AND #{ctx.canon_fn}(user_id) IN (SELECT u FROM (#{conv}))\
    """

    """
    SELECT #{ctx.canon_fn}(any(user_id)) AS u, min(start_ts) AS st, max(is_bot) AS bot,
          #{m.("referring_domain")} AS d_ref, #{m.("utm_source")} AS d_src, #{m.("utm_medium")} AS d_med,
          #{m.("utm_campaign")} AS d_cmp, #{m.("click_id")} AS d_click, #{chan} AS chan,
          concat(chan, '\\t', d_cmp, '\\t', d_src, '\\t', d_med) AS tv
        FROM #{db}.sessions
        WHERE env_id = {env:UUID} AND session_id IN (#{sids})
        GROUP BY session_id
        HAVING bot = 0\
    """
  end

  # sessions started in the range by (dim, channel): visitors, sessions, bounces, sessions with a goal
  defp session_table(q, prep, ctx, params, dim) do
    {ses, params} = Web.sessions(%{q | bots: "exclude"}, prep, ctx, params)

    sql = """
    SELECT #{dim} AS value, d_chan AS channel, #{d().uniq("u", :approx, nil)} AS vis, count() AS ses,
           countIf(bounce) AS bounces, countIf(conv) AS convs
    FROM (#{ses})
    GROUP BY value, channel
    ORDER BY ses DESC, vis DESC, value, channel
    LIMIT #{q.rows}
    """

    {sql, params}
  end
end
