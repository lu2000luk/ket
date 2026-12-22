defmodule Ket.Ops.Dashboards.Runner do
  @moduledoc """
  Batched tile runs (15 §5.8, #284): the data calls of a dashboard's or view's tiles, planned, grouped and run in
  one request.

  Planning (`plan/4`): each tile becomes the Op calls the dashboard would make for it, under the dashboard
  variables (`range`, `date_from`/`date_to`, `interval`, `filters`, `params`; a tile's `lock` wins):

    * `insight`, `stat`, `view` tiles: a saved AST insight → `insights.query` with the variables applied, a saved
      SQL insight → `insights.run` with the range as `{date_from}`/`{date_to}`, a saved `otel_metric` insight →
      `otel_metrics.query` over the window, a saved `krm_metric` insight → `krm_metrics.query` (trends) over the window, a saved `ad_spend` insight → `ad_spend.query` over the window's days; `query` tiles the same inline (`sql.query` for SQL). `text` and `action` tiles have no data.
    * `widget` tiles: the catalog's calls (`widget_calls/4`). Every `web.*` widget and web KPI asks
      `insights.web` for the `sections` it draws; all of them merge into one call (sections joined, the largest
      `limit`, `compare` when any KPI wants it), so a whole web view is one `insights.web` call.
    * Identical calls are one group (two KPIs of one source, two tiles of one insight). Groups keep tile order.

  Running (`run/2`): fresh cached groups (`Ket.Insights.TileCache`, 60 s) come back at once; with `swr` an older
  entry comes back as `stale: true` and is refreshed in the background (one refresher per key and node). The rest
  run as the caller through `Ket.Ops.run/4` (each call checks its own permission), at most the env's interactive
  limit (4, 02 §10.5) at once, in tile order, in a task that outlives the request. Groups done within `wait_ms`
  are inline; the others are `running` with an `insights.query_result` handle (`query_id`; also
  `{:query_done, id, status}` on `Ket.PubSub` `query:<id>`).

  Cache keys hash the env, the Op, its input with the clock taken out (relative ranges stay relative), and the
  caller's permission fingerprint (which of the widget permissions, `sql:read` and `pii:read` they lack, and
  whether they are a script), so viewers with the same permissions share entries and nobody sees data they may
  not read.
  """
  require Logger

  alias Ket.{Authz, Error, Ops}
  alias Ket.Insights.{Async, Saved, TileCache, Widgets}
  alias Ket.Ops.SQL.Common
  alias Ket.Query.Ctx

  @fresh_ms 60_000
  @audited ~w(sql.query insights.run)
  @epoch ~U[2000-01-01 00:00:00Z]
  @hours %{"1h" => 1, "24h" => 24, "7d" => 168, "30d" => 720, "90d" => 2160}
  @no_interval ~w(paths funnel_correlation)
  @web_merge ["sections", "limit", "compare"]
  @kpi_web ~w(active_users pageviews visitors sessions bounce_rate session_duration)
  @kpi_ai ~w(ai_requests ai_spend ai_tokens ai_cache_hit ai_latency_p95 ai_error_rate)
  @kpi_issues %{
    "open_issues" => %{},
    "new_issues" => %{"substatus" => "new"},
    "regressions" => %{"substatus" => "regressed"}
  }
  @kpi_experiments ~w(experiments_running experiments_significant guardrail_breaches)

  @type group :: %{id: String.t(), op: String.t(), input: map, key: term, tiles: [String.t()]}

  # ---- planning ----

  @doc """
  The plan of `tiles` under `vars` at `now` for `target` (env scope): `{tiles, groups}` where each tile is
  `%{id, groups: [gid]}` (or `%{id, groups: [], error}` when it cannot run) and each group
  `%{id, op, input, key, tiles}`.
  """
  @spec plan([map], map, map, DateTime.t()) :: {[map], [group]}
  def plan(tiles, vars, target, now) do
    now = DateTime.truncate(%{now | second: 0, microsecond: {0, 0}}, :second)

    planned =
      Enum.map(tiles, fn t ->
        case tile_pairs(t, vars, target, now) do
          {:ok, pairs} -> {t["id"], pairs}
          {:error, e} -> {t["id"], {:error, e}}
        end
      end)

    {groups, by_call} = group(planned)

    out =
      Enum.map(planned, fn
        {id, {:error, e}} ->
          %{id: id, groups: [], error: %{code: e.code, message: e.message}}

        {id, pairs} ->
          %{id: id, groups: pairs |> Enum.map(&Map.fetch!(by_call, call_key(&1))) |> Enum.uniq()}
      end)

    {out, groups}
  end

  # each call at `now` paired with its cache-key form at the epoch; a saved insight is read once for both
  defp tile_pairs(%{"type" => ty} = t, vars, target, now) when ty in ~w(insight stat view) do
    with {:ok, ins} <- Saved.get(target.project_id, t["insight_id"]),
         do:
           {:ok,
            Enum.zip(
              insight_calls(ins, t, vars, target, now),
              insight_calls(ins, t, vars, target, @epoch)
            )}
  end

  defp tile_pairs(t, vars, target, now) do
    {:ok, calls} = tile_calls(t, vars, target, now)
    {:ok, keys} = tile_calls(t, vars, target, @epoch)
    {:ok, Enum.zip(calls, keys)}
  end

  # web calls merge into one per base input; every other call is its own group, identical ones shared
  defp group(planned) do
    pairs = for {_id, [_ | _] = ps} <- planned, p <- ps, do: p
    pairs = merge_web(pairs)

    {groups, by_call} =
      pairs
      |> Enum.reduce({[], %{}}, fn {{op, input}, {_, key_input}} = p, {gs, by} ->
        k = call_key(p)

        if Map.has_key?(by, k) do
          {gs, by}
        else
          gid = "g#{length(gs) + 1}"
          {[%{id: gid, op: op, input: input, key: {op, key_input}} | gs], Map.put(by, k, gid)}
        end
      end)

    tiles_of =
      for {id, [_ | _] = ps} <- planned,
          p <- ps,
          reduce: %{},
          do: (acc -> Map.update(acc, by_call[call_key(p)], [id], &(&1 ++ [id])))

    {groups |> Enum.reverse() |> Enum.map(&Map.put(&1, :tiles, Enum.uniq(tiles_of[&1.id] || []))),
     by_call}
  end

  # the group of a call: web calls by their base input (sections/limit/compare merged), others by the whole call
  defp call_key({{"insights.web", _}, {_, key_input}}),
    do: {"insights.web", Map.drop(key_input, @web_merge)}

  defp call_key({{op, _}, {_, key_input}}), do: {op, key_input}

  defp merge_web(pairs) do
    merged =
      pairs
      |> Enum.filter(&match?({{"insights.web", _}, _}, &1))
      |> Enum.group_by(&call_key/1)
      |> Map.new(fn {k, ps} ->
        {k,
         {join_web(Enum.map(ps, &elem(elem(&1, 0), 1))),
          join_web(Enum.map(ps, &elem(elem(&1, 1), 1)))}}
      end)

    Enum.map(pairs, fn
      {{"insights.web", _}, _} = p ->
        {real, key} = merged[call_key(p)]
        {{"insights.web", real}, {"insights.web", key}}

      p ->
        p
    end)
  end

  defp join_web([first | _] = inputs) do
    sections = inputs |> Enum.flat_map(&(&1["sections"] || [])) |> Enum.uniq() |> Enum.sort()
    limit = inputs |> Enum.map(&(&1["limit"] || 10)) |> Enum.max()

    first
    |> Map.put("sections", sections)
    |> Map.put("limit", limit)
    |> then(
      &if(Enum.any?(inputs, fn i -> i["compare"] end),
        do: Map.put(&1, "compare", "previous_period"),
        else: Map.delete(&1, "compare")
      )
    )
  end

  @doc false
  # one tile's Op calls `[{op, input}]` at `now`
  def tile_calls(%{"type" => t} = tile, vars, target, now) when t in ~w(insight stat view) do
    case Saved.get(target.project_id, tile["insight_id"]) do
      {:ok, ins} -> {:ok, insight_calls(ins, tile, vars, target, now)}
      {:error, e} -> {:error, e}
    end
  end

  def tile_calls(
        %{"type" => "query", "query" => %{"kind" => "sql"} = q} = tile,
        vars,
        target,
        now
      ) do
    defaults = for {k, %{} = spec} <- q["params"] || %{}, into: %{}, do: {k, spec["default"]}

    {:ok,
     [
       {"sql.query",
        %{
          "env_id" => target.env_id,
          "query" => q["query"],
          "dialect" => q["dialect"] || "ketql",
          "params" => Map.merge(defaults, vars["params"] || %{}),
          "variables" => sql_variables(window(vars, tile, now), vars)
        }}
     ]}
  end

  def tile_calls(
        %{"type" => "query", "query" => %{"kind" => "otel_metric"} = q} = tile,
        vars,
        target,
        now
      ),
      do: {:ok, [{"otel_metrics.query", metric_input(q, window(vars, tile, now), target)}]}

  def tile_calls(
        %{"type" => "query", "query" => %{"kind" => "krm_metric"} = q} = tile,
        vars,
        target,
        now
      ),
      do: {:ok, [{"krm_metrics.query", krm_input(q, window(vars, tile, now), target)}]}

  def tile_calls(
        %{"type" => "query", "query" => %{"kind" => "ad_spend"} = q} = tile,
        vars,
        target,
        now
      ),
      do: {:ok, [{"ad_spend.query", spend_input(q, window(vars, tile, now), target)}]}

  def tile_calls(%{"type" => "query", "query" => %{} = q} = tile, vars, target, now),
    do: {:ok, [{"insights.query", ast(q, window(vars, tile, now), vars, target)}]}

  def tile_calls(%{"type" => "widget"} = tile, vars, target, now),
    do:
      {:ok,
       widget_calls(
         tile["widget"],
         tile["config"] || %{},
         window(vars, tile, now),
         {vars, target}
       )}

  def tile_calls(_tile, _vars, _target, _now), do: {:ok, []}

  defp insight_calls(%{query: %{"kind" => "sql"}} = ins, tile, vars, target, now) do
    input =
      %{
        "env_id" => target.env_id,
        "id" => ins.id,
        "variables" => sql_variables(window(vars, tile, now), vars)
      }

    [
      {"insights.run",
       if(vars["params"], do: Map.put(input, "params", vars["params"]), else: input)}
    ]
  end

  defp insight_calls(%{query: %{"kind" => "otel_metric"} = q}, tile, vars, target, now),
    do: [{"otel_metrics.query", metric_input(q, window(vars, tile, now), target)}]

  defp insight_calls(%{query: %{"kind" => "krm_metric"} = q}, tile, vars, target, now),
    do: [{"krm_metrics.query", krm_input(q, window(vars, tile, now), target)}]

  defp insight_calls(%{query: %{"kind" => "ad_spend"} = q}, tile, vars, target, now),
    do: [{"ad_spend.query", spend_input(q, window(vars, tile, now), target)}]

  defp insight_calls(ins, tile, vars, target, now),
    do: [{"insights.query", ast(ins.query, window(vars, tile, now), vars, target)}]

  # an `otel_metric` insight (12 §6.4): its metric query over the tile's window, in a bucket size metrics take
  defp metric_input(q, w, target) do
    q
    |> Map.take(~w(name aggregation group_by filters))
    |> Map.merge(%{
      "env_id" => target.env_id,
      "from" => w.from,
      "to" => w.to,
      "interval" => if(w.interval in ~w(minute hour day), do: w.interval, else: "day")
    })
  end

  # a `krm_metric` insight (26 §15.1): krm_metrics.query over the tile's window, in the trends shape
  @doc false
  def krm_input(q, w, target) do
    q
    |> Map.take(~w(metric monitors aggregation group_by group_agg))
    |> Map.merge(%{
      "env_id" => target.env_id,
      "labels" => Map.new(q["filters"] || [], &{&1["key"], &1["value"]}),
      "from" => w.from,
      "to" => w.to,
      "interval" =>
        if(w.interval in ~w(minute hour day), do: w.interval, else: q["interval"] || "hour"),
      "format" => "trends"
    })
  end

  # an `ad_spend` insight (22 §10.3): raw spend over the window's days, by day unless it groups otherwise
  defp spend_input(q, w, target) do
    %{
      "env_id" => target.env_id,
      "from" => w.day_from,
      # the window ends at a midnight or now: its last day is the one holding the second before
      "to" =>
        w.to
        |> DateTime.from_iso8601()
        |> elem(1)
        |> DateTime.add(-1)
        |> DateTime.to_date()
        |> Date.to_iso8601(),
      "group_by" => q["group_by"] || ["date"],
      "sources" => q["sources"] || []
    }
  end

  defp ast(query, w, vars, target) do
    q = Map.delete(query, "viz")

    q
    |> Map.put("date_range", w.date_range)
    |> then(&if(q["kind"] in @no_interval, do: &1, else: Map.put(&1, "interval", w.interval)))
    |> add_filters(vars)
    |> Map.put("env_id", target.env_id)
  end

  defp add_filters(q, %{"filters" => [_ | _] = fs}),
    do: Map.put(q, "filters", (q["filters"] || []) ++ fs)

  defp add_filters(q, _vars), do: q

  defp sql_variables(w, vars) do
    v = %{"date_from" => w.from, "date_to" => w.to, "interval" => w.interval}

    if is_list(vars["filters"]) and vars["filters"] != [],
      do: Map.put(v, "filters", vars["filters"]),
      else: v
  end

  @doc """
  The time window of a tile at `now`: the tile's `lock.range`, else the variables' `date_from`/`date_to` (dates),
  else their `range` (default 7d). `%{date_range, from, to, prev_from, prev_to, interval, hours}` (ISO 8601).
  """
  @spec window(map, map, DateTime.t()) :: map
  def window(vars, tile, now) do
    lock = tile["lock"] || %{}

    {from, to, date_range} =
      case {lock["range"], vars["date_from"], vars["date_to"]} do
        {nil, df, dt} when is_binary(df) and is_binary(dt) -> absolute(df, dt, now)
        {r, _, _} -> relative(r || vars["range"], now)
      end

    hours = DateTime.diff(to, from) / 3600
    prev_from = DateTime.add(from, -DateTime.diff(to, from))

    %{
      date_range: date_range,
      from: iso(from),
      to: iso(to),
      prev_from: iso(prev_from),
      prev_to: iso(from),
      interval: lock["interval"] || vars["interval"] || if(hours <= 48, do: "hour", else: "day"),
      day_from: Date.to_iso8601(DateTime.to_date(from)),
      day_to: Date.to_iso8601(DateTime.to_date(to))
    }
  end

  defp relative(range, now) do
    {range, hours} =
      case @hours[range] do
        nil -> {"7d", 168}
        h -> {range, h}
      end

    {DateTime.add(now, -hours * 3600), now, %{"from" => "-" <> range}}
  end

  defp absolute(df, dt, now) do
    with {:ok, f} <- Date.from_iso8601(df),
         {:ok, t} <- Date.from_iso8601(dt),
         :lt <- Date.compare(f, Date.add(t, 1)) do
      from = DateTime.new!(f, ~T[00:00:00])
      to = DateTime.new!(Date.add(t, 1), ~T[00:00:00])
      {from, to, %{"from" => df, "to" => dt}}
    else
      _ -> relative(nil, now)
    end
  end

  defp iso(dt), do: DateTime.to_iso8601(dt)

  # ---- the widget catalog's calls ----

  @doc """
  The Op calls of catalog widget `key` with `config` in window `w` (`ctx` = `{vars, target}`): what the dashboard
  reads to draw it. Unknown widgets have none.
  """
  @spec widget_calls(String.t(), map, map, {map, map}) :: [{String.t(), map}]
  def widget_calls("kpi_strip", config, w, ctx),
    do:
      (config["metrics"] || Widgets.kpis())
      |> Enum.flat_map(&kpi_calls(&1, w, ctx))
      |> Enum.uniq()

  def widget_calls("kpi", %{"metric" => m}, w, ctx), do: kpi_calls(m, w, ctx)

  def widget_calls("onboarding.checklist", _c, _w, {_, t}),
    do: [{"projects.get", %{"project_id" => t.project_id}}]

  def widget_calls("events.top", _c, w, {_, t}),
    do: [
      {"events.volume",
       %{
         "env_id" => t.env_id,
         "interval" => "total",
         "from" => w.from,
         "to" => w.to,
         "limit" => 10_000
       }}
    ]

  def widget_calls("issues.top_unresolved", c, _w, {_, t}),
    do: [
      {"issues.list",
       %{
         "env_id" => t.env_id,
         "status" => "unresolved",
         "sort" => "priority",
         "limit" => c["limit"] || 5
       }}
    ]

  def widget_calls("releases.health", c, w, {_, t}),
    do: [
      {"release_health.get",
       %{
         "env_id" => t.env_id,
         "from" => w.day_from,
         "to" => w.day_to,
         "limit" => c["limit"] || 10
       }}
    ]

  def widget_calls("audit.recent", c, _w, {_, t}),
    do: [
      {"audit.list",
       %{"org_id" => t.org_id, "project" => t.project_id, "limit" => c["limit"] || 8}}
    ]

  def widget_calls("web.live", _c, _w, {_, t}),
    do: [{"insights.web_live", %{"env_id" => t.env_id}}]

  def widget_calls("web." <> part, c, w, ctx),
    do: [
      web(
        Map.get(%{"pages" => "pages", "vitals" => "vitals", "goals" => "goals"}, part, "tables"),
        c["limit"],
        w,
        ctx,
        false
      )
    ]

  def widget_calls("ai.spend_by", c, w, ctx), do: [spend(w, ctx, c["by"])]

  def widget_calls("ai.spend_windows", _c, _w, {_, t}),
    do: [{"ai_spend.current", %{"env_id" => t.env_id}}]

  # provider health (errors against uptime per target); ai_spend has no error or latency figures
  def widget_calls("ai.errors_by_provider", _c, _w, {_, t}),
    do: [{"ai_status.get", %{"env_id" => t.env_id}}]

  def widget_calls("ai.latency", _c, w, ctx), do: [spend(w, ctx, nil)]
  def widget_calls("ai.top_models", _c, w, ctx), do: [spend(w, ctx, "model")]

  def widget_calls("feedback.sentiment", _c, w, {_, t}),
    do: [{"feedback.list", %{"env_id" => t.env_id, "since" => w.from, "limit" => 100}}]

  def widget_calls("feedback.recent", c, _w, {_, t}),
    do: [{"feedback.list", %{"env_id" => t.env_id, "limit" => c["limit"] || 5}}]

  def widget_calls("experiments.running", c, _w, {_, t}),
    do: [
      {"experiments.list",
       %{"env_id" => t.env_id, "status" => "running", "limit" => c["limit"] || 5}}
    ]

  # flags.list sorts by key: a page of 100 the dashboard orders by updated_at and cuts to the tile's limit
  def widget_calls("flags.recent_changes", _c, _w, {_, t}),
    do: [{"flags.list", %{"env_id" => t.env_id, "limit" => 100}}]

  def widget_calls("flags.stale", _c, _w, {_, t}),
    do: [{"flags.stale_report", %{"project_id" => t.project_id, "status" => "stale"}}]

  def widget_calls("revenue.movements", _c, w, ctx), do: [revenue("mrr", w, ctx)]

  # the env's default goals (ad spend settings); the report also needs insights:read
  def widget_calls("ad_spend.roas", c, w, {_, t}),
    do: [
      {"ad_spend.report",
       %{
         "env_id" => t.env_id,
         "date_range" => w.date_range,
         "group_by" => c["group_by"] || "platform",
         "model" => c["model"] || "last_non_direct",
         "include_unpaid" => false,
         "limit" => c["limit"] || 10
       }}
    ]

  def widget_calls("cap.overview", _c, w, ctx) do
    metrics = ~w(cap.challenges cap.solve_rate cap.failed_ratio cap.avg_latency)

    [
      imported(metrics, w, ctx, %{"interval" => imported_interval(w)}),
      imported(metrics, w, ctx, %{"date_range" => %{"from" => w.prev_from, "to" => w.prev_to}})
    ]
  end

  def widget_calls("cap.countries", c, w, ctx),
    do: [
      imported(["cap.country"], w, ctx, %{
        "group_by" => ["country"],
        "limit" => c["limit"] || 10
      })
    ]

  # every monitor: the widget shows the worst first, the Op returns the largest first
  def widget_calls("uptime.monitors", _c, w, ctx),
    do: [
      imported(["uptime.up", "uptime.ping"], w, ctx, %{
        "group_by" => ["monitor"],
        "interval" => imported_interval(w),
        "limit" => 500
      })
    ]

  def widget_calls(_key, _config, _w, _ctx), do: []

  defp imported(metrics, w, {_, t}, extra),
    do:
      {"imported_metrics.query",
       Map.merge(
         %{"env_id" => t.env_id, "metrics" => metrics, "date_range" => w.date_range},
         extra
       )}

  # imported numbers come by the hour at the finest, and their Op has no years
  defp imported_interval(%{interval: "minute"}), do: "hour"
  defp imported_interval(%{interval: "year"}), do: "month"
  defp imported_interval(%{interval: i}), do: i

  defp kpi_calls("events", w, {_, t}) do
    for {from, to} <- [{w.from, w.to}, {w.prev_from, w.prev_to}],
        do:
          {"events.volume",
           %{
             "env_id" => t.env_id,
             "interval" => volume_interval(w),
             "from" => from,
             "to" => to,
             "limit" => 10_000
           }}
  end

  # the cache hit rate: requests that read the prompt cache, this period and the previous one
  defp kpi_calls("ai_cache_hit", w, {_, t}),
    do:
      for(
        {from, to} <- [{w.from, w.to}, {w.prev_from, w.prev_to}],
        do: {"ai_spend.cache", %{"env_id" => t.env_id, "from" => from, "to" => to}}
      )

  defp kpi_calls(m, w, ctx) when m in @kpi_ai,
    do: [spend(w, ctx, nil), spend(%{w | from: w.prev_from, to: w.prev_to}, ctx, nil)]

  defp kpi_calls(m, w, ctx) when m in @kpi_web,
    do: [web("overview", nil, w, ctx, true), web("series", nil, w, ctx, true)]

  defp kpi_calls("crash_free_" <> _, w, {_, t}),
    do: [{"release_health.get", %{"env_id" => t.env_id, "from" => w.day_from, "to" => w.day_to}}]

  defp kpi_calls(m, _w, {_, t}) when is_map_key(@kpi_issues, m),
    do: [
      {"issues.list",
       Map.merge(
         %{"env_id" => t.env_id, "status" => "unresolved", "limit" => 100},
         @kpi_issues[m]
       )}
    ]

  defp kpi_calls("feedback_" <> _, w, {_, t}),
    do: [{"feedback.list", %{"env_id" => t.env_id, "since" => w.from, "limit" => 100}}]

  defp kpi_calls(m, _w, {_, t}) when m in @kpi_experiments,
    do: [{"experiments.list", %{"env_id" => t.env_id, "status" => "running", "limit" => 100}}]

  defp kpi_calls(m, w, ctx) when m in ~w(mrr arr churn), do: [revenue(m, w, ctx)]
  defp kpi_calls(_m, _w, _ctx), do: []

  defp volume_interval(%{interval: i}) when i in ~w(hour day), do: i
  defp volume_interval(_w), do: "day"

  defp web(section, limit, w, {vars, t}, compare?) do
    input =
      %{
        "env_id" => t.env_id,
        "date_range" => w.date_range,
        "interval" => w.interval,
        "sections" => [section],
        # the breakdown limit caps web tables at 25 rows (02 §10.5)
        "limit" => min(limit || 10, 25)
      }
      |> add_filters(vars)

    {"insights.web", if(compare?, do: Map.put(input, "compare", "previous_period"), else: input)}
  end

  defp spend(w, {_, t}, group_by) do
    input = %{"env_id" => t.env_id, "period" => w.interval, "from" => w.from, "to" => w.to}
    {"ai_spend.query", if(group_by, do: Map.put(input, "group_by", group_by), else: input)}
  end

  defp revenue(metric, w, {_, t}),
    do:
      {"revenue.query",
       %{
         "env_id" => t.env_id,
         "metric" => metric,
         "date_range" => w.date_range,
         "interval" => revenue_interval(w)
       }}

  defp revenue_interval(%{interval: "minute"}), do: "hour"
  defp revenue_interval(%{interval: i}), do: i

  # ---- running ----

  @doc """
  Runs the `groups` of a plan. `opts`: `actor`, `target`, `wait_ms`, `refresh`, `swr`, `call` (tests: `fn op,
  actor, input -> result`). Returns `%{gid => group result}`: `%{op, status: "done", result, stale, cached,
  computed_at}`, `%{op, status: "failed", error}` or `%{op, status: "running", query_id}`.
  """
  @spec run([group], keyword) :: %{String.t() => map}
  def run(groups, opts) do
    actor = Keyword.fetch!(opts, :actor)
    target = Keyword.fetch!(opts, :target)
    {:ok, ctx} = Ctx.new(env_id: target.env_id)
    fp = fingerprint(actor, target)
    keyed = Enum.map(groups, &Map.put(&1, :cache_key, cache_key(target.env_id, &1.key, fp)))

    {inline, todo, background} = from_cache(keyed, opts[:refresh] == true, opts[:swr] == true)
    audit_cached(keyed, inline, actor, target)

    run_opts = %{
      actor: actor,
      refresh: opts[:refresh] == true,
      call: opts[:call] || (&Ops.run/3),
      limit: ctx.limits.max_env_concurrency
    }

    awaited = start(todo, background, ctx.env_id, run_opts, opts[:wait_ms] || 1500)
    Map.merge(inline, awaited)
  end

  defp from_cache(groups, refresh?, swr?) do
    now = System.system_time(:millisecond)

    Enum.reduce(groups, {%{}, [], []}, fn g, {inline, todo, bg} ->
      entry = if refresh?, do: nil, else: TileCache.get(g.cache_key)

      case classify(entry, now, swr?) do
        {:fresh, result, at} ->
          {Map.put(inline, g.id, done(g, result, at, false, true)), todo, bg}

        {:stale, result, at} ->
          {Map.put(inline, g.id, done(g, result, at, true, true)), todo, refresh_later(g, bg)}

        :miss ->
          {inline, todo ++ [g], bg}
      end
    end)
  end

  # raw SQL rows served from the cache still get this caller's sensitive-read audit row (06 §5.9), as a run would
  defp audit_cached(groups, inline, actor, target) do
    for %{op: op} = g <- groups, op in @audited, Map.has_key?(inline, g.id) do
      Common.audit(
        actor,
        [target: target],
        op,
        audit_query(g, target),
        {:cached, inline[g.id].result}
      )
    end

    :ok
  end

  defp audit_query(%{op: "insights.run", input: input}, target) do
    case Saved.get(target.project_id, input["id"]) do
      {:ok, %{query: q}} -> %{query: q["query"], dialect: q["dialect"]}
      _ -> %{}
    end
  end

  defp audit_query(%{input: input}, _target),
    do: %{query: input["query"], dialect: input["dialect"]}

  # one refresher per key and node: a key someone else refreshes is left to them
  defp refresh_later(g, bg), do: if(TileCache.claim(g.cache_key), do: bg ++ [g], else: bg)

  defp classify({result, at}, now, _swr?) when now - at < @fresh_ms, do: {:fresh, result, at}
  defp classify({result, at}, _now, true), do: {:stale, result, at}
  defp classify(_entry, _now, _swr?), do: :miss

  defp done(g, result, at, stale, cached),
    do: %{
      op: g.op,
      status: "done",
      result: result,
      stale: stale,
      cached: cached,
      computed_at: at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    }

  defp start([], [], _env, _opts, _wait), do: %{}

  # Groups run without handles; only those still running when `wait_ms` ends open one (the per-node cap of
  # `Async.open/2` is shared by every caller), and the worker fulfils them from then on.
  defp start(todo, background, env, opts, wait_ms) do
    ref = make_ref()
    listening = :atomics.new(1, [])
    to = {self(), ref, listening}
    items = Enum.map(todo, &{&1, false}) ++ Enum.map(background, &{&1, true})

    work =
      Ket.Analytics.bind(fn ->
        items
        |> Task.async_stream(fn {g, bg?} -> {g, bg?, run_group(g, opts)} end,
          max_concurrency: opts.limit,
          ordered: false,
          timeout: :infinity
        )
        |> Enum.reduce({%{}, nil}, &deliver(&1, to, &2))
        |> hand_over(ref)
      end)

    {:ok, worker} = Async.spawn_task(work)
    deadline = System.monotonic_time(:millisecond) + wait_ms
    got = collect(ref, length(todo), deadline, %{})
    :atomics.put(listening, 1, 1)
    got = drain(ref, got)

    {handles, out} = Enum.reduce(todo, {%{}, %{}}, &settle(&1, got[&1.id], env, &2))
    send(worker, {ref, :handles, handles})
    out
  end

  defp settle(g, nil, env, {hs, out}) do
    case Async.open(env, :insights) do
      {:ok, id} ->
        {Map.put(hs, g.id, id), Map.put(out, g.id, %{op: g.op, status: "running", query_id: id})}

      {:error, e} ->
        {hs, Map.put(out, g.id, failed(g, e))}
    end
  end

  defp settle(g, res, _env, {hs, out}), do: {hs, Map.put(out, g.id, outcome(g, res))}

  # a background refresh has nobody to tell; the caller hears of a result while it still waits, and every
  # result is kept until the caller says which groups got handles
  defp deliver({:ok, {_g, true, _res}}, _to, st), do: st

  defp deliver({:ok, {g, false, res}}, {caller, ref, listening}, {results, handles}) do
    if :atomics.get(listening, 1) == 0, do: send(caller, {ref, g.id, res})

    {Map.put(results, g.id, res), handles || take_handles(ref, 0)}
    |> fulfil_known()
  end

  defp hand_over({_results, nil} = st, ref),
    do: fulfil_known(put_elem(st, 1, take_handles(ref, 30_000)))

  defp hand_over(st, _ref), do: fulfil_known(st)

  defp take_handles(ref, wait) do
    receive do
      {^ref, :handles, handles} ->
        Async.attach(Map.values(handles), self())
        handles
    after
      wait -> nil
    end
  end

  defp fulfil_known({results, nil}), do: {results, nil}

  defp fulfil_known({results, handles}) do
    {now, later} = Map.split(results, Map.keys(handles))
    Enum.each(now, fn {gid, res} -> Async.fulfil(handles[gid], res) end)
    {later, handles}
  end

  defp collect(_ref, 0, _deadline, acc), do: acc

  defp collect(ref, left, deadline, acc) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, gid, res} -> collect(ref, left - 1, deadline, Map.put(acc, gid, res))
    after
      wait -> acc
    end
  end

  # results sent before the caller stopped listening are still used
  defp drain(ref, acc) do
    receive do
      {^ref, gid, res} -> drain(ref, Map.put(acc, gid, res))
    after
      0 -> acc
    end
  end

  defp outcome(g, {:ok, result}),
    do: done(g, result, System.system_time(:millisecond), false, false)

  defp outcome(g, {:error, e}), do: failed(g, e)

  defp failed(g, %Error{} = e),
    do: %{op: g.op, status: "failed", error: %{code: e.code, message: e.message}}

  # one group: the Op as the caller; a result is kept for the next run
  defp run_group(g, opts) do
    res = safe_call(opts.call, g.op, opts.actor, with_refresh(g, opts.refresh))
    with {:ok, result} <- res, do: TileCache.put(g.cache_key, json(result))
    TileCache.release(g.cache_key)

    case res do
      {:ok, result} -> {:ok, json(result)}
      {:error, %Error{}} = e -> e
      _ -> {:error, Error.new(:internal, "the tile failed to run")}
    end
  end

  defp safe_call(call, op, actor, input) do
    call.(op, actor, input)
  rescue
    e ->
      Logger.warning("dashboard tile call #{op} crashed: #{inspect(e.__struct__)}")
      {:error, Error.new(:internal, "the tile failed to run")}
  end

  defp with_refresh(%{op: op, input: input}, true) do
    with {:ok, %{input: mod}} <- Ops.fetch(op),
         true <- Map.has_key?(mod.schema().properties, :refresh) do
      Map.put(input, "refresh", true)
    else
      _ -> input
    end
  end

  defp with_refresh(g, _refresh), do: g.input

  defp json(v), do: v |> Jason.encode!() |> Jason.decode!()

  @fp_extra ["sql:read", "pii:read", "insights:read"]

  @doc false
  # which of the permissions that change a tile's data the caller lacks, and whether they are a script
  def fingerprint(actor, target) do
    perms =
      Widgets.all() |> Enum.flat_map(& &1.permissions) |> Kernel.++(@fp_extra) |> Enum.uniq()

    {actor.kind == :script, actor |> Authz.missing(perms, target) |> Enum.sort()}
  end

  defp cache_key(env_id, key, fp),
    do: :crypto.hash(:sha256, :erlang.term_to_binary({env_id, key, fp}, [:deterministic]))
