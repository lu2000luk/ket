defmodule Ket.Query.Paths do
  @moduledoc """
  Paths compiler (02 §10.3). The AST takes no `series` (except around a funnel, below); `paths: %{types,
  start, end, steps, edge_limit, per, cleaning, groupings, exclude, window, min_edge_weight,
  max_edge_weight, funnel_step, funnel_mode}`.

  Per session (`per: "session"`, default) or per canonical user (`per: "user"`, one path over the range), the
  time-ordered nodes (`groupArraySorted` of `(ts, node)`) with consecutive repeats collapsed. A node is
  `e:<event>` (every event but `$pageview` and `$screen`), `p:<pathname>` (`$pageview`) or
  `s:<screen_name>` (`$screen`), each only when its type is in `types`. Its name is first rewritten by the
  `cleaning` rules in order (`replaceRegexpAll(name, regex, alias)`, PostHog's path cleaning), then by the
  first matching `groupings` wildcard (`/product/*` matches any text for `*`; the name becomes the pattern).
  Nodes in `exclude` (cleaned names) are dropped before repeats collapse.

  A session is a `session_id`; events without one (the zero UUID) form one path per canonical user
  (`ket_canon`, §8.5), so a merged user's anonymous and identified events join. Anchors:

    * `start`: the path begins at the session's first `start` node; sessions without it are dropped;
    * `end`: the path stops at the first `end` node (after `start`, if given); sessions without it are dropped.
      With `end` and no `start`, the path is the last `steps` nodes up to `end`;
    * `window`: only nodes within that time after the path's first node (`start`), or, with only `end`,
      before the `end` node.

  Then the first `steps` nodes (02 §10.3: at most 20). Level 1 is the path's first node; an edge at level `i`
  goes from the node at step `i` to the one at step `i + 1`. Edges outside `min_edge_weight..max_edge_weight`
  are dropped. Per level, the top `edge_limit` (default 50) nodes and edges by count are kept and the rest fold
  into `$other`. Per node, `dc` counts the paths that end there (drop-off: the path, after its anchors, has no
  further node; a path cut by `steps` does not end at its last kept node).

  Around a funnel (`funnel_step: k`, PostHog's funnel paths; `series` and `funnel` as in kind funnel, the
  funnel's own outcome `Ket.Query.Funnels.outcome/4`), one path per user over the events in a time span of
  that user's furthest attempt (bounds inclusive): `between` (default) from step k-1 to step k of users who
  reached step k; `dropoff` from step k-1 to the end of the window of users who reached k-1 but not k; `after`
  the window after step k and `before` the window before step k, of users who reached step k.

  Output rows: `k` (0 node, 1 edge), `lvl`, `s` (node or edge source), `d` (edge target, `''` for a node),
  `cnt` (sessions or users), `dc` (paths ending at the node; 0 for edges).
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Funnels, Limits, Params, Range}

  @types ~w(event page screen)
  @prefix %{"event" => "e:", "page" => "p:", "screen" => "s:"}
  @modes ~w(between dropoff after before)
  # shortcut: a session's path is built from its first 1000 matching events (bounds memory per session, and
  # per user for session-less events); an anchor past them is not seen. Raise it if real sessions are longer.
  @max_session_events 1000
  @max_window_ms 1100 * 86_400_000

  @doc "Paths-only checks; fills `paths` defaults and sets `series` to `[]` (unless around a funnel)."
  @spec validate(Ast.t()) :: {:ok, Ast.t()} | {:error, Error.t()}
  def validate(%Ast{} = ast) do
    o = options(ast.paths)
    funnel? = o.funnel_step != nil
    n = length(ast.series || [])

    checks = funnel_checks(ast, o, funnel?, n) ++ node_checks(ast, o) ++ option_checks(o)

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, %{ast | series: if(funnel?, do: ast.series, else: []), paths: o}}
      {_, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  defp funnel_checks(ast, o, funnel?, n) do
    [
      {funnel? or ast.series == nil, "paths take no series"},
      {not funnel? or n >= 2, "paths around a funnel need its steps in series"},
      {not funnel? or o.funnel_step < n, "paths funnel_step must be 1..#{n - 1}"},
      {o.funnel_mode in @modes, "paths funnel_mode must be among #{Enum.join(@modes, ", ")}"}
    ]
  end

  # cleaning patterns are written by insight authors (trusted, R-1), compiled only to validate; ClickHouse runs them
  # with RE2
  # sobelow_skip ["DOS.Regex"]
  defp node_checks(ast, o) do
    [
      {Enum.all?([ast.breakdown, ast.formula, ast.compare], &is_nil/1),
       "paths take no breakdown, formula or compare"},
      {Enum.all?([o.start, o.end | o.exclude], &(&1 == nil or &1.type in o.types)),
       "paths start, end and exclude must be of an included type"},
      {o.start == nil or o.start != o.end, "paths start and end must differ"},
      # interpolated into the SQL: checked here too for an `%Ast{}` that skipped the schema
      {o.types != [] and o.types -- @types == [],
       "paths types must be among #{Enum.join(@types, ", ")}"},
      # ClickHouse reports a bad replaceRegexpAll pattern as a generic BAD_ARGUMENTS: check it here
      # (re2 accepts nearly all of what PCRE compiles; a PCRE-only construct still fails in ClickHouse)
      {Enum.all?(o.cleaning, &match?({:ok, _}, Regex.compile(&1.regex))),
       "paths cleaning has an invalid regex"}
    ]
  end

  defp option_checks(o) do
    [
      {o.steps in 2..20//1, "paths steps must be 2..20"},
      {o.edge_limit in 1..50//1, "paths edge_limit must be 1..50"},
      {o.per in ~w(session user), "paths per must be session or user"},
      {o.window_ms == nil or o.window_ms in 1..@max_window_ms//1,
       "paths window must be at most 1100 days"},
      {o.min_edge_weight == nil or o.max_edge_weight == nil or
         o.min_edge_weight <= o.max_edge_weight, "paths min_edge_weight is over max_edge_weight"},
      {length(o.cleaning) <= 20 and length(o.groupings) <= 20 and length(o.exclude) <= 50,
       "paths take at most 20 cleaning rules, 20 groupings and 50 exclusions"}
    ]
  end

  @defaults %{
    types: @types,
    steps: 5,
    edge_limit: 50,
    per: "session",
    cleaning: [],
    groupings: [],
    exclude: [],
    funnel_mode: "between"
  }

  defp options(nil), do: options(%Ast.Paths{})

  defp options(p) do
    o =
      Map.merge(@defaults, p |> Map.delete(:__struct__) |> Map.reject(fn {_, v} -> is_nil(v) end))

    w = o[:window]

    %{
      types: Enum.uniq(o.types),
      start: point(o[:start]),
      end: point(o[:end]),
      steps: o.steps,
      edge_limit: o.edge_limit,
      per: if(o[:funnel_step], do: "user", else: o.per),
      cleaning: for(c <- o.cleaning, do: %{regex: c.regex, alias: c.alias}),
      groupings: o.groupings,
      exclude: Enum.map(o.exclude, &point/1),
      window: w && %{value: w.value, unit: w.unit},
      window_ms: w && w.value * Range.unit_secs(w.unit) * 1000,
      min_edge_weight: o[:min_edge_weight],
      max_edge_weight: o[:max_edge_weight],
      funnel_step: o[:funnel_step],
      funnel_mode: o.funnel_mode
    }
  end

  defp point(nil), do: nil
  defp point(pt), do: %{type: pt.type, name: pt.name}

  @doc false
  # a wildcard grouping as an anchored re2 pattern: `*` is any text, everything else literal
  def glob_regex(glob) do
    "^" <> (glob |> String.split("*") |> Enum.map_join(".*", &Regex.escape/1)) <> "$"
  end

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{paths: o} = ast, prep, %Ctx{} = ctx, period) do
    {with_sql, rows_from, params} = source(ast, prep, ctx, period)
    {where, params} = where(ast, prep, ctx, params)
    {lbl, params} = label(o, params)
    {s, params} = bind_point(o.start, params)
    {e, params} = bind_point(o.end, params)
    {excl, params} = excluded(o.exclude, params)
    {weights, params} = weights(o, params)
    k = o.edge_limit
    %{f0: f0, ft0: ft0, f: f, ft: ft, c: c, p: p, keep: keep, last: last} = anchors(o, s, e)
    {group, group_by} = grouping(o.per, ctx)

    # per path: its nodes (k 0, with `last` on the final one) and its edges (k 1)
    edges =
      String.trim_trailing("""
      arrayConcat(
                       arrayMap(i -> (toUInt8(0), toUInt32(i), p[i], '', toUInt8(i = length(p) AND #{last})),
                                range(1, length(p) + 1)),
                       arrayMap(i -> (toUInt8(1), toUInt32(i), p[i], p[i + 1], toUInt8(0)),
                                range(1, length(p))))
      """)

    sql = """
    WITH #{with_sql}
    SELECT k, lvl, s, d, toUInt64(sum(c)) AS cnt, toUInt64(sum(dc)) AS dc FROM (
      SELECT k, lvl, if(rk <= #{k}, src, '$other') AS s, if(rk <= #{k} OR k = 0, dst, '$other') AS d, c, dc
      FROM (
        SELECT k, lvl, src, dst, c, dc,
               row_number() OVER (PARTITION BY k, lvl ORDER BY c DESC, src, dst) AS rk
        FROM (
          SELECT x.1 AS k, x.2 AS lvl, x.3 AS src, x.4 AS dst, count() AS c, sum(x.5) AS dc
          FROM (
            SELECT #{Ket.Analytics.dialect().unnest(edges)} AS x
            FROM (
              SELECT #{c} AS c, #{p} AS p FROM (
                SELECT d, #{f} AS f, #{ft} AS ft FROM (
                  SELECT d, #{f0} AS f0, #{ft0} AS ft0 FROM (
                    SELECT arrayMap(x -> x.2, a) AS d, arrayMap(x -> x.1, a) AS dt
                    FROM (
                      -- consecutive repeats collapse to their first event
                      SELECT arrayFilter((x, i) -> i = 1 OR x.2 != a0[i - 1].2, a0, arrayEnumerate(a0)) AS a
                      FROM (
                        SELECT groupArraySorted(#{@max_session_events})((t, lbl)) AS a0
                        FROM (
                          SELECT toUInt64(toUnixTimestamp64Milli(ts)) AS t, session_id, #{group}, #{lbl} AS lbl
                          FROM #{rows_from}
                          WHERE #{where}
                        )
                        WHERE lbl != ''#{excl}
                        GROUP BY #{group_by}
                      )
                    )
                  )
                )
                #{if keep != [], do: "WHERE " <> Enum.join(keep, " AND ")}
              )
            )
          )
          GROUP BY k, lvl, src, dst
          #{weights}
        )
      )
    )
    GROUP BY k, lvl, s, d
    ORDER BY k, lvl, s = '$other', cnt DESC, s, d
    """

    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    {:ok,
     %Compiled{
       kind: :paths,
       sql: sql,
       params: params.map,
       settings: Limits.settings(ctx.limits, comment),
       period: period,
       interval: prep.interval,
       timezone: prep.timezone,
       plans: [:raw]
     }}
  end

  # `f0`/`ft0`: nodes and ms from the start anchor; `f`/`ft`: within the window; `c`: up to the end anchor;
  # `p`: the kept `steps` nodes; `keep`: the anchors' presence; `last`: whether `p`'s last node ends the path
  defp anchors(o, s, e) do
    end_only = e != nil and s == nil
    w = o.window_ms

    {f, ft} = window_cut(w, end_only)

    %{
      f0: if(s, do: "arraySlice(d, indexOf(d, #{s}))", else: "d"),
      ft0: if(s, do: "arraySlice(dt, indexOf(d, #{s}))", else: "dt"),
      f: f,
      ft: ft,
      c: end_cut(e, w, end_only),
      p:
        if(end_only,
          do: "arraySlice(c, greatest(1, toInt64(length(c)) - #{o.steps - 1}))",
          else: "arraySlice(c, 1, #{o.steps})"
        ),
      keep: Enum.reject([s && "has(d, #{s})", e && "has(f, #{e})"], &is_nil/1),
      last: if(end_only, do: "1", else: "length(p) = length(c)")
    }
  end

  defp window_cut(w, false) when is_integer(w),
    do:
      {"arraySlice(f0, 1, arrayCount(t -> t <= ft0[1] + #{w}, ft0))",
       "arraySlice(ft0, 1, arrayCount(t -> t <= ft0[1] + #{w}, ft0))"}

  defp window_cut(_, _), do: {"f0", "ft0"}

  defp end_cut(nil, _, _), do: "f"

  defp end_cut(e, w, true) when is_integer(w) do
    first = "arrayFirstIndex(t -> t + #{w} >= ft[indexOf(f, #{e})], ft)"
    "arraySlice(f, #{first}, indexOf(f, #{e}) - #{first} + 1)"
  end

  defp end_cut(e, _, _), do: "arraySlice(f, 1, indexOf(f, #{e}))"

  # per session, session-less events form one path per canonical user; per user, one path per user
  defp grouping("session", ctx) do
    zero = "toUUID('00000000-0000-0000-0000-000000000000')"
    {"if(session_id = #{zero}, #{ctx.canon_fn}(user_id), #{zero}) AS u", "session_id, u"}
  end

  defp grouping("user", ctx), do: {"#{ctx.canon_fn}(user_id) AS u", "u"}

  # `{with_sql, FROM clause, params}`: events, or around a funnel the events joined to each user's span
  defp source(%{paths: %{funnel_step: nil}} = ast, prep, ctx, period) do
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, prep.interval, period, params)
    {with_sql, tbl(ctx, ast), params}
  end

  defp source(%{paths: o, funnel: fun} = ast, prep, ctx, period) do
    {with_sql, per_user, params} = Funnels.outcome(ast, prep, ctx, period)
    k = o.funnel_step
    w = fun.window_ms

    {cond, lo, hi} =
      case o.funnel_mode do
        "between" ->
          {"level >= #{k + 1}", "times[#{k}]", "times[#{k + 1}]"}

        "dropoff" ->
          {"level = #{k}", "times[#{k}]", "times[1] + #{w}"}

        "after" ->
          {"level >= #{k + 1}", "times[#{k + 1}]", "times[#{k + 1}] + #{w}"}

        "before" ->
          {"level >= #{k + 1}", "greatest(times[#{k + 1}], #{w}) - #{w}", "times[#{k + 1}]"}
      end

    from = """
    #{tbl(ctx, ast)} INNER JOIN (
                          SELECT u AS fu, #{lo} AS lo, #{hi} AS hi FROM (#{per_user}) WHERE #{cond}
                        ) AS fs ON #{ctx.canon_fn}(user_id) = fs.fu
    """

    {with_sql, String.trim_trailing(from), params}
  end

  defp bind_point(nil, params), do: {nil, params}
  defp bind_point(pt, params), do: Params.bind(params, @prefix[pt.type] <> pt.name, "String")

  defp excluded([], params), do: {"", params}

  defp excluded(points, params) do
    {p, params} =
      Params.bind(params, Enum.map(points, &(@prefix[&1.type] <> &1.name)), "Array(String)")

    {" AND NOT has(#{p}, lbl)", params}
  end

  defp weights(%{min_edge_weight: nil, max_edge_weight: nil}, params), do: {"", params}

  defp weights(o, params) do
    {lo, params} = Params.bind(params, o.min_edge_weight || 0, "UInt64")
    {hi, params} = Params.bind(params, o.max_edge_weight || 18_446_744_073_709_551_615, "UInt64")
    {"HAVING k = 0 OR (c >= #{lo} AND c <= #{hi})", params}
  end

  # node of an event row; '' = not a node of the included types
  defp label(o, params) do
    {clean, params} = cleaner(o.cleaning, o.groupings, params)
    page = if "page" in o.types, do: "concat('p:', #{clean.("pathname")})", else: "''"

    screen =
      if "screen" in o.types, do: "concat('s:', #{clean.("toString(screen_name)")})", else: "''"

    event = if "event" in o.types, do: "concat('e:', #{clean.("toString(event)")})", else: "''"
    {"multiIf(event = '$pageview', #{page}, event = '$screen', #{screen}, #{event})", params}
  end

  # a function from a name expression to its cleaned and grouped expression; every pattern is a bound param
  defp cleaner(rules, groupings, params) do
    {rules, params} =
      Enum.map_reduce(rules, params, fn r, params ->
        {re, params} = Params.bind(params, r.regex, "String")
        {al, params} = Params.bind(params, r.alias, "String")
        {{re, al}, params}
      end)

    {groups, params} =
      Enum.map_reduce(groupings, params, fn g, params ->
        {re, params} = Params.bind(params, glob_regex(g), "String")
        {name, params} = Params.bind(params, g, "String")
        {{re, name}, params}
      end)

    fun = fn x ->
      rules
      |> Enum.reduce(x, fn {re, al}, acc -> "replaceRegexpAll(#{acc}, #{re}, #{al})" end)
      |> grouped(groups)
    end

    {fun, params}
  end

  defp grouped(cleaned, []), do: cleaned

  defp grouped(cleaned, groups) do
    arms = Enum.map_join(groups, ", ", fn {re, name} -> "match(#{cleaned}, #{re}), #{name}" end)
    "multiIf(#{arms}, #{cleaned})"
  end

  defp tbl(ctx, %{sampling: nil}), do: "#{ctx.database}.events"
  defp tbl(ctx, %{sampling: x}), do: Ket.Analytics.dialect().sample("#{ctx.database}.events", x)

  defp where(%{paths: o} = ast, prep, ctx, params) do
    range =
      case {o.funnel_step, ast.funnel} do
        {nil, _} ->
          ["ts >= from_ts", "ts < to_ts"]

        # around a funnel: the users' spans reach a window before the range and two after its end
        {_, %{window_ms: w}} ->
          [
            "ts >= from_ts - toIntervalMillisecond(#{w})",
            "ts < to_ts + toIntervalMillisecond(#{2 * w})",
            "toUInt64(toUnixTimestamp64Milli(ts)) >= fs.lo",
            "toUInt64(toUnixTimestamp64Milli(ts)) <= fs.hi"
          ]
      end

    base =
      ["env_id = {env:UUID}" | range] ++
        if(ast.exclude_bots, do: ["is_bot = 0"], else: [])

    {preds, params} = Enum.map_reduce(ast.filters, params, &Filter.sql(&1, ctx, &2))

    {tests, params} =
      if ast.exclude_test_accounts do
        Enum.map_reduce(prep.test_filters, params, fn tf, params ->
          {sql, params} = Filter.sql(tf, ctx, params)
          {"NOT (#{sql})", params}
        end)
      else
        {[], params}
      end

    {Enum.join(base ++ preds ++ tests, "\n                    AND "), params}
  end
end
