defmodule Ket.Query.Attribution do
  @moduledoc """
  Attribution, campaign and landing-page reports (05 §13.2-§13.3, R-28): statements over raw `events` and the
  `sessions` table, built on the web analytics definitions of `Ket.Query.Web` (canonical visitors, a session's
  first-touch dimensions, `Ket.Query.Channels` for its channel, goals as events or path globs, filters, bots and
  test accounts).

    * `:attribution` - every goal event in the range is a conversion of its canonical user. Its touchpoints are the
      user's sessions that started within `lookback_days` (default 30) before it. One statement credits each
      conversion to one touch per model: `first_touch` (the earliest touch), `last_touch` (the latest) and
      `last_non_direct` (the latest whose channel is not Direct). A conversion without a touch (or, for
      `last_non_direct`, without a non-direct one) is credited to `Direct`. Rows: `model`, `touch`
      (`channel<TAB>campaign<TAB>source<TAB>medium`), conversions, revenue (the sum of the conversion events'
      numeric `revenue_property`, default `revenue`), converting users.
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

  @models ~w(first_touch last_touch last_non_direct)
  @group_by ~w(channel campaign source source_medium channel_campaign)
  @revenue ~r/\A\$?[A-Za-z_][A-Za-z0-9_]{0,99}\z/
  @zero "toUUID('00000000-0000-0000-0000-000000000000')"
  @max_limit 200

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
      revenue_property: %Schema{
        type: :string,
        pattern: "^\\$?[A-Za-z_][A-Za-z0-9_]{0,99}$",
        nullable: true,
        description: "numeric event property summed as revenue (default `revenue`)"
      }
    }

  @doc """
  Prepares a report: the web query parts (`Ket.Query.Web.prepare/2`, interval `day`) plus `lookback_days`,
  `revenue_property` and `limit`. `{:ok, q, prep, ctx}` where `q` is the web query with `:lookback`, `:revenue` and
  `:rows` added.
  """
  @spec prepare(map, keyword) :: {:ok, map, map, Ctx.t()} | {:error, Error.t()}
  def prepare(params, ctx_opts) do
    params = Map.new(params, fn {k, v} -> {to_string(k), v} end)
    web = Map.take(params, ~w(date_range filters goals exclude_test_accounts))

    with :ok <- check(is_list(params["goals"]) and params["goals"] != [], "goals are required"),
         {:ok, lookback} <- int(params["lookback_days"], 30, 1..90, "lookback_days"),
         {:ok, rows} <- int(params["limit"], 50, 1..@max_limit, "limit"),
         {:ok, revenue} <- revenue(params["revenue_property"]),
         {:ok, q, prep, ctx} <- Web.prepare(Map.put(web, "interval", "day"), ctx_opts) do
      {:ok, Map.merge(q, %{lookback: lookback, revenue: revenue, rows: rows}), prep, ctx}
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
  def compile(:attribution, q, prep, ctx), do: [statement(:attribution, q, prep, ctx)]

  def compile(:campaigns, q, prep, ctx),
    do: [statement(:campaign_sessions, q, prep, ctx), statement(:attribution, q, prep, ctx)]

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
    within = "t.st <= c.ts AND t.st >= addDays(c.ts, -#{q.lookback})"
    direct = &"if(coalesce(#{&1}, '') = '', 'Direct', #{&1})"

    models =
      "[('first_touch', #{direct.("ft")}), ('last_touch', #{direct.("lt")}), " <>
        "('last_non_direct', #{direct.("ln")})]"

    sql = """
    SELECT m.1 AS model, m.2 AS touch, count() AS conversions, sum(rev) AS revenue,
           #{d().uniq("u", :approx, nil)} AS users
    FROM (
      SELECT c.cid AS cid, any(c.u) AS u, any(c.rev) AS rev,
             #{d().arg_min("t.tv", "t.st", within)} AS ft,
             #{d().arg_max("t.tv", "t.st", within)} AS lt,
             #{d().arg_max("t.tv", "t.st", "#{within} AND t.chan != 'Direct'")} AS ln
      FROM (#{conv}) AS c
      LEFT JOIN (#{touches(q, ctx, conv)}) AS t ON t.u = c.u
      GROUP BY c.cid
    )
    #{d().array_join(models, "m")}
    GROUP BY model, touch
    ORDER BY model, conversions DESC, touch
    """

    {sql, params}
  end

  defp body(:campaign_sessions, q, prep, ctx, params),
    do: session_table(q, prep, ctx, params, "d_cmp")

  defp body(:landing_pages, q, prep, ctx, params),
    do: session_table(q, prep, ctx, params, "d_entry")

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