end

defmodule Ket.Ops.Dashboards.Run do
  @moduledoc "Op `dashboards.run` (15 §5.8, §9): a dashboard's or view's tiles in one request (`Runner`)."

  alias Ket.Insights.Views
  alias Ket.Ops.Dashboards.{Dashboard, Runner, ViewShape}
  alias OpenApiSpex.Schema

  @default_wait 1500

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DashboardsRunInput",
      type: :object,
      properties: %{
        env_id: %Schema{
          type: :string,
          description: "Environment id (`env_...`): where the tiles run"
        },
        id: %Schema{
          type: :string,
          maxLength: 64,
          description: "a `dsh_` dashboard id, or a view key (`overview`, `web`, `ai`, ...)"
        },
        tile_ids: %Schema{
          type: :array,
          maxItems: 50,
          items: %Schema{type: :string, maxLength: 64},
          description: "only these tiles (the ones in view first); default every tile"
        },
        variables: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "over the saved variables: range (\"7d\"), date_from/date_to, interval, filters, params"
        },
        wait_ms: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 10_000,
          description: "how long to wait for results before returning handles (default 1500)"
        },
        refresh: %Schema{type: :boolean, description: "skip every cache"},
        swr: %Schema{
          type: :boolean,
          description:
            "return an expired cached result at once (stale: true) and refresh it; default true for views"
        }
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DashboardsRunOutput",
      type: :object,
      properties: %{
        id: %Schema{
          type: :string,
          nullable: true,
          description: "the `dsh_` row (null for a default view)"
        },
        view_key: %Schema{type: :string, nullable: true},
        variables: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the variables applied"
        },
        tiles: %Schema{
          type: :array,
          description: "each tile's id and the groups holding its data; error when it cannot run",
          items: %Schema{type: :object, additionalProperties: true}
        },
        groups: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "by group id: {op, input (the call's input), status: done (result, stale, cached, computed_at) | " <>
              "failed (error) | running (query_id: poll insights.query_result)}"
        },
        hidden_tiles: %Schema{
          type: :integer,
          description: "tiles left out because the caller may not read their data"
        }
      },
      required: [:tiles, :groups, :hidden_tiles]
    })
  end

  use Ket.Op,
    name: "dashboards.run",
    summary: "Run a dashboard's tiles",
    description: """
    Runs the tiles of a dashboard (`id`: dsh_ id) or a view (`id`: a view key such as overview or web) in this
    environment in one request and returns their data: each tile names the groups holding its data, and each
    group is one Op call (identical calls are shared; every web widget is one insights.web call) with its
    result. Groups not done within wait_ms come back running with a query_id for insights.query_result. With
    swr (default for views) an expired cached result returns at once as stale: true and refreshes in the
    background. `tile_ids` runs only those tiles; `variables` override the saved ones. Tiles the caller may not
    read are left out (hidden_tiles).
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/dashboards/:id/run"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "overview"},
        output: %{
          id: nil,
          view_key: "overview",
          variables: %{"range" => "7d"},
          tiles: [
            %{id: "kpis", groups: ["g1", "g2"]},
            %{id: "top_issues", groups: ["g3"]}
          ],
          groups: %{
            "g1" => %{
              op: "events.volume",
              status: "done",
              result: %{"rows" => [%{"event" => "signup", "count" => 42, "users" => 30}]},
              stale: false,
              cached: true,
              computed_at: "2026-03-01T10:00:00.000Z"
            },
            "g2" => %{
              op: "ai_spend.query",
              status: "running",
              query_id: "qry_0a1b2c3d4e5f60718293a4b5c6d7e8f9"
            },
            "g3" => %{
              op: "issues.list",
              status: "failed",
              error: %{code: "forbidden", message: "missing permission issues:read"}
            }
          },
          hidden_tiles: 1
        },
        note: "the Overview: one group done from cache, one still running, one failed"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, src} <- source(actor, input.id, t) do
      {shown, hidden} = Enum.split_with(src.tiles, ViewShape.visibility(actor, t))
      shown = if ids = input.tile_ids, do: Enum.filter(shown, &(&1["id"] in ids)), else: shown
      vars = Map.merge(src.variables || %{}, json(input.variables || %{}))
      {tiles, groups} = Runner.plan(shown, vars, t, DateTime.utc_now())
      view? = src.view_key != nil

      results =
        Runner.run(groups,
          actor: actor,
          target: t,
          wait_ms: input.wait_ms || @default_wait,
          refresh: input.refresh == true,
          swr: if(is_nil(input.swr), do: view?, else: input.swr),
          call: opts[:call]
        )

      # the warm-up job's own runs do not count as opens
      if view? and actor.kind != :system, do: Views.opened(t.project_id, t.env_id, src.view_key)

      {:ok,
       %{
         id: src.id,
         view_key: src.view_key,
         variables: vars,
         tiles: tiles,
         groups: with_inputs(results, groups),
         hidden_tiles: length(hidden)
       }}
    end
  end

  # each group's call input, so a tile with several calls of one Op (this period and the previous one, one
  # issues.list per KPI) tells them apart
  defp with_inputs(results, groups) do
    inputs = Map.new(groups, &{&1.id, &1.input})
    Map.new(results, fn {gid, r} -> {gid, Map.put(r, :input, inputs[gid])} end)
  end

  @doc false
  # the dashboard (`dsh_` id) or the caller's effective view layout (`dashboards.export` too)
  def source(actor, "dsh_" <> _ = id, t) do
    with {:ok, d} <- Dashboard.fetch(actor, t.project_id, id),
         do:
           {:ok, %{id: d.id, view_key: nil, name: d.name, tiles: d.tiles, variables: d.variables}}
  end

  def source(actor, key, t) do
    with {:ok, layout} <- Views.resolve(t.project_id, key, ViewShape.member_id(actor)) do
      c = ViewShape.content(layout, t)

      {:ok,
       %{
         id: layout.row && layout.row.id,
         view_key: key,
         name: Map.get(layout.default, :name) || key,
         tiles: c.tiles,
         variables: c.variables
       }}
    end
  end

  @doc false
  # the warm-up (`Jobs.WarmView`): the view's shared layout with its default variables, as the system
  def warm(actor, project_id, env_id, key, call \\ nil) do
    with {:ok, layout} <- Views.resolve(project_id, key, nil),
         {:ok, target} <- Ket.Ops.resolve(:environment, %{env_id: env_id}) do
      c = ViewShape.content(layout, target)
      {_tiles, groups} = Runner.plan(c.tiles, c.variables, target, DateTime.utc_now())
      {:ok, Runner.run(groups, actor: actor, target: target, wait_ms: 0, call: call)}
    end
  end

  defp json(v), do: v |> Jason.encode!() |> Jason.decode!()
end

defmodule Ket.Ops.Dashboards.Jobs.WarmViews do
  @moduledoc """
  The view warm-up (15 §5.8; 02 §10.5 `RefreshDashboard`): every 15 minutes, the shared layout of every view
  opened in an environment in the last 7 days is run with its default variables, so the next open finds warm
  results. One `WarmView` job per env and view, staggered over the 15 minutes (`rollups` queue, behind
  interactive reads). The run caches are per node: a warm-up warms the node that runs it.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 600]

  alias Ket.Insights.Views
  alias Ket.Ops.Dashboards.Jobs.WarmView

  @window_s 900
  @keep_days 7

  @doc "The crontab entry: every 15 minutes."
  def cron, do: {"*/15 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    _ = enqueue(DateTime.utc_now())
    :ok
  end

  @doc "Queues one staggered warm-up per view opened in the 7 days before `now`; returns how many."
  @spec enqueue(DateTime.t()) :: non_neg_integer
  def enqueue(now) do
    opened = Views.opened_since(DateTime.add(now, -@keep_days * 86_400))
    step = if opened == [], do: 0, else: div(@window_s, length(opened))

    opened
    |> Enum.with_index()
    |> Enum.map(fn {{project_id, env_id, key}, i} ->
      WarmView.new(%{"project_id" => project_id, "env_id" => env_id, "view_key" => key},
        schedule_in: i * step
      )
    end)
    |> Oban.insert_all()
    |> length()
  end
end

defmodule Ket.Ops.Dashboards.Jobs.WarmView do
  @moduledoc "One view warm-up (`WarmViews`): runs the view's shared layout as the system, filling the run cache."
  use Oban.Worker,
    queue: :rollups,
    max_attempts: 1,
    unique: [period: 600, keys: [:env_id, :view_key], states: :incomplete]

  alias Ket.{Actor, Tenancy}
  alias Ket.Ops.Dashboards.Run

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => p, "env_id" => env, "view_key" => key}}) do
    case Tenancy.get_project(p) do
      nil ->
        {:cancel, "the project is gone"}

      project ->
        actor = %Actor{
          kind: :system,
          id: "views:warm",
          org_id: project.org_id,
          request_id: "warm-" <> key
        }

        case Run.warm(actor, p, env, key) do
          {:ok, _} -> :ok
          {:error, e} -> {:cancel, e.message}
        end
    end
  end
end
