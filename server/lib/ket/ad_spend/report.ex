defmodule Ket.AdSpend.Report do
  @moduledoc """
  `ad_spend.report` (22 §10.1-§10.4, R-41b): spend joined with Ket's own attribution into cost per conversion, cost
  per customer and ROAS, next to the platforms' reported numbers.

  The statements of `Ket.Query.AdSpend` give the spend rows, the touches of the range's sessions and every goal's
  conversions credited to one touch by `model`; `Ket.AdSpend.Mapping` gives spend rows and touches their identity
  and this module groups both sides by `group_by`:

    * spend-side keys: `platform`, `campaign` (the identity: a spend campaign, a manual map or a platform's
      `(other)`), `channel` (the platform's paid channel), `source` and `channel_source` (the touch's or row's
      `utm_source` when it is an alias of the identity's platform, else the platform's first alias);
    * id-limited keys: `ad_group` / `ad` (spend rows by their ids; conversions only through `utm_term` /
      `utm_content` id matches) and `utm_medium` / `utm_content` / `utm_term` (conversions by the touch's value;
      spend only from rows that carry it). A row with no record on one side shows null there ("—"), and records
      without a key go to a `none` row of their side, never to a wrong number.

  Spend no touch maps to is the `unattributed` row; conversions whose touch maps to no spend the `unpaid` row
  (`include_unpaid`). Totals are the paid ones: every spend, mapped conversions. Series by day or week split by
  platform or campaign (top 10 by spend, the rest `Other`). `compare` (`previous` or a custom `compare_range`)
  adds each value's `previous` and its relative `change`.
  """
  alias Ket.AdSpend.{Goals, Mapping, Settings}
  alias Ket.Error
  alias Ket.Query.AdSpend, as: Q
  alias Ket.Query.{Ast, Attribution, Result, Validate}
  alias Ket.Revenue.Money

  @models Attribution.models()
  @group_bys ~w(channel channel_source platform source campaign ad_group ad utm_medium utm_content utm_term)
  @limited ~w(ad_group ad utm_medium utm_content utm_term)
  @splits ~w(none platform campaign)
  @top_splits 10
  @micros 1_000_000

  @doc "The attribution models."
  def models, do: @models
  @doc "The `group_by` values."
  def group_bys, do: @group_bys
  @doc "The `split_by` values."
  def splits, do: @splits

  @doc """
  Runs the report for `env` (`%{settings, maps, reporting_currency, fx_rates}` from `Ket.AdSpend`). `input`: the
  Op input (atom keys). `opts`: the `Ket.Query.Ctx` fields (`env_id`, `timezone`, `database`, `canon_fn`, `now`,
  `request_id`) and `:conn`, `:cache`, `:config_version`, `:executor`.
  """
  @spec run(map, map, keyword) :: {:ok, map} | {:error, Error.t()}
  def run(env, input, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    settings = env.settings

    ctx_opts =
      Keyword.merge(ctx_opts, op: "ad_spend.report", test_account_filters: tests(settings))

    with {:ok, p} <- params(input, settings),
         {:ok, goals} <- goals(input[:goals], settings),
         {:ok, q, prep, ctx} <- Q.prepare(query(input, p), ctx_opts),
         {:ok, compiled_goals} <- compile_goals(goals, ctx),
         opts = %{
           goals: compiled_goals,
           model: p.model,
           lookback: p.lookback,
           half_life: p.half_life,
           fx: fx(env)
         },
         {:ok, cur} <- period(q, prep, ctx, :current, opts, exec),
         {:ok, prev} <- compare(input, p, {q, prep, ctx, ctx_opts}, opts, exec) do
      maps = Mapping.compile_maps(env.maps)
      aliases = Settings.aliases(settings)
      built = build(cur, goals, maps, aliases, p)
      prev_built = prev && build(prev, goals, maps, aliases, p)
      {:ok, shape(built, prev_built, goals, p, prep, env, cur ++ (prev || []))}
    end
  end

  @doc """
  The spend rows and session touches of a range with their identities (no goals): for suggestions, previews and
  `campaigns.report`'s spend columns. `{:ok, %{index, linked_rows, touches}}`.
  """
  @spec context(map, map, keyword) :: {:ok, map} | {:error, Error.t()}
  def context(env, input, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    ctx_opts = Keyword.put(ctx_opts, :op, "ad_spend.context")

    with {:ok, q, prep, ctx} <- Q.prepare(Map.take(input, [:date_range]), ctx_opts),
         {:ok, [ses, spend]} <-
           run_compiled(
             Q.compile(q, prep, ctx, :current, %{}, [:spend_sessions, :spend_rows]),
             prep,
             ctx,
             exec
           ) do
      maps = Mapping.compile_maps(env.maps)

      ix =
        Mapping.index(
          spend_rows(spend),
          maps,
          Mapping.alias_index(Settings.aliases(env.settings))
        )

      touches = for [tv, n] <- ses.rows, do: {Mapping.parse(tv), int(n)}

      linked =
        MapSet.new(for {t, _} <- touches, {id, _} <- [Mapping.touch_identity(ix, t)], do: id)

      {:ok, %{index: ix, touches: touches, linked_rows: Mapping.link(ix, linked)}}
    end
  end

  @doc """
  The events of a range that carry a `revenue` property most often (`add_goal` fixes, #544):
  `{:ok, [{event, count}]}`, at most 5.
  """
  @spec revenue_events(map, keyword) :: {:ok, [{String.t(), integer}]} | {:error, Error.t()}
  def revenue_events(input, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    ctx_opts = Keyword.put(ctx_opts, :op, "ad_spend.diagnose")

    with {:ok, q, prep, ctx} <- Q.prepare(Map.take(input, [:date_range]), ctx_opts),
         {:ok, [res]} <-
           run_compiled(
             Q.compile(q, prep, ctx, :current, %{}, [:revenue_events]),
             prep,
             ctx,
             exec
           ) do
      {:ok, for([e, n] <- res.rows, do: {to_string(e), int(n)})}
    end
  end

  # --- input ----------------------------------------------------------------------------------------------------

  defp params(input, settings) do
    p = %{
      model: input[:model] || "last_non_direct",
      lookback: input[:lookback_days] || 30,
      half_life: input[:half_life_days] || 7,
      group_by: input[:group_by] || "campaign",
      split_by: input[:split_by] || "none",
      interval: input[:interval] || "day",
      include_unpaid: input[:include_unpaid] != false,
      filter_test_accounts:
        Map.get(input, :filter_test_accounts) |> default(settings.filter_test_accounts),
      limit: input[:limit] || 100
    }

    check_params(p)
  end

  defp check_params(p) do
    checks = [
      {p.model in @models, "model is one of #{Enum.join(@models, ", ")}"},
      {p.lookback in 1..180, "lookback_days must be 1..180"},
      {p.half_life in 1..90, "half_life_days must be 1..90"},
      {p.group_by in @group_bys, "group_by is one of #{Enum.join(@group_bys, ", ")}"},
      {p.split_by in @splits, "split_by is one of #{Enum.join(@splits, ", ")}"},
      {p.interval in ~w(day week), "interval is day or week"},
      {p.limit in 1..1000, "limit must be 1..1000"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, p}
      {_, msg} -> bad(msg)
    end
  end

  defp default(nil, d), do: d
  defp default(v, _d), do: v

  defp query(input, p),
    do: %{
      "date_range" => input[:date_range],
      "filters" => input[:filters],
      "exclude_test_accounts" => p.filter_test_accounts
    }

  @doc false
  # the settings' test-account filters as `Ast.Filter` structs
  def tests(settings) do
    case cast_filters(settings.test_account_filters || [], "test-account filters") do
      {:ok, f} -> f
      _ -> []
    end
  end

  @doc false
  # a list of insight filters (maps) as `Ast.Filter` structs
  def cast_filters(list, what) do
    case OpenApiSpex.cast_value(list, %OpenApiSpex.Schema{
           type: :array,
           items: Ast.Filter.schema()
         }) do
      {:ok, f} -> {:ok, f}
      {:error, _} -> bad("invalid #{what}")
    end
  end

  @doc false
  # the report's goals: the input's or the settings' defaults, cast, resolved and checked
  def goals(input_goals, settings) do
    {:ok, defaults} = Goals.cast(settings.goals || [], allow_saved: false)
    given = if input_goals in [nil, []], do: Enum.map(defaults, &Goals.dump/1), else: input_goals

    with :ok <- if(given == [], do: no_goals(), else: :ok),
         {:ok, goals} <- wrap(Goals.cast(given, min: 1)),
         {:ok, goals} <- wrap(Goals.resolve(goals, defaults)),
         :ok <- wrap(check_tables(goals)) do
      {:ok, goals}
    end
  end

  defp no_goals,
    do:
      {:error,
       Error.new(
         :invalid_input,
         "set a goal: pass goals or save default goals in the ad spend settings",
         %{
           reason: "no_goals"
         }
       )}

  defp check_tables(goals) do
    Enum.reduce_while(goals, :ok, fn g, :ok ->
      case Goals.check_table(g) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp wrap({:error, msg}) when is_binary(msg), do: bad(msg)
  defp wrap(other), do: other

  # the event goals' insight filters, cast and checked like the report's own
  @doc false
  def compile_goals(goals, ctx) do
    goals
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {g, i}, {:ok, acc} ->
      with {:ok, f} <- cast_filters(Map.get(g, :filters, []), "goal filters"),
           {:ok, f} <- Validate.filters(f, ctx.limits) do
        {:cont, {:ok, acc ++ [Goals.compile(g, i, f)]}}
      else
        e -> {:halt, e}
      end
    end)
  end

  # units of the reporting currency per unit of every known currency
  @doc false
  def fx(env) do
    rep = env.reporting_currency

    (Map.keys(Money.default_usd()) ++ Map.keys(env.fx_rates))
    |> Enum.uniq()
    |> Enum.flat_map(fn c ->
      case Money.rate(env.fx_rates, c, rep) do
        nil -> []
        r -> [{c, r}]
      end
    end)
    |> Map.new()
  end

  defp period(q, prep, ctx, period, opts, exec),
    do: run_compiled(Q.compile(q, prep, ctx, period, opts), prep, ctx, exec)

  defp compare(input, p, {q, prep, ctx, ctx_opts}, opts, exec) do
    case input[:compare] || "none" do
      "none" ->
        {:ok, nil}

      "previous" ->
        period(q, prep, ctx, :previous, opts, exec)

      "custom" ->
        custom(input, p, ctx_opts, opts, exec)

      _ ->
        bad("compare is none, previous or custom")
    end
  end

  defp custom(%{compare_range: range} = input, p, ctx_opts, opts, exec) when is_map(range) do
    with {:ok, q, prep, ctx} <- Q.prepare(%{query(input, p) | "date_range" => range}, ctx_opts),
         do: period(q, prep, ctx, :current, opts, exec)
  end

  defp custom(_input, _p, _ctx_opts, _opts, _exec), do: bad("compare custom needs compare_range")

  defp run_compiled(compiled, prep, ctx, exec) do
    Ket.Insights.run_compiled(compiled, prep, ctx, exec)
  end

  # --- rows -----------------------------------------------------------------------------------------------------

  @doc false
  def spend_rows(%Result{rows: rows}) do
    for [date, src, p, cid, cname, gid, gname, aid, us, um, uc, ucn, ut, spend, imp, clk, rc, rv] <-
          rows do
      %{
        date: to_date(date),
        source: to_string(src),
        platform: p,
        campaign_id: cid,
        campaign_name: cname,
        ad_group_id: gid,
        ad_group_name: gname,
        ad_id: aid,
        utm_source: us,
        utm_medium: um,
        utm_campaign: uc,
        utm_content: ucn,
        utm_term: ut,
        spend: int(spend),
        impressions: int(imp),
        clicks: int(clk),
        reported_conversions: num(rc),
        reported_value: int(rv)
      }
    end
  end

  # one period: spend rows and conversions grouped by the key, plus the side rows and the series
  defp build([conv, ses, spend, caps], goals, maps, aliases, p) do
    rows = spend_rows(spend)
    ix = Mapping.index(rows, maps, Mapping.alias_index(aliases))
    ids = memo_identities(ix, conv.rows, ses.rows)

    linked = ids |> Map.values() |> Enum.reject(&is_nil/1) |> MapSet.new()
    linked_rows = Mapping.link(ix, linked)
    ctx = %{ix: ix, aliases: aliases, p: p, groups: ad_group_names(rows)}

    acc = %{rows: %{}, unattributed: new(), unpaid: new(), series: %{}}

    acc =
      Enum.reduce(linked_rows, acc, fn r, acc ->
        series = series_key(ctx, r.date, split_spend(ctx, r))

        if r.identity == :unattributed do
          acc
          |> update_in([:unattributed], &add_spend(&1, r))
          |> add_series(series, &add_spend(&1, r))
        else
          {key, fields} = key(ctx, :spend, r.identity, r)

          acc
          |> put_row(key, fields, &add_spend(&1, r))
          |> add_series(series, &add_spend(&1, r))
        end
      end)

    acc =
      Enum.reduce(conv.rows, acc, fn [g, tv, day, n, amount, _users], acc ->
        c = %{goal: int(g), n: num(n), amount: num(amount)}

        case ids[tv] do
          nil ->
            update_in(acc, [:unpaid], &add_conv(&1, c))

          id ->
            t = Mapping.parse(tv)
            {key, fields} = key(ctx, :conv, id, t)
            series = series_key(ctx, to_date(day), split_conv(ctx, id))

            acc
            |> put_row(key, fields, &add_conv(&1, c))
            |> add_series(series, &add_conv(&1, c))
        end
      end)

    capped = caps_counts(caps)

    truncated =
      length(conv.rows) > Q.max_rows() or length(spend.rows) > Q.max_rows() or
        length(ses.rows) > Q.max_touches() or capped != %{conversions: 0, touchpoints: 0}

    coverage = coverage(linked_rows)

    Map.merge(acc, %{
      goals: goals,
      truncated: truncated,
      truncated_counts: capped,
      coverage: coverage,
      ix: ix
    })
  end

  defp caps_counts(%Result{rows: [[c, t]]}), do: %{conversions: int(c), touchpoints: int(t)}
  defp caps_counts(_), do: %{conversions: 0, touchpoints: 0}

  defp memo_identities(ix, conv_rows, ses_rows) do
    tvs = Enum.map(conv_rows, &Enum.at(&1, 1)) ++ Enum.map(ses_rows, &hd/1)

    tvs
    |> Enum.uniq()
    |> Map.new(fn tv ->
      case Mapping.touch_identity(ix, Mapping.parse(tv)) do
        nil -> {tv, nil}
        {id, _rule} -> {tv, id}
      end
    end)
  end

  defp ad_group_names(rows),
    do:
      for(
        r <- rows,
        r.ad_group_id != "",
        into: %{},
        do: {{r.platform, r.ad_group_id}, r.ad_group_name}
      )

  defp coverage(rows) do
    total = Enum.sum_by(rows, & &1.spend)
    mapped = rows |> Enum.reject(&(&1.identity == :unattributed)) |> Enum.sum_by(& &1.spend)
    if total > 0, do: mapped / total
  end

  defp new,
    do: %{
      spend: 0,
      impressions: 0,
      clicks: 0,
      rconv: 0.0,
      rvalue: 0,
      goals: %{},
      has_spend: false,
      has_conv: false
    }

  defp add_spend(a, r),
    do: %{
      a
      | spend: a.spend + r.spend,
        impressions: a.impressions + r.impressions,
        clicks: a.clicks + r.clicks,
        rconv: a.rconv + r.reported_conversions,
        rvalue: a.rvalue + r.reported_value,
        has_spend: true
    }

  defp add_conv(a, c),
    do: %{
      a
      | goals:
          Map.update(a.goals, c.goal, {c.n, c.amount}, fn {n, v} -> {n + c.n, v + c.amount} end),
        has_conv: true
    }

  defp put_row(acc, key, fields, fun) do
    update_in(acc, [:rows, Access.key(key, %{fields: fields, m: new()})], fn row ->
      %{row | m: fun.(row.m)}
    end)
  end

  defp add_series(acc, key, fun),
    do: update_in(acc, [:series, Access.key(key, new())], fun)

  # --- keys -----------------------------------------------------------------------------------------------------

  defp key(ctx, side, id, rec) do
    p = Mapping.identity_platform(ctx.ix, id)
    by = ctx.p.group_by

    case by do
      "platform" -> {[p], %{platform: p}}
      "channel" -> {[Mapping.channel(p)], %{channel: Mapping.channel(p)}}
      "source" -> source_key(ctx, side, p, rec, false)
      "channel_source" -> source_key(ctx, side, p, rec, true)
      "campaign" -> campaign_key(ctx, id, p)
      "ad_group" -> ad_group_key(ctx, side, id, p, rec)
      "ad" -> ad_key(ctx, side, p, rec)
      utm -> utm_key(side, utm, rec)
    end
  end

  defp source_key(ctx, side, p, rec, chan?) do
    src = source(ctx, side, p, rec)
    fields = %{source: src}

    if chan?,
      do: {[Mapping.channel(p), src], Map.put(fields, :channel, Mapping.channel(p))},
      else: {[src], fields}
  end

  # the row's or touch's utm_source when it is an alias of the platform, else the platform's first alias
  defp source(ctx, side, p, rec) do
    value = String.downcase(source_value(side, rec) || "")
    owner = Mapping.alias_index(ctx.aliases)[value]

    if value != "" and (owner == p or (side == :spend and is_nil(owner))),
      do: value,
      else: List.first(ctx.aliases[p] || []) || p
  end

  defp source_value(:spend, rec), do: rec.utm_source
  defp source_value(:conv, rec), do: rec.source

  defp campaign_key(ctx, id, p) do
    fields =
      case id do
        {:campaign, _, "name:" <> _} -> %{platform: p, campaign_id: nil}
        {:campaign, _, cid} -> %{platform: p, campaign_id: cid}
        {:map, mid} -> %{platform: p, campaign_id: nil, map_id: mid}
        {:other, _} -> %{platform: p, campaign_id: nil}
      end

    {[id], Map.put(fields, :campaign, Mapping.label(ctx.ix, id))}
  end

  defp ad_group_key(ctx, :spend, id, p, %{ad_group_id: gid} = r) when gid != "" do
    {[p, gid],
     %{
       platform: p,
       campaign: Mapping.label(ctx.ix, campaign_id(id, r)),
       ad_group_id: gid,
       ad_group: r.ad_group_name
     }}
  end

  defp ad_group_key(_ctx, :spend, _id, _p, _r), do: none(:spend, :ad_group)

  defp ad_group_key(ctx, :conv, _id, p, t) do
    case Mapping.ad_group(ctx.ix, p, t) do
      nil -> none(:conv, :ad_group)
      gid -> {[p, gid], %{platform: p, ad_group_id: gid, ad_group: ctx.groups[{p, gid}]}}
    end
  end

  defp campaign_id({:other, _}, r), do: {:campaign, r.platform, Mapping.campaign_key(r)}
  defp campaign_id(id, _r), do: id

  defp ad_key(_ctx, :spend, p, %{ad_id: aid}) when aid != "",
    do: {[p, aid], %{platform: p, ad_id: aid}}

  defp ad_key(_ctx, :spend, _p, _r), do: none(:spend, :ad)

  defp ad_key(ctx, :conv, p, t) do
    case Mapping.ad(ctx.ix, p, t) do
      nil -> none(:conv, :ad)
      aid -> {[p, aid], %{platform: p, ad_id: aid}}
    end
  end

  @utm %{
    "utm_medium" => {:utm_medium, :medium},
    "utm_content" => {:utm_content, :content},
    "utm_term" => {:utm_term, :term}
  }

  defp utm_key(side, by, rec) do
    {spend_field, touch_field} = @utm[by]
    v = Map.fetch!(rec, if(side == :spend, do: spend_field, else: touch_field))

    if v in [nil, ""], do: none(side, :value), else: {[v], %{value: v}}
  end

  defp none(side, field), do: {[:none, side], %{field => nil, none: to_string(side)}}

  # --- series ---------------------------------------------------------------------------------------------------

  defp series_key(ctx, date, split) do
    d = if ctx.p.interval == "week", do: Date.beginning_of_week(date, :monday), else: date
    {d, split}
  end

  defp split_spend(%{p: %{split_by: "none"}}, _r), do: "all"
  defp split_spend(%{p: %{split_by: "platform"}}, r), do: r.platform

  defp split_spend(ctx, %{identity: :unattributed} = r),
    do: Mapping.label(ctx.ix, {:campaign, r.platform, Mapping.campaign_key(r)})

  defp split_spend(ctx, r), do: Mapping.label(ctx.ix, campaign_id(r.identity, r))

  defp split_conv(%{p: %{split_by: "none"}}, _id), do: "all"

  defp split_conv(%{p: %{split_by: "platform"}} = ctx, id),
    do: Mapping.identity_platform(ctx.ix, id)

  defp split_conv(ctx, id), do: Mapping.label(ctx.ix, id)

  # --- shape ----------------------------------------------------------------------------------------------------

  defp shape(cur, prev, goals, p, prep, env, results) do
    limited? = p.group_by in @limited
    metrics = &metrics(&1, goals, limited?)
    prev_rows = if prev, do: Map.new(prev.rows, fn {k, r} -> {k, metrics.(r.m)} end), else: %{}

    rows =
      cur.rows
      |> Enum.map(fn {k, r} ->
        m = metrics.(r.m)

        r.fields
        |> Map.merge(%{key: key_string(k), label: label(r.fields)})
        |> Map.merge(m)
        |> with_compare(prev && Map.get(prev_rows, k, metrics.(new())), m)
      end)
      |> Enum.sort_by(&sort_key(&1, goals))
      |> Enum.take(p.limit)

    side = fn name ->
      m = metrics(cur[name], goals, false)
      pm = prev && metrics(prev[name], goals, false)
      with_compare(m, pm, m)
    end

    totals = totals(cur, goals)
    prev_totals = prev && totals(prev, goals)

    %{
      model: p.model,
      group_by: p.group_by,
      split_by: p.split_by,
      interval: p.interval,
      lookback_days: p.lookback,
      half_life_days: p.half_life,
      timezone: prep.timezone,
      currency: env.reporting_currency,
      goals: Enum.map(goals, &Map.take(&1, [:key, :name, :kind, :revenue, :customer])),
      kpis: Settings.kpis(env.settings),
      rows: rows,
      unattributed: if(cur.unattributed.has_spend, do: side.(:unattributed)),
      unpaid: if(p.include_unpaid and cur.unpaid.has_conv, do: side.(:unpaid)),
      totals: with_compare(totals, prev_totals, totals),
      series: series(cur.series, goals, p),
      coverage: cur.coverage,
      coverage_target: env.settings.match_coverage_target / 100,
      truncated: cur.truncated,
      truncated_counts: cur.truncated_counts,
      meta: meta(results)
    }
  end

  defp totals(b, goals) do
    sum =
      Enum.reduce(Map.values(b.rows), b.unattributed, fn r, acc ->
        %{
          acc
          | spend: acc.spend + r.m.spend,
            impressions: acc.impressions + r.m.impressions,
            clicks: acc.clicks + r.m.clicks,
            rconv: acc.rconv + r.m.rconv,
            rvalue: acc.rvalue + r.m.rvalue,
            goals: Map.merge(acc.goals, r.m.goals, fn _, {a, x}, {b2, y} -> {a + b2, x + y} end),
            has_spend: acc.has_spend or r.m.has_spend,
            has_conv: acc.has_conv or r.m.has_conv
        }
      end)

    metrics(%{sum | has_spend: true, has_conv: true}, goals, false)
  end

  @doc false
  # the output metrics of one accumulated row; `limited?`: a side without records is null, not 0
  def metrics(a, goals, limited?) do
    spend = if limited? and not a.has_spend, do: nil, else: a.spend / @micros
    conv? = not (limited? and not a.has_conv)

    per_goal = per_goal(a, goals, spend, conv?)

    rev = Enum.find(goals, & &1.revenue)
    cust = Enum.find(goals, & &1.customer)
    revenue = rev && per_goal[rev.key].value

    Map.merge(
      %{
        spend: spend,
        goals: per_goal,
        revenue: revenue,
        roas: ratio(revenue, spend),
        cost_per_customer: cust && ratio(spend, per_goal[cust.key].conversions)
      },
      reported(a, spend)
    )
  end

  defp per_goal(a, goals, spend, conv?) do
    Map.new(Enum.with_index(goals), fn {g, i} ->
      {n, v} = Map.get(a.goals, i, {0, 0.0})
      n = if conv?, do: n
      {g.key, %{conversions: n, value: if(conv?, do: v), cost_per_conversion: ratio(spend, n)}}
    end)
  end

  # the platforms' own numbers, null on a row without spend records
  defp reported(%{has_spend: false}, _spend),
    do:
      Map.new(
        ~w(impressions clicks reported_conversions reported_value reported_roas reported_cost_per_conversion)a,
        &{&1, nil}
      )

  defp reported(a, spend),
    do: %{
      impressions: a.impressions,
      clicks: a.clicks,
      reported_conversions: a.rconv * 1.0,
      reported_value: a.rvalue / @micros,
      reported_roas: ratio(a.rvalue / @micros, spend),
      reported_cost_per_conversion: ratio(spend, a.rconv)
    }

  defp ratio(a, b) when is_number(a) and is_number(b) and b != 0, do: a / b
  defp ratio(_, _), do: nil

  @compare ~w(spend revenue roas cost_per_customer impressions clicks reported_conversions reported_value
    reported_roas reported_cost_per_conversion)a

  defp with_compare(out, nil, _m), do: out

  defp with_compare(out, prev, m) do
    change =
      Map.new(@compare, &{&1, change(m[&1], prev[&1])})
      |> Map.put(
        :goals,
        Map.new(m.goals, fn {k, g} ->
          pg = prev.goals[k] || %{}

          {k,
           %{
             conversions: change(g.conversions, pg[:conversions]),
             cost_per_conversion: change(g.cost_per_conversion, pg[:cost_per_conversion])
           }}
        end)
      )

    Map.merge(out, %{previous: Map.take(prev, [:goals | @compare]), change: change})
  end

  defp change(a, b) when is_number(a) and is_number(b) and b != 0, do: (a - b) / abs(b)
  defp change(_, _), do: nil

  defp sort_key(r, goals) do
    first = List.first(goals)
    conv = (first && r.goals[first.key].conversions) || 0
    {if(r[:none], do: 1, else: 0), -(r.spend || 0), -conv, r.label}
  end

  defp key_string(k), do: Enum.map_join(k, "|", &key_part/1)

  defp key_part({:map, id}), do: "map:" <> id
  defp key_part({:campaign, p, k}), do: "campaign:#{p}:#{k}"
  defp key_part({:other, p}), do: "other:" <> p
  defp key_part(v), do: to_string(v)

  defp label(%{none: _}), do: "—"
  defp label(%{ad_group_id: id} = f), do: f[:ad_group] || id
  defp label(%{ad_id: id}), do: id
  defp label(%{channel: c, source: s}), do: "#{c} / #{s}"
  defp label(%{campaign: c}) when is_binary(c), do: c
  defp label(f), do: f[:source] || f[:channel] || f[:platform] || f[:value] || "—"

  defp series(series, goals, p) do
    splits =
      series
      |> Enum.group_by(fn {{_, s}, _} -> s end, fn {_, m} -> m.spend end)
      |> Enum.map(fn {s, spends} -> {s, Enum.sum(spends)} end)
      |> Enum.sort_by(fn {s, n} -> {-n, s} end)
      |> Enum.take(@top_splits)
      |> Enum.map(&elem(&1, 0))
      |> MapSet.new()

    series
    |> Enum.reduce(%{}, fn {{d, s}, m}, acc ->
      s = if p.split_by == "none" or MapSet.member?(splits, s), do: s, else: "Other"
      Map.update(acc, {d, s}, m, &merge_acc(&1, m))
    end)
    |> Enum.sort_by(fn {{d, s}, _} -> {Date.to_iso8601(d), s} end)
    |> Enum.map(fn {{d, s}, m} ->
      x = metrics(%{m | has_spend: true, has_conv: true}, goals, false)

      %{
        date: Date.to_iso8601(d),
        split: if(p.split_by == "none", do: nil, else: s),
        spend: x.spend,
        goals:
          Map.new(x.goals, fn {k, g} -> {k, Map.take(g, [:conversions, :cost_per_conversion])} end),
        revenue: x.revenue,
        roas: x.roas,
        cost_per_customer: x.cost_per_customer
      }
    end)
  end

  defp merge_acc(a, b),
    do: %{
      a
      | spend: a.spend + b.spend,
        impressions: a.impressions + b.impressions,
        clicks: a.clicks + b.clicks,
        rconv: a.rconv + b.rconv,
        rvalue: a.rvalue + b.rvalue,
        goals: Map.merge(a.goals, b.goals, fn _, {n, v}, {n2, v2} -> {n + n2, v + v2} end)
    }

  defp meta(results) do
    metas = Enum.map(results, & &1.meta)

    %{
      query_ms: metas |> Enum.map(&Map.get(&1, :query_ms, 0)) |> Enum.max(fn -> 0 end),
      rows_read: Enum.sum_by(metas, &Map.get(&1, :rows_read, 0)),
      bytes_read: Enum.sum_by(metas, &Map.get(&1, :bytes_read, 0)),
      cached: metas != [] and Enum.all?(metas, &Map.get(&1, :cached, false))
    }
  end

  # --- values ---------------------------------------------------------------------------------------------------

  defp to_date(%Date{} = d), do: d
  defp to_date(%NaiveDateTime{} = d), do: NaiveDateTime.to_date(d)
  defp to_date(%DateTime{} = d), do: DateTime.to_date(d)
  defp to_date(s) when is_binary(s), do: s |> String.slice(0, 10) |> Date.from_iso8601!()

  defp num(nil), do: 0.0
  defp num(%Decimal{} = d), do: Decimal.to_float(d)
  defp num(v) when is_binary(v), do: v |> Float.parse() |> elem(0)
  defp num(v) when is_number(v), do: v * 1.0

  defp int(v) when is_integer(v), do: v
  defp int(v), do: v |> num() |> round()

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
