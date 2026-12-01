defmodule Ket.Revenue.Query do
  @moduledoc """
  Revenue metrics over `revenue_events` (02 §7.8), Op `revenue.query`. Every statement reads `FINAL` (a redelivered
  event counts once, 02 §7.1), is scoped to one env, binds every value, runs under the insight limits, concurrency
  slots and result cache (`Ket.Insights.run_compiled/4`), and buckets in the query's time zone like insights.
  Amounts are micros of the env's reporting currency (converted at ingest; a row converted into an earlier
  reporting currency is re-converted into the current one at query time with today's rates). Customers are canonical users
  (`ket_canon`), so merged identities and several subscriptions of one person count as one customer.

  Metrics (`metric`):

    * `mrr` (aliases `arr`, `subscriptions`, `churn`) - per bucket end: `mrr`, `arr` (= 12 × MRR),
      `subscriptions` (paying), `trials`, `customers` (paying); per bucket the movements `new`, `expansion`,
      `contraction`, `churned`, `reactivation` (signed micros, summing to `net_new`), `new_customers`,
      `churned_customers`, `reactivated_customers`, `customer_churn_rate` (churned / customers at the bucket
      start), `gross_mrr_churn_rate` (-(churned + contraction) / MRR at the start), `net_mrr_churn_rate` (also net
      of expansion and reactivation), `arpa` (MRR / customers) and `quick_ratio` ((new + expansion + reactivation)
      / -(churned + contraction)). A subscription's MRR is the `mrr_micros` of its latest state row (`has_mrr`);
      movements compare a customer's MRR before and after each change: from 0 is `new`, or `reactivation` when the
      customer paid before; to 0 is `churned`; up `expansion`, down `contraction`. Trials count 0 MRR; a
      cancellation at period end keeps the MRR until the subscription expires.
    * `revenue` (aliases `refunds`, `arpu`) - cash per bucket: `gross` (payments), `refunds`, `chargebacks`
      (positive amounts; reversals net them), `net`, `payments`, `refund_count`, `chargeback_count`, `payers`,
      `refund_rate` (refunds / gross), `arppu` (net / payers) and `arpu` (net / active users: unique users with any
      event in the bucket; not with a breakdown).
    * `trial_conversion` - trials by the bucket they started in: `started`, `converted` (a `trial_convert` by now),
      `conversion_rate`.
    * `ltv` - cohorts of customers by the bucket of their first payment (`cohort_by: "first_payment"`) or of their
      first event (`"signup"`, which counts non-payers too): `size`, then per period since the cohort start the
      net `revenue`, the `cumulative` revenue and `ltv` (cumulative / size), for `periods` periods (default 12);
      plus `estimate`: ARPA at the range end / the mean customer churn rate per bucket.
    * `cohort_revenue` - per Ket cohort (`cohort_ids`, at most 10; members as materialized): `members`, per bucket
      `revenue` and `payers`, totals with `revenue_per_member` and `arppu`.
    * `dashboard` - `mrr`, `revenue` and `trial_conversion` together.

  `breakdown` (`product`, `plan`, `interval`, `country`, `platform`, `provider`, `currency`, `source_id`) splits
  `mrr`, `revenue` and `trial_conversion` into the top `breakdown_limit` values (by MRR or net revenue; the rest is
  `$other`); a plan change moves the subscription's MRR between values (a churn from one and a new or reactivation
  in the other, per value). `where` keeps only those values (lists per dimension), applied to each state so a
  subscription leaving the selection takes its MRR with it. `filters` are insight filters of scope `user` or
  `cohort` on the customer.
  """
  require OpenApiSpex

  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Limits, Params, Range, Validate, Vocab}
  alias Ket.Revenue.Money
  alias OpenApiSpex.Schema

  @metrics ~w(dashboard mrr arr subscriptions churn revenue refunds arpu trial_conversion ltv cohort_revenue)
  @alias %{
    "arr" => "mrr",
    "subscriptions" => "mrr",
    "churn" => "mrr",
    "refunds" => "revenue",
    "arpu" => "revenue"
  }
  @dims ~w(product plan interval country platform provider currency source_id)
  @where %{
    products: "product",
    plans: "plan",
    intervals: "interval",
    countries: "country",
    platforms: "platform",
    providers: "provider",
    currencies: "currency",
    source_ids: "source_id"
  }
  @fmt "'%Y-%m-%dT%H:%i:%S%z'"
  @reversals "('refund_reversal', 'chargeback_reversal')"
  # same-millisecond states of a subscription (Stripe's `created` has 1 s resolution, event ids no order) follow
  # the status lifecycle, then the key; unknown statuses (0) first
  @status_rank "indexOf(['incomplete', 'trialing', 'active', 'past_due', 'unpaid', 'on_hold', 'paused', 'canceled', 'incomplete_expired', 'expired'], status)"

  defmodule Where do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    @list %Schema{
      type: :array,
      items: %Schema{type: :string, maxLength: 200},
      maxItems: 100,
      nullable: true
    }

    OpenApiSpex.schema(%{
      title: "RevenueWhere",
      type: :object,
      description: "keep only these values (any listed value matches)",
      properties: %{
        products: @list,
        plans: @list,
        intervals: @list,
        countries: @list,
        platforms: @list,
        providers: @list,
        currencies: @list,
        source_ids: @list
      },
      additionalProperties: false
    })
  end

  OpenApiSpex.schema(%{
    title: "RevenueQuery",
    type: :object,
    properties: %{
      metric: %Schema{type: :string, enum: @metrics},
      date_range: Ast.DateRange.schema(),
      interval: %Schema{type: :string, enum: Vocab.intervals() -- ["minute"], nullable: true},
      breakdown: %Schema{type: :string, enum: @dims, nullable: true},
      breakdown_limit: %Schema{type: :integer, minimum: 1, nullable: true},
      filters: %Schema{type: :array, items: Ast.Filter.schema(), nullable: true},
      where: %{Where.schema() | nullable: true},
      cohort_by: %Schema{type: :string, enum: ["first_payment", "signup"], nullable: true},
      cohort_ids: %Schema{
        type: :array,
        items: %Schema{type: :string},
        maxItems: 10,
        nullable: true
      },
      periods: %Schema{type: :integer, minimum: 1, maximum: 36, nullable: true}
    },
    required: [:metric, :date_range],
    additionalProperties: false
  })

  @doc """
  Runs a metric. `opts`: the `Ket.Query.Ctx` fields (`:env_id` required) plus `:conn`, `:cache`,
  `:config_version`, `:executor` as in `Ket.Insights.run/2`.
  """
  @spec run(map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def run(params, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])

    with {:ok, ctx} <- Ctx.new(Keyword.put_new(ctx_opts, :op, "revenue.query")),
         {:ok, q} <- cast(params),
         {:ok, q, prep} <- validate(q, ctx),
         compiled = compile(q, prep, ctx),
         {:ok, results} <- Ket.Insights.run_compiled(compiled, prep, ctx, exec) do
      pairs = Map.new(Enum.zip(compiled, results), fn {c, r} -> {c.kind, r} end)
      {:ok, shape(q, prep, pairs)}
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

        {:error, Error.new(:invalid_input, "invalid revenue query", %{errors: errors})}
    end
  end

  defp cast(_), do: {:error, Error.new(:invalid_input, "revenue query must be an object")}

  defp validate(q, %Ctx{limits: limits} = ctx) do
    interval = q.interval || "day"
    tz = q.date_range.timezone || ctx.timezone
    limit = q.breakdown_limit || limits.default_breakdown
    asked = q.metric
    metric = Map.get(@alias, asked, asked)

    with :ok <- Ctx.timezone(tz),
         {:ok, range, from, to} <- Validate.range(q.date_range, interval, ctx, limits),
         {:ok, filters} <- Validate.filters(q.filters || [], limits),
         :ok <-
           check(
             Enum.all?(filters, &(&1.scope in ["user", "cohort"])),
             "revenue filters take scope user or cohort"
           ),
         :ok <-
           check(
             Range.bucket_count(from, to, interval) <= limits.max_buckets,
             "range and interval give too many buckets"
           ),
         :ok <-
           check(
             limit <= limits.max_breakdown,
             "breakdown_limit must be 1..#{limits.max_breakdown}"
           ),
         {:ok, cohorts} <- cohorts(metric, q.cohort_ids) do
      where =
        for {k, dim} <- @where,
            vs = q.where && Map.get(q.where, k),
            is_list(vs) and vs != [],
            do: {dim, vs}

      q = %{
        q
        | metric: metric,
          interval: interval,
          filters: filters,
          breakdown_limit: limit,
          cohort_ids: cohorts
      }

      {:ok, q,
       %{
         timezone: tz,
         interval: interval,
         range: range,
         from: from,
         to: to,
         where: where,
         alias: asked,
         fx: fx(Ket.Revenue.settings(Ket.ID.encode("env", Ecto.UUID.dump!(ctx.env_id))))
       }}
    end
  end

  defp cohorts("cohort_revenue", ids) when is_list(ids) and ids != [] do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      with "coh_" <> _ <- id,
           {:ok, bin} <- Ket.ID.decode(id, "coh"),
           {:ok, uuid} <- Ecto.UUID.load(bin) do
        {:cont, {:ok, acc ++ [{id, uuid}]}}
      else
        _ -> {:halt, {:error, Error.new(:invalid_input, "invalid cohort id", %{cohort_id: id})}}
      end
    end)
  end

  defp cohorts("cohort_revenue", _),
    do: {:error, Error.new(:invalid_input, "cohort_revenue needs cohort_ids")}

  defp cohorts(_, _), do: {:ok, []}

  # each currency a row may have been converted into at ingest, and its factor into the current reporting currency
  defp fx(settings) do
    cur = settings.reporting_currency
    rates = settings.fx_rates || %{}
    codes = Enum.uniq([cur | Map.keys(Money.default_usd())] ++ Map.keys(rates))
    pairs = for c <- codes, r = Money.rate(rates, c, cur), do: {c, r}
    {Enum.map(pairs, &elem(&1, 0)), Enum.map(pairs, &elem(&1, 1))}
  end

  defp check(true, _), do: :ok
  defp check(false, msg), do: {:error, Error.new(:invalid_input, msg)}

  # ---- statements -----------------------------------------------------------------------------------------------

  defp kinds("dashboard"),
    do: [:timeline, :opening, :cash, :cash_total, :users, :users_total, :trials]

  defp kinds("mrr"), do: [:timeline, :opening]
  defp kinds("revenue"), do: [:cash, :cash_total, :users, :users_total]
  defp kinds("trial_conversion"), do: [:trials]
  defp kinds("ltv"), do: [:ltv, :timeline_all, :opening_all]
  defp kinds("cohort_revenue"), do: [:cohort, :cohort_total, :cohort_size]

  @doc false
  def compile(q, prep, ctx) do
    for kind <- kinds(q.metric) do
      params = Params.new(ctx.env_id, prep.timezone, ctx.now)
      {with_sql, params} = Range.with_sql(prep.range, prep.interval, :current, params)
      {body, params} = body(kind, q, prep, ctx, params)
      comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

      %Compiled{
        kind: kind,
        sql: "WITH #{with_sql}\n" <> body,
        params: params.map,
        settings: Limits.settings(ctx.limits, comment),
        period: :current,
        interval: prep.interval,
        timezone: prep.timezone,
        plans: [:raw]
      }
    end
  end

  # rows of the env with the customer filters; `keep` = the dimension selection, `bd` = the breakdown value
  defp base(q, prep, ctx, params, opts) do
    {preds, params} = Enum.map_reduce(q.filters, params, &Filter.sql(&1, ctx, &2))

    {keep, params} =
      Enum.map_reduce(prep.where, params, fn {dim, vs}, params ->
        {p, params} = Params.bind(params, vs, "Array(String)")
        {"has(#{p}, toString(#{dim}))", params}
      end)

    bd = if opts[:breakdown] != false and q.breakdown, do: "toString(#{q.breakdown})", else: "''"
    keep = if keep == [], do: "1", else: Enum.join(keep, " AND ")
    upper = if opts[:upto] == :now, do: "now_ts + toIntervalMillisecond(1)", else: "to_ts"
    {codes, params} = Params.bind(params, elem(prep.fx, 0), "Array(String)")
    {factors, params} = Params.bind(params, elem(prep.fx, 1), "Array(Float64)")
    fx = "transform(reporting_currency, #{codes}, #{factors}, toFloat64(0))"

    sql = """
    SELECT source_id, subscription_id, event_key, kind, ts, #{ctx.canon_fn}(user_id) AS u, has_mrr,
           toInt64(round(mrr_micros * #{fx})) AS mrr, status, #{@status_rank} AS rk, is_trial,
           toInt64(round(reporting_amount_micros * #{fx})) AS amt, #{bd} AS bd, toUInt8(#{keep}) AS keep
    FROM #{ctx.database}.revenue_events FINAL
    WHERE env_id = {env:UUID} AND ts < #{upper}#{Enum.map_join(preds, "", &(" AND " <> &1))}
    """

    {sql, params}
  end

  # the customer MRR changes (`c`): per subscription the state deltas, split per breakdown value and selection, then
  # each customer's MRR before (`prev`) and after (`cur`) and the highest it was before (`peak`)
  defp changes(q, prep, ctx, params, opts) do
    {r, params} = base(q, prep, ctx, params, opts)

    w =
      "PARTITION BY source_id, subscription_id ORDER BY ts, rk, event_key ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW"

    cw = "PARTITION BY u, bd ORDER BY ts, rk, event_key, idx"

    sql = """
    ,
    r AS (#{r}),
    s AS (
      SELECT u, ts, rk, event_key, bd AS b0, keep AS k0, mrr AS m, toInt64(is_trial = 1 AND status = 'trialing') AS tr,
             lagInFrame(mrr, 1, toInt64(0)) OVER (#{w}) AS pm,
             lagInFrame(toInt64(is_trial = 1 AND status = 'trialing'), 1, toInt64(0)) OVER (#{w}) AS ptr,
             lagInFrame(bd, 1, '') OVER (#{w}) AS pbd,
             lagInFrame(keep, 1, toUInt8(0)) OVER (#{w}) AS pkeep,
             row_number() OVER (#{w}) AS rn
      FROM r WHERE has_mrr = 1
    ),
    d AS (
      SELECT u, ts, rk, event_key, tupleElement(x, 1) AS idx, tupleElement(x, 2) AS bd, tupleElement(x, 3) AS dm,
             tupleElement(x, 4) AS da, tupleElement(x, 5) AS dt
      FROM s
      ARRAY JOIN arrayFilter(y -> tupleElement(y, 6) = 1,
        if(rn = 1, [(toUInt8(1), b0, m, toInt64(m > 0), tr, k0)],
          if(b0 = pbd AND k0 = pkeep,
            [(toUInt8(1), b0, m - pm, toInt64(m > 0) - toInt64(pm > 0), tr - ptr, k0)],
            [(toUInt8(0), pbd, -pm, -toInt64(pm > 0), -ptr, pkeep), (toUInt8(1), b0, m, toInt64(m > 0), tr, k0)]))) AS x
    ),
    c1 AS (SELECT *, sum(dm) OVER (#{cw} ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS cur FROM d),
    c AS (
      SELECT *, cur - dm AS prev,
             ifNull(max(cur) OVER (#{cw} ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS peak
      FROM c1
    )
    """

    {sql, params}
  end

  # `body` (ending in its GROUP BY) ordered by `keys` and `b`, with every bucket of the range (ClickHouse: WITH FILL
  # after `sep`); filled rows get `defaults`
  defp fill(prep, body, keys, defaults, sep),
    do:
      Ket.Analytics.dialect().fill(
        body,
        keys,
        "b",
        Range.interval_sql(prep.interval),
        defaults,
        sep
      )

  defp zeros(cols), do: for(c <- cols, do: {c, "0"})

  defp bucket(prep, x), do: Range.bucket_sql(prep.interval, x)

  defp body(kind, q, prep, ctx, params) when kind in [:timeline, :timeline_all] do
    {c, params} = changes(q, prep, ctx, params, breakdown: kind == :timeline)

    series = """
      SELECT b, bd, sum(dm) AS xdm, sum(da) AS xda, sum(dt) AS xdt, sum(toInt64(cur > 0) - toInt64(prev > 0)) AS dc,
             sumIf(cur, prev <= 0 AND cur > 0 AND peak <= 0) AS new_mrr,
             sumIf(cur - prev, prev > 0 AND cur > prev) AS expansion,
             sumIf(cur - prev, prev > 0 AND cur > 0 AND cur < prev) AS contraction,
             sumIf(-prev, prev > 0 AND cur <= 0) AS churned,
             sumIf(cur, prev <= 0 AND cur > 0 AND peak > 0) AS reactivation,
             countIf(prev <= 0 AND cur > 0 AND peak <= 0) AS n_new,
             countIf(prev > 0 AND cur <= 0) AS n_churned,
             countIf(prev <= 0 AND cur > 0 AND peak > 0) AS n_react
      FROM (SELECT *, #{bucket(prep, "ts")} AS b FROM c WHERE ts >= from_ts)
      GROUP BY bd, b\
    """

    cols =
      ~w(xdm xda xdt dc new_mrr expansion contraction churned reactivation n_new n_churned n_react)

    sql = """
    #{c}
    SELECT toUnixTimestamp(b) AS t, formatDateTime(b, #{@fmt}, {tz:String}) AS bucket, bd, xdm, xda, xdt, dc,
           new_mrr, expansion, contraction, churned, reactivation, n_new, n_churned, n_react
    FROM (
    #{fill(prep, series, [{"bd", "''"}], zeros(cols), "\n  ")}
    )
    """

    {sql, params}
  end

  defp body(kind, q, prep, ctx, params) when kind in [:opening, :opening_all] do
    {c, params} = changes(q, prep, ctx, params, breakdown: kind == :opening)

    sql = """
    #{c}
    SELECT bd, sum(dm), sum(da), sum(dt), sum(toInt64(cur > 0) - toInt64(prev > 0))
    FROM c WHERE ts < from_ts GROUP BY bd
    """

    {sql, params}
  end

  defp body(kind, q, prep, ctx, params) when kind in [:cash, :cash_total] do
    {r, params} = base(q, prep, ctx, params, [])

    aggs = """
    sumIf(amt, amt > 0 AND kind NOT IN #{@reversals}) AS gross,
    -sumIf(amt, kind IN ('refund', 'refund_reversal')) AS refunds,
    -sumIf(amt, kind IN ('chargeback', 'chargeback_reversal')) AS chargebacks,
    sum(amt) AS net,
    countIf(amt > 0 AND kind NOT IN #{@reversals}) AS payments,
    countIf(kind = 'refund') AS refund_count,
    countIf(kind = 'chargeback') AS chargeback_count,
    uniqExactIf(u, amt > 0 AND kind NOT IN #{@reversals}) AS payers
    """

    rows = "FROM (#{r}) WHERE ts >= from_ts AND amt != 0 AND keep = 1"

    sql =
      if kind == :cash,
        do: """
        SELECT toUnixTimestamp(b) AS t, formatDateTime(b, #{@fmt}, {tz:String}) AS bucket, bd,
               gross, refunds, chargebacks, net, payments, refund_count, chargeback_count, payers
        FROM (
        #{fill(prep, "  SELECT #{bucket(prep, "ts")} AS b, bd, #{aggs} #{rows}\n  GROUP BY bd, b", [{"bd", "''"}], zeros(~w(gross refunds chargebacks net payments refund_count chargeback_count payers)), " ")}
        )
        """,
        else: "SELECT bd, #{aggs} #{rows} GROUP BY bd"

    {sql, params}
  end

  defp body(kind, q, prep, ctx, params) when kind in [:users, :users_total] do
    {preds, params} = Enum.map_reduce(q.filters, params, &Filter.sql(&1, ctx, &2))

    where =
      Enum.join(
        ["env_id = {env:UUID}", "ts >= from_ts", "ts < to_ts", "is_bot = 0" | preds],
        " AND "
      )

    agg = "uniq(#{ctx.canon_fn}(user_id))"

    sql =
      if kind == :users,
        do: """
        SELECT toUnixTimestamp(b) AS t, users FROM (
        #{fill(prep, "  SELECT #{bucket(prep, "ts")} AS b, #{agg} AS users FROM #{ctx.database}.events WHERE #{where}\n  GROUP BY b", [], zeros(["users"]), " ")}
        )
        """,
        else: "SELECT #{agg} FROM #{ctx.database}.events WHERE #{where}"

    {sql, params}
  end

  defp body(:trials, q, prep, ctx, params) do
    {r, params} = base(q, prep, ctx, params, upto: :now)

    series = """
      SELECT #{bucket(prep, "st")} AS b, tbd, count() AS started, countIf(conv) AS converted
      FROM (
        SELECT source_id, subscription_id, minIf(ts, kind = 'trial_start') AS st,
               countIf(kind = 'trial_convert') > 0 AS conv, argMinIf(bd, ts, kind = 'trial_start') AS tbd
        FROM (#{r}) WHERE keep = 1
        GROUP BY source_id, subscription_id
        HAVING countIf(kind = 'trial_start') > 0
      )
      WHERE st >= from_ts AND st < to_ts
      GROUP BY tbd, b\
    """

    sql = """
    SELECT toUnixTimestamp(b) AS t, formatDateTime(b, #{@fmt}, {tz:String}) AS bucket, tbd, started, converted
    FROM (
    #{fill(prep, series, [{"tbd", "''"}], zeros(~w(started converted)), " ")}
    )
    """

    {sql, params}
  end

  defp body(:ltv, q, prep, ctx, params) do
    {r, params} = base(q, prep, ctx, params, upto: :now, breakdown: false)
    unit = Range.interval_sql(prep.interval) |> String.downcase()
    periods = q.periods || 12

    # the signup cohort takes the same customer filters as the revenue it is divided into
    {preds, params} = Enum.map_reduce(q.filters, params, &Filter.sql(&1, ctx, &2))

    first =
      if q.cohort_by == "signup",
        do: """
        SELECT #{ctx.canon_fn}(user_id) AS u, min(ts) AS first FROM #{ctx.database}.events
        WHERE env_id = {env:UUID} AND ts < to_ts AND is_bot = 0#{Enum.map_join(preds, "", &(" AND " <> &1))} GROUP BY u
        """,
        else:
          "SELECT u, minIf(ts, amt > 0) AS first FROM p GROUP BY u HAVING countIf(amt > 0) > 0"

    sql = """
    ,
    p AS (SELECT u, ts, amt FROM (#{r}) WHERE amt != 0 AND keep = 1),
    f AS (SELECT u, first, #{bucket(prep, "first")} AS cb FROM (#{first}) WHERE first >= from_ts AND first < to_ts)
    SELECT toUnixTimestamp(y.cb) AS t, formatDateTime(y.cb, #{@fmt}, {tz:String}) AS bucket, y.size,
           ifNull(x.k, -1) AS k, ifNull(x.rev, 0) AS rev
    FROM (SELECT cb, count() AS size FROM f GROUP BY cb) AS y
    LEFT JOIN (
      SELECT cb, k, sum(amt) AS rev FROM (
        SELECT f.cb AS cb, dateDiff('#{unit}', f.cb, #{bucket(prep, "p.ts")}) AS k, p.amt AS amt
        FROM p INNER JOIN f ON p.u = f.u
      )
      WHERE k >= 0 AND k < #{periods}
      GROUP BY cb, k
    ) AS x ON x.cb = y.cb
    ORDER BY t, k
    SETTINGS join_use_nulls = 1
    """

    {sql, params}
  end

  defp body(kind, q, prep, ctx, params) when kind in [:cohort, :cohort_total, :cohort_size] do
    {ids, params} = Params.bind(params, Enum.map(q.cohort_ids, &elem(&1, 1)), "Array(String)")

    members = """
    SELECT toString(cohort_id) AS cid, user_id AS mu FROM #{ctx.database}.cohort_members FINAL
    WHERE env_id = {env:UUID} AND has(#{ids}, toString(cohort_id)) AND is_deleted = 0
    """

    if kind == :cohort_size do
      {"SELECT cid, count() FROM (#{members}) GROUP BY cid", params}
    else
      {r, params} = base(q, prep, ctx, params, breakdown: false)

      join = """
      FROM (SELECT * FROM (#{r}) WHERE ts >= from_ts AND amt != 0 AND keep = 1) AS x
      INNER JOIN (#{members}) AS m ON x.u = m.mu
      """

      aggs = "sum(x.amt) AS rev, uniqExactIf(x.u, x.amt > 0) AS payers"

      sql =
        if kind == :cohort,
          do: """
          SELECT toUnixTimestamp(b) AS t, formatDateTime(b, #{@fmt}, {tz:String}) AS bucket, cid, rev, payers FROM (
          #{fill(prep, "  SELECT #{bucket(prep, "x.ts")} AS b, m.cid AS cid, #{aggs} #{join}\n  GROUP BY cid, b", [{"cid", "''"}], zeros(~w(rev payers)), " ")}
          )
          """,
          else: "SELECT m.cid AS cid, #{aggs} #{join} GROUP BY cid"

      {sql, params}
    end
  end

  # ---- shaping --------------------------------------------------------------------------------------------------

  defp shape(q, prep, pairs) do
    base = %{
      metric: prep.alias,
      interval: prep.interval,
      timezone: prep.timezone,
      breakdown: q.breakdown,
      meta: meta(pairs)
    }

    Map.merge(base, shape_metric(q.metric, q, pairs))
  end

  defp meta(pairs) do
    metas = pairs |> Map.values() |> Enum.map(& &1.meta)
    ats = for %{computed_at: at} <- metas, do: at

    %{
      query_ms: metas |> Enum.map(&(&1[:query_ms] || 0)) |> Enum.sum(),
      cached: metas != [] and Enum.all?(metas, & &1[:cached]),
      computed_at: if(ats != [], do: Enum.min(ats, DateTime))
    }
  end

  defp shape_metric("dashboard", q, pairs) do
    %{
      mrr: mrr(q, pairs[:timeline], pairs[:opening]),
      revenue: revenue(q, pairs),
      trial_conversion: trials(q, pairs[:trials])
    }
  end

  defp shape_metric("mrr", q, pairs), do: mrr(q, pairs[:timeline], pairs[:opening])
  defp shape_metric("revenue", q, pairs), do: revenue(q, pairs)
  defp shape_metric("trial_conversion", q, pairs), do: trials(q, pairs[:trials])
  defp shape_metric("ltv", q, pairs), do: ltv(q, pairs)
  defp shape_metric("cohort_revenue", q, pairs), do: cohort_revenue(q, pairs)

  # -- mrr

  @move ~w(dm da dt dc new expansion contraction churned reactivation n_new n_churned n_react)a

  defp mrr(q, timeline, opening) do
    open =
      Map.new(opening.rows, fn [bd, m, a, t, c] ->
        {bd, %{mrr: m, subs: a, trials: t, customers: c}}
      end)

    groups =
      timeline.rows
      |> Enum.map(fn [t, bucket, bd | vals] ->
        {bd, t, bucket, Map.new(Enum.zip(@move, vals))}
      end)
      |> Enum.group_by(&elem(&1, 0))

    buckets = buckets(timeline.rows)
    zero = Map.new(@move, &{&1, 0})
    zopen = %{mrr: 0, subs: 0, trials: 0, customers: 0}

    series =
      for bd <- Enum.uniq(Map.keys(groups) ++ Map.keys(open)) do
        by_t = Map.new(groups[bd] || [], fn {_, t, _, v} -> {t, v} end)
        {bd, Map.get(open, bd, zopen), for({t, b} <- buckets, do: {t, b, Map.get(by_t, t, zero)})}
      end

    series =
      series
      |> top(q, fn {_, o, pts} -> o.mrr + Enum.sum(Enum.map(pts, fn {_, _, v} -> v.dm end)) end)
      |> Enum.map(fn {bd, o, pts} -> mrr_series(bd, o, pts, q.breakdown) end)

    %{series: series}
  end

  defp mrr_series(bd, o, pts, breakdown) do
    {data, last} =
      Enum.map_reduce(pts, o, fn {t, bucket, v}, s ->
        e = %{
          mrr: s.mrr + v.dm,
          subs: s.subs + v.da,
          trials: s.trials + v.dt,
          customers: s.customers + v.dc
        }

        net = v.new + v.expansion + v.contraction + v.churned + v.reactivation

        point = %{
          bucket: iso(bucket),
          ts: t,
          mrr: e.mrr,
          arr: e.mrr * 12,
          subscriptions: e.subs,
          trials: e.trials,
          customers: e.customers,
          new: v.new,
          expansion: v.expansion,
          contraction: v.contraction,
          churned: v.churned,
          reactivation: v.reactivation,
          net_new: net,
          new_customers: v.n_new,
          churned_customers: v.n_churned,
          reactivated_customers: v.n_react,
          customer_churn_rate: rate(v.n_churned, s.customers),
          gross_mrr_churn_rate: rate(-(v.churned + v.contraction), s.mrr),
          net_mrr_churn_rate:
            rate(-(v.churned + v.contraction + v.expansion + v.reactivation), s.mrr),
          arpa: if(e.customers > 0, do: div(e.mrr, e.customers)),
          quick_ratio: rate(v.new + v.expansion + v.reactivation, -(v.churned + v.contraction))
        }

        {point, e}
      end)

    sum = fn k -> data |> Enum.map(&Map.fetch!(&1, k)) |> Enum.sum() end

    %{
      breakdown: if(breakdown, do: bd),
      mrr: last.mrr,
      arr: last.mrr * 12,
      subscriptions: last.subs,
      trials: last.trials,
      customers: last.customers,
      arpa: if(last.customers > 0, do: div(last.mrr, last.customers)),
      totals:
        Map.new(
          ~w(new expansion contraction churned reactivation net_new new_customers churned_customers reactivated_customers)a,
          &{&1, sum.(&1)}
        ),
      data: data
    }
  end

  # -- revenue

  @cash ~w(gross refunds chargebacks net payments refund_count chargeback_count payers)a

  defp revenue(q, pairs) do
    # active users are only meaningful without a breakdown
    users = if q.breakdown, do: %{}, else: Map.new(pairs[:users].rows, fn [t, n] -> {t, n} end)
    [[total_users]] = pairs[:users_total].rows
    total_users = if q.breakdown, do: nil, else: total_users

    totals =
      Map.new(pairs[:cash_total].rows, fn [bd | vals] -> {bd, Map.new(Enum.zip(@cash, vals))} end)

    buckets = buckets(pairs[:cash].rows)
    zero = Map.new(@cash, &{&1, 0})

    groups =
      pairs[:cash].rows
      |> Enum.group_by(fn [_, _, bd | _] -> bd end, fn [t, _, _ | vals] ->
        {t, Map.new(Enum.zip(@cash, vals))}
      end)
      |> Map.new(fn {bd, list} -> {bd, Map.new(list)} end)

    series =
      for bd <- Enum.uniq(Map.keys(groups) ++ Map.keys(totals)) do
        {bd, Map.get(totals, bd, zero),
         for({t, b} <- buckets, do: {t, b, get_in(groups, [bd, t]) || zero})}
      end
      |> top(q, fn {_, tot, _} -> tot.net end)
      |> Enum.map(&cash_series(&1, q.breakdown, users, total_users))

    %{series: series}
  end

  defp cash_series({bd, tot, pts}, breakdown, users, total_users) do
    %{
      breakdown: if(breakdown, do: bd),
      totals: derived(tot, total_users),
      data:
        for({t, b, v} <- pts, do: v |> derived(users[t]) |> Map.merge(%{bucket: iso(b), ts: t}))
    }
  end

  defp derived(v, users) do
    Map.merge(v, %{
      refund_rate: rate(v.refunds, v.gross),
      arppu: if(v.payers > 0, do: div(v.net, v.payers)),
      active_users: users,
      arpu: if(is_integer(users) and users > 0, do: div(v.net, users))
    })
  end

  # -- trials

  defp trials(q, res) do
    buckets = buckets(res.rows)

    groups =
      res.rows
      |> Enum.group_by(fn [_, _, bd | _] -> bd end, fn [t, _, _, s, c] -> {t, {s, c}} end)
      |> Map.new(fn {bd, list} -> {bd, Map.new(list)} end)

    series =
      for {bd, by_t} <- groups do
        pts = for {t, b} <- buckets, do: {t, b, Map.get(by_t, t, {0, 0})}
        {bd, nil, pts}
      end
      |> top(q, fn {_, _, pts} -> pts |> Enum.map(fn {_, _, {s, _}} -> s end) |> Enum.sum() end)
      |> Enum.map(fn {bd, _, pts} ->
        data =
          for {t, b, {s, c}} <- pts,
              do: %{bucket: iso(b), ts: t, started: s, converted: c, conversion_rate: rate(c, s)}

        started = data |> Enum.map(& &1.started) |> Enum.sum()
        converted = data |> Enum.map(& &1.converted) |> Enum.sum()

        %{
          breakdown: if(q.breakdown, do: bd),
          started: started,
          converted: converted,
          conversion_rate: rate(converted, started),
          data: data
        }
      end)

    %{series: series}
  end

  # -- ltv

  defp ltv(q, pairs) do
    periods = q.periods || 12

    cohorts =
      pairs[:ltv].rows
      |> Enum.group_by(fn [t, b, size | _] -> {t, b, size} end, fn [_, _, _, k, rev] ->
        {k, rev}
      end)
      |> Enum.sort()
      |> Enum.map(&ltv_cohort(&1, periods))

    m = List.first(mrr(%{q | breakdown: nil}, pairs[:timeline_all], pairs[:opening_all]).series)
    {arpa, churn} = arpa_churn(m)

    %{
      cohort_by: q.cohort_by || "first_payment",
      periods: periods,
      cohorts: cohorts,
      estimate: if(arpa && churn && churn > 0, do: round(arpa / churn)),
      arpa: arpa,
      mean_customer_churn_rate: churn && Float.round(churn, 6)
    }
  end

  defp ltv_cohort({{t, b, size}, revs}, periods) do
    by_k = Map.new(revs)

    {data, _} =
      Enum.map_reduce(0..(periods - 1), 0, fn k, acc ->
        rev = Map.get(by_k, k, 0)
        cum = acc + rev
        {%{period: k, revenue: rev, cumulative: cum, ltv: if(size > 0, do: div(cum, size))}, cum}
      end)

    %{cohort: iso(b), ts: t, size: size, data: data}
  end

  # ARPA at the end and the mean customer churn rate of the buckets that have one
  defp arpa_churn(nil), do: {nil, nil}

  defp arpa_churn(m) do
    case for %{customer_churn_rate: r} <- m.data, r != nil, do: r do
      [] -> {m.arpa, nil}
      rates -> {m.arpa, Enum.sum(rates) / length(rates)}
    end
  end

  # -- cohort revenue

  defp cohort_revenue(q, pairs) do
    sizes = Map.new(pairs[:cohort_size].rows, fn [cid, n] -> {cid, n} end)
    totals = Map.new(pairs[:cohort_total].rows, fn [cid, rev, payers] -> {cid, {rev, payers}} end)
    buckets = buckets(pairs[:cohort].rows)

    by_cohort =
      pairs[:cohort].rows
      |> Enum.group_by(fn [_, _, cid | _] -> cid end, fn [t, _, _, rev, payers] ->
        {t, {rev, payers}}
      end)
      |> Map.new(fn {cid, list} -> {cid, Map.new(list)} end)

    cohorts =
      for {id, uuid} <- q.cohort_ids do
        members = Map.get(sizes, uuid, 0)
        {rev, payers} = Map.get(totals, uuid, {0, 0})
        pts = Map.get(by_cohort, uuid, %{})

        %{
          cohort_id: id,
          members: members,
          revenue: rev,
          payers: payers,
          revenue_per_member: if(members > 0, do: div(rev, members)),
          arppu: if(payers > 0, do: div(rev, payers)),
          data:
            for {t, b} <- buckets do
              {r, p} = Map.get(pts, t, {0, 0})
              %{bucket: iso(b), ts: t, revenue: r, payers: p}
            end
        }
      end

    %{cohorts: cohorts}
  end

  # -- helpers

  # every bucket any group has (WITH FILL gives the full list per group)
  defp buckets(rows) do
    rows
    |> Enum.map(fn [t, b | _] -> {t, b} end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.sort()
  end

  # the top `breakdown_limit` groups by `score`; the rest summed into `$other`
  defp top(groups, %{breakdown: nil}, _score), do: groups

  defp top(groups, q, score) do
    sorted = Enum.sort_by(groups, &{-score.(&1), elem(&1, 0)})
    {keep, rest} = Enum.split(sorted, q.breakdown_limit)
    if rest == [], do: keep, else: keep ++ [Enum.reduce(rest, &merge/2) |> put_elem(0, "$other")]
  end

  defp merge({_, a, pa}, {_, b, pb}) do
    pts = Enum.zip_with(pa, pb, fn {t, bk, x}, {_, _, y} -> {t, bk, add(x, y)} end)
    {"$other", add(a, b), pts}
  end

  defp add(nil, nil), do: nil
  defp add(%{} = a, %{} = b), do: Map.merge(a, b, fn _, x, y -> x + y end)
  defp add({a, b}, {c, d}), do: {a + c, b + d}

  defp rate(_n, d) when not is_number(d) or d == 0, do: nil
  defp rate(n, d), do: Float.round(n / d, 6)

  defp iso(s), do: Regex.replace(~r/([+-]\d\d)(\d\d)\z/, s, "\\1:\\2")
end
