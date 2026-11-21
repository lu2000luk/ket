defmodule Ket.Query.Paths do
  @moduledoc """
  Paths compiler (02 §10.3). The AST takes no `series`; `paths: %{types, start, end, steps, edge_limit}`.

  Per session, the time-ordered nodes (`groupArraySorted` of `(ts, node)`) with consecutive repeats collapsed
  (`arrayCompact`). A node is `e:<event>` (every event but `$pageview` and `$screen`), `p:<pathname>`
  (`$pageview`) or `s:<screen_name>` (`$screen`), each only when its type is in `types`.

  A session is a `session_id`; events without one (the zero UUID) form one path per canonical user
  (`ket_canon`, §8.5), so a merged user's anonymous and identified events join. Anchors:

    * `start`: the path begins at the session's first `start` node; sessions without it are dropped;
    * `end`: the path stops at the first `end` node (after `start`, if given); sessions without it are dropped.
      With `end` and no `start`, the path is the last `steps` nodes up to `end`.

  Then the first `steps` nodes (02 §10.3: at most 20). Level 1 is the path's first node; an edge at level `i`
  goes from the node at step `i` to the one at step `i + 1`. Per level, the top `edge_limit` (default 50) nodes
  and edges by session count are kept and the rest fold into `$other`.

  Output rows: `k` (0 node, 1 edge), `lvl`, `s` (node or edge source), `d` (edge target, `''` for a node),
  `cnt` (sessions).
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Limits, Params, Range}

  @types ~w(event page screen)
  @prefix %{"event" => "e:", "page" => "p:", "screen" => "s:"}
  # shortcut: a session's path is built from its first 1000 matching events (bounds memory per session, and
  # per user for session-less events); an anchor past them is not seen. Raise it if real sessions are longer.
  @max_session_events 1000

  @doc "Paths-only checks; fills `paths` defaults and sets `series` to `[]`."
  @spec validate(Ast.t()) :: {:ok, Ast.t()} | {:error, Error.t()}
  def validate(%Ast{} = ast) do
    %{types: types, start: start, end: stop, steps: steps, edge_limit: limit} =
      o = options(ast.paths)

    checks = [
      {ast.series == nil, "paths take no series"},
      {Enum.all?([ast.breakdown, ast.formula, ast.compare], &is_nil/1),
       "paths take no breakdown, formula or compare"},
      {Enum.all?([start, stop], &(&1 == nil or &1.type in types)),
       "paths start and end must be of an included type"},
      {start == nil or start != stop, "paths start and end must differ"},
      # interpolated into the SQL: checked here too for an `%Ast{}` that skipped the schema
      {types != [] and types -- @types == [],
       "paths types must be among #{Enum.join(@types, ", ")}"},
      {steps in 2..20//1, "paths steps must be 2..20"},
      {limit in 1..50//1, "paths edge_limit must be 1..50"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, %{ast | series: [], paths: o}}
      {_, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  defp options(nil), do: options(%{types: nil, start: nil, end: nil, steps: nil, edge_limit: nil})

  defp options(p) do
    %{
      types: Enum.uniq(p.types || @types),
      start: point(p.start),
      end: point(p.end),
      steps: p.steps || 5,
      edge_limit: p.edge_limit || 50
    }
  end

  defp point(nil), do: nil
  defp point(pt), do: %{type: pt.type, name: pt.name}

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{paths: o} = ast, prep, %Ctx{} = ctx, period) do
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, prep.interval, period, params)
    {where, params} = where(ast, prep, ctx, params)
    {s, params} = bind_point(o.start, params)
    {e, params} = bind_point(o.end, params)
    n = o.steps
    k = o.edge_limit
    canon = "#{ctx.canon_fn}(user_id)"
    zero = "toUUID('00000000-0000-0000-0000-000000000000')"

    f = if s, do: "arraySlice(d, indexOf(d, #{s}))", else: "d"
    c = if e, do: "arraySlice(f, 1, indexOf(f, #{e}))", else: "f"

    p =
      if e && !s,
        do: "arraySlice(c, greatest(1, toInt64(length(c)) - #{n - 1}))",
        else: "arraySlice(c, 1, #{n})"

    keep = Enum.reject([s && "has(d, #{s})", e && "has(f, #{e})"], &is_nil/1)

    sql = """
    WITH #{with_sql}
    SELECT k, lvl, s, d, toUInt64(sum(c)) AS cnt FROM (
      SELECT k, lvl, if(rk <= #{k}, src, '$other') AS s, if(rk <= #{k} OR k = 0, dst, '$other') AS d, c
      FROM (
        SELECT k, lvl, src, dst, c,
               row_number() OVER (PARTITION BY k, lvl ORDER BY c DESC, src, dst) AS rk
        FROM (
          SELECT x.1 AS k, x.2 AS lvl, x.3 AS src, x.4 AS dst, count() AS c
          FROM (
            SELECT arrayJoin(arrayConcat(
                     arrayMap(i -> (toUInt8(0), toUInt32(i), p[i], ''), range(1, length(p) + 1)),
                     arrayMap(i -> (toUInt8(1), toUInt32(i), p[i], p[i + 1]), range(1, length(p))))) AS x
            FROM (
              SELECT #{f} AS f, #{c} AS c, #{p} AS p
              FROM (
                SELECT arrayCompact(arrayMap(x -> x.2, groupArraySorted(#{@max_session_events})((ts, lbl)))) AS d
                FROM (
                  SELECT ts, session_id, if(session_id = #{zero}, #{canon}, #{zero}) AS u, #{label(o.types)} AS lbl
                  FROM #{tbl(ctx, ast)}
                  WHERE #{where}
                )
                WHERE lbl != ''
                GROUP BY session_id, u
              )
              #{if keep != [], do: "WHERE " <> Enum.join(keep, " AND ")}
            )
          )
          GROUP BY k, lvl, src, dst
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

  defp bind_point(nil, params), do: {nil, params}
  defp bind_point(pt, params), do: Params.bind(params, @prefix[pt.type] <> pt.name, "String")

  # node of an event row; '' = not a node of the included types
  defp label(types) do
    page = if "page" in types, do: "concat('p:', pathname)", else: "''"
    screen = if "screen" in types, do: "concat('s:', toString(screen_name))", else: "''"
    event = if "event" in types, do: "concat('e:', toString(event))", else: "''"
    "multiIf(event = '$pageview', #{page}, event = '$screen', #{screen}, #{event})"
  end

  defp tbl(ctx, %{sampling: nil}), do: "#{ctx.database}.events"
  # the fraction is a validated float: SAMPLE needs a literal, not a param
  defp tbl(ctx, %{sampling: x}), do: "#{ctx.database}.events SAMPLE #{x}"

  defp where(ast, prep, ctx, params) do
    base =
      ["env_id = {env:UUID}", "ts >= from_ts", "ts < to_ts"] ++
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
