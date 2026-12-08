defmodule Ket.Messaging.Broadcasts.Stats do
  @moduledoc """
  Broadcast run stats (22 §6, R-41, #420): the §6.1 measures of one run from the analytics backend (ClickHouse,
  DuckDB and Doris run the same SQL), per variant or channel, per link and over time.

    * **Delivery measures** come from the run's `deliveries` rows (`run_id`, one row per status change): each
      delivery is folded into flags (sent, delivered, failed, opened, machine-opened, clicked, bounced hard or soft,
      complained, unsubscribed) and counted per recipient: `sent`, `delivered` (delivered and not bounced, or
      clicked), `failed`, unique `opens` (a click implies an open; machine opens, 22 §6.2, only with
      `machine_opens: true`), unique `clicks`, `bounces_hard`, `bounces_soft`, `complaints`, `unsubscribes`, and the
      totals `opens_total`, `machine_opens_total`, `clicks_total` (every logged open or click). Rates divide by
      delivered recipients (`bounce_rate` by sent), each with a 95 % Wilson interval.
    * **Goals** (the block's `goal`): recipients of the snapshot (`broadcast_recipients`) with a goal event within
      `within_ms` after their slot; `revenue` from the goal events' property path, or the `revenue_events` table's
      reporting amount (net of refunds) in the same window for every recipient. The goal's KEX `where` is applied
      per event (`Ket.Messaging.Journeys.Engine.matches?/4`) for up to 20 000 candidate events (`where_applied`
      false beyond). The holdout is measured over the same window from its planned slot; the remainder counts for the
      winner. Per variant, `prob_best` is the probability to be best on the run's A/B metric (the decision engine,
      `Ket.Messaging.Broadcasts.Decide`).
    * **Lift** (22 §5.3, with a holdout): `(rate_sent − rate_holdout) / rate_holdout` with a 95 % interval (delta
      method on the log ratio), the probability that sending beats the holdout, incremental conversions and revenue.
    * **Links**: unique and total clicks per tracked link (`link_index`, the click token's index + 1) per variant,
      with the click share and the link's URL from the variant's template (the click-map data).
    * **Series**: sends, deliveries, opens, clicks, unsubscribes and bounces per hour for the first 72 h after the
      run's time, then per day.
    * `suppressed` by reason and `unsubscribes_by` (topic and source: `one_click`, `preference_center`, or `provider`).
    * **Probability over time** (`prob_series`, #421): for an A/B metric on deliveries (`open_rate`, `click_rate`) and
      two or more variants, each series bucket's probability to be best per variant from the recipients delivered
      and opened or clicked up to the bucket's end.

  `summaries/3` is the light form for the broadcasts list (#421): delivered, clicks, click rate and the goal rate of
  several runs.

  In-app opens and clicks (`$message_shown`, `$message_clicked`) are not counted: those events name the message,
  not the delivery or run.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Messaging.{Audience, BroadcastRun, Links, Templates}
  alias Ket.Messaging.Broadcasts.Decide
  alias Ket.Messaging.Journeys.Engine
  alias Ket.Query.Prop

  @group_bys ~w(variant channel)
  @hour 3_600_000
  @day 86_400_000
  @hourly_ms 72 * 3_600_000
  @z 1.96
  @where_max 20_000
  @sent ~w(sent delivered opened clicked bounced complained unsubscribed)
  @delivered ~w(delivered opened clicked complained unsubscribed)
  # a delivered recipient in the folded per-delivery flags: delivered (or clicked) and not bounced
  @delivered_cond "(f_dlv = 1 OR f_click = 1) AND f_hard = 0 AND f_soft = 0"
  @counts ~w(sent delivered failed opens machine_opens clicks bounces_hard bounces_soft complaints unsubscribes
             opens_total machine_opens_total clicks_total)a

  @doc "The groupings `group_by` takes."
  def group_bys, do: @group_bys

  @doc """
  The stats of run `r` (see the moduledoc). `opts`: `group_by` (`variant`, default, or `channel`), `series`
  (default true), `machine_opens` (count machine opens as opens; default false). `{:ok, stats}`.
  """
  @spec run(BroadcastRun.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def run(%BroadcastRun{} = r, opts \\ []) do
    by = opts[:group_by] || "variant"
    machine? = opts[:machine_opens] == true

    with true <-
           by in @group_bys ||
             {:error, Error.new(:invalid_input, "group_by must be variant or channel")},
         {:ok, st} <- Audience.st(r.env_id, opts),
         p = params(r, st),
         {:ok, [total]} <- measures(st, p, nil, machine?),
         {:ok, groups} <- measures(st, p, by, machine?),
         {:ok, goals} <- goals(r, st, p),
         {:ok, links} <- links(r, st, p),
         {:ok, suppressed} <- by_reason(st, p, "suppressed", ["reason"]),
         {:ok, unsubs} <- by_reason(st, p, "unsubscribed", ["topic", "reason"]),
         {:ok, series} <- series(r, st, p, opts[:series] != false, machine?) do
      parts = %{links: links, suppressed: suppressed, unsubs: unsubs, series: series}
      stats = assemble(r, {by, machine?}, total, groups, goals, parts)

      with {:ok, ps} <- prob_series(r, st, p, stats, machine?),
           do: {:ok, Map.put(stats, :prob_series, ps)}
    end
  end

  @doc """
  Light stats of the runs `run_ids` (`bcr_`) of environment `env_id` for the broadcasts list: `%{run_id =>
  %{delivered, clicks, click_rate}}` (unique recipients, as `run/2`), plus `goals` and `goal_rate` (conversions per
  non-holdout recipient) for runs with a goal. One deliveries query and one goal query for all runs; only a goal
  with a KEX `where` (evaluated per event in Elixir) takes a query of its own.
  """
  @spec summaries(String.t(), [String.t()], keyword()) ::
          {:ok, %{String.t() => map()}} | {:error, Error.t()}
  def summaries(env_id, run_ids, opts \\ [])
  def summaries(_env_id, [], _opts), do: {:ok, %{}}

  def summaries(env_id, run_ids, opts) do
    runs =
      from(r in BroadcastRun, where: r.env_id == ^env_id and r.id in ^run_ids)
      |> Repo.all()
      |> Enum.with_index()

    with {:ok, st} <- Audience.st(env_id, opts),
         {:ok, rows} <- Audience.query(st, summary_sql(st, runs), summary_params(st, runs)),
         {:ok, goals} <- summary_goals(runs, st) do
      counts = Map.new(rows, fn [i | vals] -> {int(i), Enum.map(vals, &int/1)} end)

      {:ok,
       Map.new(runs, fn {r, i} ->
         {r.id, summary(r, Map.get(counts, i, [0, 0]), goals[i])}
       end)}
    end
  end

  defp summary(r, [dl, cl], goals) do
    base = %{delivered: dl, clicks: cl, click_rate: ratio(cl, dl)}
    if goals, do: Map.merge(base, goal_summary(r, goals)), else: base
  end

  # `%{run index => goals}` (as `goals/3`) of the runs with a goal: one aggregate query for every goal without a
  # `where`, one `goals/3` per goal with one
  defp summary_goals(runs, st) do
    with_goal = Enum.filter(runs, fn {r, _} -> goal_event(r) end)
    {kex, plain} = Enum.split_with(with_goal, fn {r, _} -> goal_where(r) end)

    with {:ok, acc} <- plain_goals(plain, st),
         do: Enum.reduce_while(kex, {:ok, acc}, &add_kex_goals(&1, &2, st))
  end

  defp add_kex_goals({r, i}, {:ok, acc}, st) do
    case goals(r, st, params(r, st)) do
      {:ok, g} -> {:cont, {:ok, Map.put(acc, i, g)}}
      {:error, _} = e -> {:halt, e}
    end
  end

  defp goal_event(%{config: %{"goal" => %{"event" => e}}}) when is_binary(e), do: e
  defp goal_event(_r), do: nil

  defp goal_where(%{config: %{"goal" => %{"where" => w}}}) when is_binary(w) and w != "", do: w
  defp goal_where(_r), do: nil

  defp plain_goals([], _st), do: {:ok, %{}}

  defp plain_goals(runs, st) do
    d = Ket.Analytics.dialect()
    now = DateTime.to_unix(DateTime.utc_now(), :millisecond) + 1

    p =
      Enum.reduce(runs, summary_params(st, runs), fn {r, i}, p ->
        goal = r.config["goal"]
        within = goal["within_ms"] || 604_800_000
        upto = DateTime.to_unix(r.completed_at || DateTime.utc_now(), :millisecond) + within

        Map.merge(p, %{
          "g#{i}" => goal["event"],
          "f#{i}" => DateTime.to_unix(r.at, :millisecond),
          "t#{i}" => min(upto, now),
          "w#{i}" => within
        })
      end)

    is = Enum.map(runs, &elem(&1, 1))

    p =
      Map.merge(p, %{
        "from" => Enum.min(Enum.map(is, &p["f#{&1}"])),
        "to" => Enum.max(Enum.map(is, &p["t#{&1}"]))
      })

    with {:ok, rows} <- Audience.query(st, plain_goals_sql(st, d, is), p) do
      by_run =
        Enum.group_by(rows, fn [i | _] -> int(i) end, fn [_, ph, v, n] ->
          {{ph, v}, %{"goals" => int(n)}}
        end)

      {:ok, Map.new(runs, fn {r, i} -> {i, %{by: bucket(r, Map.new(by_run[i] || []))}} end)}
    end
  end

  # the aggregate path of `goals/3` for several runs at once: recipients tagged with their run's index, each joined
  # to its own goal event and window
  defp plain_goals_sql(st, d, is) do
    tag = Enum.map_join(is, " ", &"WHEN run_id = {r#{&1}:UUID} THEN #{&1}")
    runs = Enum.map_join(is, ", ", &"{r#{&1}:UUID}")
    events = Enum.map_join(is, ", ", &"{g#{&1}:String}")

    per_run =
      Enum.map_join(is, " OR ", fn i ->
        "(r.ri = #{i} AND g.event = {g#{i}:String} AND g.ts_ms >= {f#{i}:Int64} AND g.ts_ms < {t#{i}:Int64} " <>
          "AND g.ts_ms - r.slot_ms <= {w#{i}:Int64})"
      end)

    """
    SELECT ri, phase, variant, count(*) FROM (
      SELECT r.ri AS ri, r.user_id AS uid, r.phase AS phase, r.variant AS variant
      FROM (
        SELECT CASE #{tag} END AS ri, user_id, phase, variant, #{d.to_unix_ms("slot_at")} AS slot_ms
        FROM #{d.final(table(st, "broadcast_recipients"))}
        WHERE env_id = {env:UUID} AND run_id IN (#{runs})
      ) AS r
      INNER JOIN (
        SELECT #{st.ctx.canon_fn}(user_id) AS uid, event, #{d.to_unix_ms("ts")} AS ts_ms
        FROM #{table(st, "events")}
        WHERE env_id = {env:UUID} AND event IN (#{events})
          AND ts >= #{d.from_unix_ms("{from:Int64}")} AND ts < #{d.from_unix_ms("{to:Int64}")}
      ) AS g ON g.uid = r.user_id
      WHERE g.ts_ms >= r.slot_ms AND (#{per_run})
      GROUP BY r.ri, r.user_id, r.phase, r.variant
    ) AS c GROUP BY ri, phase, variant
    """
  end

  # every run's deliveries folded per delivery, tagged with the run's index `ri` (a literal, whatever the backend's
  # UUID rendering)
  defp summary_sql(st, runs) do
    ref = &"{r#{&1}:UUID}"
    tag = Enum.map_join(runs, " ", fn {_, i} -> "WHEN run_id = #{ref.(i)} THEN #{i}" end)
    scope = "run_id IN (#{Enum.map_join(runs, ", ", fn {_, i} -> ref.(i) end)})"
    u = &"count(DISTINCT CASE WHEN #{&1} THEN uid END)"

    "SELECT ri, #{u.(@delivered_cond)}, #{u.("f_click = 1")} " <>
      "FROM (#{per_delivery(st, scope, "max(CASE #{tag} END) AS ri, ")}) AS d GROUP BY ri"
  end

  defp summary_params(st, runs) do
    runs
    |> Map.new(fn {r, i} -> {"r#{i}", Audience.uuid!(r.id, "bcr")} end)
    |> Map.put("env", st.ctx.env_id)
  end

  defp goal_summary(r, goals) do
    n = r |> recipients() |> Map.drop(["holdout", "remainder"]) |> Map.values() |> Enum.sum()

    g =
      goals.by
      |> Map.drop(["holdout", "remainder"])
      |> Map.values()
      |> Enum.map(&(&1["goals"] || 0))
      |> Enum.sum()

    %{goals: g, goal_rate: ratio(g, n)}
  end

  defp params(r, st),
    do: %{"env" => st.ctx.env_id, "run" => Audience.uuid!(r.id, "bcr")}

  # --- deliveries -----------------------------------------------------------------------------------------------------

  defp table(st, name), do: "#{st.ctx.database}.#{name}"

  defp per_delivery(st, scope \\ "run_id = {run:UUID}", extra \\ "") do
    flag = &"max(CASE WHEN #{&1} THEN 1 ELSE 0 END)"
    total = &"sum(CASE WHEN #{&1} THEN 1 ELSE 0 END)"

    """
    SELECT delivery_id, #{extra}min(user_id) AS uid, max(variant) AS variant, max(channel) AS channel,
      #{flag.("status IN (#{list(@sent)})")} AS f_sent,
      #{flag.("status IN (#{list(@delivered)})")} AS f_dlv,
      #{flag.("status = 'failed'")} AS f_failed,
      #{flag.("status = 'bounced' AND reason = 'hard'")} AS f_hard,
      #{flag.("status = 'bounced' AND reason <> 'hard'")} AS f_soft,
      #{flag.("status = 'opened' AND NOT machine_open")} AS f_open,
      #{flag.("status = 'opened' AND machine_open")} AS f_mopen,
      #{flag.("status = 'clicked'")} AS f_click,
      #{flag.("status = 'complained'")} AS f_compl,
      #{flag.("status = 'unsubscribed'")} AS f_unsub,
      #{total.("status = 'opened' AND NOT machine_open")} AS n_open,
      #{total.("status = 'opened' AND machine_open")} AS n_mopen,
      #{total.("status = 'clicked'")} AS n_click
    FROM #{table(st, "deliveries")}
    WHERE env_id = {env:UUID} AND #{scope}
    GROUP BY delivery_id
    """
  end

  defp list(xs), do: Enum.map_join(xs, ", ", &"'#{&1}'")

  defp measures(st, p, by, machine?) do
    u = &"count(DISTINCT CASE WHEN #{&1} THEN uid END)"

    open =
      if machine?,
        do: "f_open = 1 OR f_mopen = 1 OR f_click = 1",
        else: "f_open = 1 OR f_click = 1"

    cols = [
      u.("f_sent = 1"),
      u.(@delivered_cond),
      u.("f_failed = 1 AND f_sent = 0"),
      u.(open),
      u.("f_mopen = 1 AND f_open = 0 AND f_click = 0"),
      u.("f_click = 1"),
      u.("f_hard = 1"),
      u.("f_soft = 1 AND f_hard = 0"),
      u.("f_compl = 1"),
      u.("f_unsub = 1"),
      "sum(n_open)" <> if(machine?, do: " + sum(n_mopen)", else: ""),
      "sum(n_mopen)",
      "sum(n_click)"
    ]

    {key, group} = if by, do: {"#{by} AS k, ", " GROUP BY k ORDER BY k"}, else: {"", ""}

    sql = "SELECT #{key}#{Enum.join(cols, ", ")} FROM (#{per_delivery(st)}) AS d#{group}"

    with {:ok, rows} <- Audience.query(st, sql, p) do
      {:ok,
       for row <- rows do
         {k, vals} = if by, do: {hd(row), tl(row)}, else: {nil, row}
         {k, @counts |> Enum.zip(Enum.map(vals, &int/1)) |> Map.new()}
       end}
    end
  end

  defp by_reason(st, p, status, cols) do
    sql = """
    SELECT #{Enum.join(cols, ", ")}, count(DISTINCT delivery_id) FROM #{table(st, "deliveries")}
    WHERE env_id = {env:UUID} AND run_id = {run:UUID} AND status = '#{status}'
    GROUP BY #{Enum.join(cols, ", ")}
    """

    Audience.query(st, sql, p)
  end

  defp links(r, st, p) do
    sql = """
    SELECT variant, link_index, count(*), count(DISTINCT user_id) FROM #{table(st, "deliveries")}
    WHERE env_id = {env:UUID} AND run_id = {run:UUID} AND status = 'clicked' AND link_index > 0
    GROUP BY variant, link_index ORDER BY variant, link_index
    """

    with {:ok, rows} <- Audience.query(st, sql, p) do
      urls = link_urls(r)
      rows = for [v, i, n, u] <- rows, do: {v, int(i), int(n), int(u)}
      sums = Enum.reduce(rows, %{}, fn {v, _, n, _}, acc -> Map.update(acc, v, n, &(&1 + n)) end)

      {:ok,
       for {v, i, n, u} <- rows do
         %{
           variant: v,
           index: i,
           url: Enum.at(Map.get(urls, v, []), i - 1),
           clicks: n,
           unique_clicks: u,
           share: ratio(n, sums[v])
         }
       end}
    end
  end

  # the tracked links of each variant's email template, in click-token order (best effort: Liquid hrefs stay raw)
  defp link_urls(r) do
    env = Ket.Tenancy.get_environment(r.env_id)

    for v <- List.wrap(r.config["variants"]),
        c = get_in(v, ["content", "email"]),
        is_map(c) and env != nil,
        into: %{} do
      {v["key"], template_links(env, c)}
    end
  rescue
    _ -> %{}
  end

  defp template_links(env, c) do
    with id when is_binary(id) <- c["template_id"] || c["template"],
         {:ok, _t, tv} <- Templates.for_send(env, id, c["template_version"]),
         compiled = tv.compiled || %{},
         loc = Templates.pick_locale(compiled, nil),
         html when is_binary(html) <- get_in(compiled, ["locales", loc, "html"]) do
      Links.tracked(html)
    else
      _ -> []
    end
  end

  defp series(_r, _st, _p, false, _machine?), do: {:ok, []}

  defp series(r, st, p, true, machine?) do
    d = Ket.Analytics.dialect()
    ms = d.to_unix_ms("ts")
    open = if machine?, do: "status = 'opened'", else: "status = 'opened' AND NOT machine_open"
    c = &"count(DISTINCT CASE WHEN #{&1} THEN delivery_id END)"

    sql = """
    SELECT CASE WHEN #{ms} < {cut:Int64} THEN floor(#{ms} / #{@hour}) * #{@hour}
                ELSE floor(#{ms} / #{@day}) * #{@day} END AS b,
      #{c.("status = 'sent'")}, #{c.("status = 'delivered'")}, #{c.(open)}, #{c.("status = 'clicked'")},
      #{c.("status = 'unsubscribed'")}, #{c.("status = 'bounced'")}
    FROM #{table(st, "deliveries")}
    WHERE env_id = {env:UUID} AND run_id = {run:UUID}
    GROUP BY b ORDER BY b
    """

    cut = DateTime.to_unix(r.at, :millisecond) + @hourly_ms

    with {:ok, rows} <- Audience.query(st, sql, Map.put(p, "cut", cut)) do
      {:ok,
       for [b | vals] <- rows do
         [s, dl, o, cl, un, bo] = Enum.map(vals, &int/1)

         %{
           at: DateTime.from_unix!(int(b), :millisecond),
           interval: if(int(b) < cut, do: "hour", else: "day"),
           sent: s,
           delivered: dl,
           opens: o,
           clicks: cl,
           unsubscribes: un,
           bounces: bo
         }
       end}
    end
  end

  # per series bucket: each variant's probability to be best on an open or click rate, from the recipients delivered
  # and opened/clicked by the bucket's end (the first time each delivery reached that state)
  defp prob_series(
         %{config: config} = r,
         st,
         p,
         %{group_by: "variant", groups: [_, _ | _], series: [_ | _]} = s,
         machine?
       ) do
    metric = get_in(config, ["ab", "metric"]) || "click_rate"

    if metric in ~w(open_rate click_rate),
      do: prob_series(r, st, p, s, metric, machine?),
      else: {:ok, []}
  end

  defp prob_series(_r, _st, _p, _s, _machine?), do: {:ok, []}

  defp prob_series(r, st, p, s, metric, machine?) do
    cut = DateTime.to_unix(r.at, :millisecond) + @hourly_ms

    with {:ok, rows} <-
           Audience.query(st, prob_sql(st, hit_cond(metric, machine?)), Map.put(p, "cut", cut)) do
      rows = for [v, d, h, n] <- rows, d != nil, do: {v, int(d), h && int(h), int(n)}
      keys = Enum.map(s.groups, & &1.key)
      {:ok, Enum.map(s.series, &prob_point(&1.at, rows, keys, metric))}
    end
  end

  defp hit_cond("click_rate", _machine?), do: "status = 'clicked'"
  defp hit_cond(_open_rate, true), do: "status IN ('opened', 'clicked')"

  defp hit_cond(_open_rate, false),
    do: "(status = 'opened' AND NOT machine_open) OR status = 'clicked'"

  # per variant, the deliveries by delivered bucket and first-hit bucket (NULL: bounced / no hit)
  defp prob_sql(st, hit) do
    ms = Ket.Analytics.dialect().to_unix_ms("ts")

    bucket =
      &"CASE WHEN #{&1} < {cut:Int64} THEN floor(#{&1} / #{@hour}) * #{@hour} ELSE floor(#{&1} / #{@day}) * #{@day} END"

    """
    SELECT v, #{bucket.("t_dlv")} AS b_dlv, #{bucket.("t_hit")} AS b_hit, count(*) FROM (
      SELECT max(variant) AS v,
        CASE WHEN max(CASE WHEN status = 'bounced' THEN 1 ELSE 0 END) = 1 THEN NULL
             ELSE min(CASE WHEN status IN (#{list(@delivered)}) THEN #{ms} END) END AS t_dlv,
        min(CASE WHEN #{hit} THEN #{ms} END) AS t_hit
      FROM #{table(st, "deliveries")}
      WHERE env_id = {env:UUID} AND run_id = {run:UUID}
      GROUP BY delivery_id
    ) AS d
    GROUP BY v, b_dlv, b_hit
    """
  end

  # every variant's probability to be best on the counts up to the bucket starting at `at`
  defp prob_point(at, rows, keys, metric) do
    t = DateTime.to_unix(at, :millisecond)
    upto = Enum.filter(rows, fn {_, d, _, _} -> d <= t end)
    s_key = if metric == "click_rate", do: "clicked", else: "opened"

    arms =
      Enum.map(keys, fn k ->
        mine = Enum.filter(upto, &(elem(&1, 0) == k))
        hits = Enum.sum(for {_, _, h, n} <- mine, h != nil and h <= t, do: n)

        Decide.posterior(metric, %{
          "delivered" => Enum.sum(Enum.map(mine, &elem(&1, 3))),
          s_key => hits
        })
      end)

    %{at: at, probs: keys |> Enum.zip(Decide.prob_best(arms)) |> Map.new()}
  end

  # --- goals ----------------------------------------------------------------------------------------------------------

  # `%{bucket => %{goals, revenue, revenue_sq}}` (bucket: a variant key, "holdout" or "remainder") and whether the
  # goal's `where` was applied
  defp goals(%{config: %{"goal" => %{"event" => e} = goal}} = r, st, p) when is_binary(e) do
    d = Ket.Analytics.dialect()
    from = DateTime.to_unix(r.at, :millisecond)
    within = goal["within_ms"] || 604_800_000
    upto = DateTime.to_unix(r.completed_at || DateTime.utc_now(), :millisecond) + within
    to = min(upto, DateTime.to_unix(DateTime.utc_now(), :millisecond) + 1)

    p =
      Map.merge(p, %{
        "goal" => e,
        "from" => from,
        "to" => to,
        "within" => within
      })

    with {:ok, conv, applied?} <- conversions(r, st, d, goal, p),
         {:ok, rev} <- table_revenue(st, d, goal, p) do
      merged = Map.merge(conv, rev, fn _k, a, b -> Map.merge(a, b) end)
      {:ok, %{by: bucket(r, merged), where_applied: applied?}}
    end
  end

  defp goals(_r, _st, _p), do: {:ok, nil}

  defp recipients_sql(st, d) do
    """
    SELECT user_id, phase, variant, #{d.to_unix_ms("slot_at")} AS slot_ms
    FROM #{d.final(table(st, "broadcast_recipients"))}
    WHERE env_id = {env:UUID} AND run_id = {run:UUID}
    """
  end

  defp events_sql(st, d, goal, props?) do
    props = if props?, do: ", #{d.str("properties")} AS props", else: ""

    """
    SELECT #{st.ctx.canon_fn}(user_id) AS uid, #{d.to_unix_ms("ts")} AS ts_ms, #{rev_expr(goal)} AS rev#{props}
    FROM #{table(st, "events")}
    WHERE env_id = {env:UUID} AND event = {goal:String}
      AND ts >= #{d.from_unix_ms("{from:Int64}")} AND ts < #{d.from_unix_ms("{to:Int64}")}
    """
  end

  @window "g.ts_ms >= r.slot_ms AND g.ts_ms - r.slot_ms <= {within:Int64}"

  defp conversions(r, st, d, %{"where" => w} = goal, p) when is_binary(w) and w != "" do
    sql = """
    SELECT #{d.str("r.user_id")}, r.phase, r.variant, g.ts_ms, g.rev, g.props
    FROM (#{recipients_sql(st, d)}) AS r INNER JOIN (#{events_sql(st, d, goal, true)}) AS g ON g.uid = r.user_id
    WHERE #{@window}
    LIMIT #{@where_max + 1}
    """

    with {:ok, rows} <- Audience.query(st, sql, p) do
      if length(rows) > @where_max,
        do: aggregate_conversions(st, d, goal, p, false),
        else: {:ok, filter_where(r, goal, w, rows), true}
    end
  end

  defp conversions(_r, st, d, goal, p), do: aggregate_conversions(st, d, goal, p, true)

  defp aggregate_conversions(st, d, goal, p, applied?) do
    rev = if goal["revenue"] == "revenue_table", do: "0", else: "sum(g.rev)"

    sql = """
    SELECT phase, variant, count(*), sum(rev), sum(rev * rev) FROM (
      SELECT r.user_id AS uid, r.phase AS phase, r.variant AS variant, #{rev} AS rev
      FROM (#{recipients_sql(st, d)}) AS r INNER JOIN (#{events_sql(st, d, goal, false)}) AS g ON g.uid = r.user_id
      WHERE #{@window}
      GROUP BY r.user_id, r.phase, r.variant
    ) AS c GROUP BY phase, variant
    """

    with {:ok, rows} <- Audience.query(st, sql, p) do
      {:ok,
       Map.new(rows, fn [ph, v, n, sum, sq] ->
         {{ph, v}, %{"goals" => int(n), "revenue" => num(sum), "revenue_sq" => num(sq)}}
       end), applied?}
    end
  end

  # the candidate events through the goal's KEX, then one conversion (and the summed revenue) per recipient
  defp filter_where(r, goal, w, rows) do
    table? = goal["revenue"] == "revenue_table"

    rows
    |> Enum.filter(fn [u, _ph, _v, ts, _rev, props] ->
      event = %{"name" => goal["event"], "ts" => int(ts), "props" => decode(props)}
      Engine.matches?(w, r.env_id, %{user_id: Audience.usr(u), event: event}, nil)
    end)
    |> Enum.group_by(fn [u, ph, v | _] -> {u, ph, v} end, fn [_, _, _, _, rev, _] -> num(rev) end)
    |> Enum.reduce(%{}, fn {{_u, ph, v}, revs}, acc ->
      rev = if table?, do: 0, else: Enum.sum(revs)

      Map.update(
        acc,
        {ph, v},
        %{"goals" => 1, "revenue" => rev, "revenue_sq" => rev * rev},
        &%{
          "goals" => &1["goals"] + 1,
          "revenue" => &1["revenue"] + rev,
          "revenue_sq" => &1["revenue_sq"] + rev * rev
        }
      )
    end)
  end

  defp decode(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp decode(m) when is_map(m), do: m
  defp decode(_), do: %{}

  # revenue_table: every recipient's net revenue in their window, whatever the goal event
  defp table_revenue(st, d, %{"revenue" => "revenue_table"}, p) do
    sql = """
    SELECT phase, variant, sum(rev), sum(rev * rev) FROM (
      SELECT r.user_id AS uid, r.phase AS phase, r.variant AS variant, sum(g.amount) AS rev
      FROM (#{recipients_sql(st, d)}) AS r
      INNER JOIN (
        SELECT #{st.ctx.canon_fn}(user_id) AS uid, #{d.to_unix_ms("ts")} AS ts_ms,
          reporting_amount_micros / 1000000.0 AS amount
        FROM #{d.final(table(st, "revenue_events"))}
        WHERE env_id = {env:UUID} AND ts >= #{d.from_unix_ms("{from:Int64}")} AND ts < #{d.from_unix_ms("{to:Int64}")}
      ) AS g ON g.uid = r.user_id
      WHERE #{@window}
      GROUP BY r.user_id, r.phase, r.variant
    ) AS c GROUP BY phase, variant
    """

    with {:ok, rows} <- Audience.query(st, sql, p) do
      {:ok,
       Map.new(rows, fn [ph, v, sum, sq] ->
         {{ph, v}, %{"revenue" => num(sum), "revenue_sq" => num(sq)}}
       end)}
    end
  end

  defp table_revenue(_st, _d, _goal, _p), do: {:ok, %{}}

  # revenue per goal event: the property path's number, else nothing
  defp rev_expr(%{"revenue" => path})
       when is_binary(path) and path not in ["none", "revenue_table"] do
    case Prop.resolve("event", String.replace_prefix(path, "properties.", "")) do
      {:ok, ref} ->
        {_s, _present, numeric} = Prop.exprs(ref)
        "coalesce(#{numeric}, 0)"

      _ ->
        "0"
    end
  end

  defp rev_expr(_goal), do: "0"

  # phases and snapshot variants onto stats buckets: the holdout, each variant (the remainder is the winner's)
  defp bucket(r, by_phase) do
    Enum.reduce(by_phase, %{}, fn {{ph, v}, m}, acc ->
      key =
        cond do
          ph == "holdout" -> "holdout"
          ph == "remainder" -> r.winner || "remainder"
          true -> v
        end

      Map.update(acc, key, m, &Map.merge(&1, m, fn _k, a, b -> a + b end))
    end)
  end

  # --- assembly -------------------------------------------------------------------------------------------------------

  defp assemble(r, {by, machine?}, {nil, total}, groups, goals, parts) do
    denoms = recipients(r)
    gby = if goals, do: goals.by, else: %{}
    sent_n = denoms |> Map.drop(["holdout", "remainder"]) |> Map.values() |> Enum.sum()

    sent_goal =
      gby
      |> Map.drop(["holdout", "remainder"])
      |> Map.values()
      |> Enum.reduce(%{}, &Map.merge(&1, &2, fn _k, a, b -> a + b end))

    total = with_goal(rates(total), sent_goal, sent_n, goals)
    groups = for {k, m} <- groups, do: group(r, by, k, m, gby, denoms, goals)

    %{
      run_id: r.id,
      status: r.status,
      winner: r.winner,
      group_by: by,
      machine_opens_included: machine?,
      recipients: r.counts["recipients"] || 0,
      holdout: denoms["holdout"] || 0,
      totals: total,
      groups: prob_best(r, by, groups),
      links: parts.links,
      suppressed:
        Map.new(parts.suppressed, fn [reason, n] -> {blank(reason, "unknown"), int(n)} end),
      unsubscribes_by:
        for(
          [topic, reason, n] <- parts.unsubs,
          do: %{topic: blank(topic, nil), source: blank(reason, "provider"), count: int(n)}
        ),
      goal: goal_view(r, goals),
      lift: lift(gby["holdout"], denoms["holdout"], sent_goal, sent_n, goals),
      series: parts.series
    }
  end

  # recipients per stats bucket from the planned counts: variants (the winner gains the remainder) and the holdout
  defp recipients(r) do
    counts = r.counts || %{}
    variants = counts["variants"] || %{}
    remainder = get_in(counts, ["phases", "remainder"]) || 0
    holdout = get_in(counts, ["phases", "holdout"]) || 0

    variants
    |> then(
      &if(r.winner, do: Map.update(&1, r.winner, remainder, fn n -> n + remainder end), else: &1)
    )
    |> Map.put("holdout", holdout)
  end

  defp group(r, "variant", k, m, gby, denoms, goals) do
    name = Enum.find_value(List.wrap(r.config["variants"]), &(&1["key"] == k && &1["name"]))

    m
    |> rates()
    |> with_goal(gby[k] || %{}, denoms[k] || 0, goals)
    |> Map.merge(%{key: k, name: name, recipients: denoms[k] || 0})
  end

  defp group(_r, "channel", k, m, _gby, _denoms, _goals), do: m |> rates() |> Map.put(:key, k)

  defp rates(m) do
    dl = m.delivered

    Map.merge(m, %{
      open_rate: ratio(m.opens, dl),
      open_rate_ci: wilson(m.opens, dl),
      click_rate: ratio(m.clicks, dl),
      click_rate_ci: wilson(m.clicks, dl),
      click_to_open_rate: ratio(m.clicks, m.opens),
      bounce_rate: ratio(m.bounces_hard + m.bounces_soft, m.sent),
      complaint_rate: ratio(m.complaints, dl),
      unsubscribe_rate: ratio(m.unsubscribes, dl)
    })
  end

  defp with_goal(m, _g, _n, nil), do: m

  defp with_goal(m, g, n, _goals) do
    goals = g["goals"] || 0
    revenue = g["revenue"] || 0

    Map.merge(m, %{
      goals: goals,
      goal_rate: ratio(goals, n),
      goal_rate_ci: wilson(goals, n),
      revenue: round6(revenue),
      revenue_per_recipient: ratio(revenue, n),
      revenue_sq: g["revenue_sq"] || 0
    })
  end

  # per variant: the probability to be best on the run's A/B metric
  defp prob_best(r, "variant", [_, _ | _] = groups) do
    metric = get_in(r.config, ["ab", "metric"]) || "click_rate"
    outcomes = Enum.map(groups, &outcome/1)

    if metric in ~w(goal_rate revenue_per_recipient) and
         not Enum.any?(groups, &Map.has_key?(&1, :goals)) do
      groups
    else
      ps = outcomes |> Enum.map(&Decide.posterior(metric, &1)) |> Decide.prob_best()

      groups
      |> Enum.zip(ps)
      |> Enum.map(fn {g, pb} -> Map.merge(g, %{metric: metric, prob_best: pb}) end)
    end
  end

  defp prob_best(_r, _by, groups), do: groups

  defp outcome(g),
    do: %{
      "recipients" => g[:recipients] || 0,
      "sent" => g.sent,
      "delivered" => g.delivered,
      "opened" => g.opens,
      "clicked" => g.clicks,
      "unsubscribed" => g.unsubscribes,
      "complained" => g.complaints,
      "bounced" => g.bounces_hard + g.bounces_soft,
      "goals" => g[:goals] || 0,
      "revenue" => g[:revenue] || 0,
      "revenue_sq" => g[:revenue_sq] || 0
    }

  defp goal_view(_r, nil), do: nil

  defp goal_view(r, goals) do
    g = r.config["goal"]

    %{
      event: g["event"],
      within_ms: g["within_ms"],
      revenue: g["revenue"] || "none",
      where: g["where"],
      where_applied: goals.where_applied
    }
  end

  defp lift(_h, _nh, _s, _ns, nil), do: nil
  defp lift(_h, nh, _s, _ns, _goals) when nh in [nil, 0], do: nil

  defp lift(h, nh, s, ns, _goals) do
    gh = (h || %{})["goals"] || 0
    gs = s["goals"] || 0
    rh = ratio(gh, nh)
    rs = ratio(gs, ns)
    rev_h = ratio((h || %{})["revenue"] || 0, nh)
    rev_s = ratio(s["revenue"] || 0, ns)

    [p_sent, _] = Decide.prob_best([{:beta, gs + 1, ns - gs + 1}, {:beta, gh + 1, nh - gh + 1}])

    %{
      holdout_recipients: nh,
      holdout_goals: gh,
      holdout_goal_rate: rh,
      sent_recipients: ns,
      sent_goals: gs,
      sent_goal_rate: rs,
      lift: if(rh > 0, do: round6((rs - rh) / rh)),
      lift_ci: lift_ci(gs, ns, gh, nh),
      prob_positive: round6(p_sent),
      incremental_conversions: round6((rs - rh) * ns),
      incremental_revenue: round6((rev_s - rev_h) * ns)
    }
  end

  # 95 % interval of the relative lift: the delta method on log(rate_sent / rate_holdout)
  defp lift_ci(gs, ns, gh, nh) when gs > 0 and gh > 0 and ns > 0 and nh > 0 do
    rs = gs / ns
    rh = gh / nh
    se = :math.sqrt((1 - rs) / gs + (1 - rh) / gh)
    l = :math.log(rs / rh)
    [round6(:math.exp(l - @z * se) - 1), round6(:math.exp(l + @z * se) - 1)]
  end

  defp lift_ci(_gs, _ns, _gh, _nh), do: nil

  # --- numbers --------------------------------------------------------------------------------------------------------

  @doc "The 95 % Wilson interval `[low, high]` of `k` successes in `n` (nil for n = 0)."
  @spec wilson(number(), number()) :: [float()] | nil
  def wilson(_k, n) when n <= 0, do: nil

  def wilson(k, n) do
    p = min(k / n, 1.0)
    z2 = @z * @z
    center = (p + z2 / (2 * n)) / (1 + z2 / n)
    half = @z * :math.sqrt(p * (1 - p) / n + z2 / (4 * n * n)) / (1 + z2 / n)
    [round6(max(center - half, 0.0)), round6(min(center + half, 1.0))]
  end

  defp ratio(_a, b) when b in [nil, 0], do: 0.0
  defp ratio(a, b), do: round6(a / b)

  defp round6(x) when is_float(x), do: Float.round(x, 6)
  defp round6(x) when is_integer(x), do: x * 1.0

  defp blank(v, default) when v in [nil, ""], do: default
  defp blank(v, _default), do: v

  defp int(nil), do: 0
  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: trunc(n)
  defp int(%Decimal{} = n), do: n |> Decimal.round(0, :down) |> Decimal.to_integer()

  defp int(n) when is_binary(n) do
    case Float.parse(n) do
      {f, _} -> trunc(f)
      :error -> 0
    end
  end

  defp num(nil), do: 0
  defp num(n) when is_number(n), do: n
  defp num(%Decimal{} = n), do: Decimal.to_float(n)

  defp num(n) when is_binary(n) do
    case Float.parse(n) do
      {f, _} -> f
      :error -> 0
    end
  end

  # --- export ---------------------------------------------------------------------------------------------------------

  @measure_cols ~w(recipients sent delivered failed opens open_rate machine_opens opens_total machine_opens_total clicks
                   click_rate clicks_total click_to_open_rate bounces_hard bounces_soft bounce_rate complaints
                   complaint_rate unsubscribes unsubscribe_rate goals goal_rate revenue revenue_per_recipient
                   prob_best)a

  @doc """
  The export tables of stats (variant grouping) and the channel grouping `channels`: `[{name, columns, rows}]` for
  `broadcasts.export_stats` (Variants with a Total row, Channels, Links, Series).
  """
  @spec tables(map(), map()) :: [{String.t(), [map()], [list()]}]
  def tables(stats, channels) do
    measure = fn g -> Enum.map(@measure_cols, &Map.get(g, &1)) end
    cols = fn first -> Enum.map([first | Enum.map(@measure_cols, &to_string/1)], &col/1) end
    total = Map.put(stats.totals, :recipients, stats.recipients - stats.holdout)

    [
      {"Variants", cols.("variant"),
       Enum.map(stats.groups, &[&1.key | measure.(&1)]) ++ [["(total)" | measure.(total)]]},
      {"Channels", cols.("channel"), Enum.map(channels.groups, &[&1.key | measure.(&1)])},
      {"Links", Enum.map(~w(variant index url clicks unique_clicks share), &col/1),
       Enum.map(
         stats.links,
         &[&1.variant, &1.index, &1.url, &1.clicks, &1.unique_clicks, &1.share]
       )},
      {"Series",
       Enum.map(~w(at interval sent delivered opens clicks unsubscribes bounces), &col/1),
       Enum.map(
         stats.series,
         &[
           DateTime.to_unix(&1.at),
           &1.interval,
           &1.sent,
           &1.delivered,
           &1.opens,
           &1.clicks,
           &1.unsubscribes,
           &1.bounces
         ]
       )}
    ]
  end

  defp col("at"), do: %{"name" => "at", "type" => "time"}
  defp col(n) when n in ~w(variant channel url interval), do: %{"name" => n, "type" => "text"}

  defp col(n) do
    if String.ends_with?(n, "_rate") or n in ~w(share prob_best),
      do: %{"name" => n, "type" => "ratio"},
      else: %{"name" => n, "type" => "number"}
  end
end
