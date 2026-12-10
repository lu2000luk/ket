defmodule Ket.Obs.LogQL.Compile do
  @moduledoc """
  LogQL (`Ket.Obs.LogQL.Parser`) to `Ket.Analytics` statements over the stream sources of `Ket.Obs.LogQL.Streams`
  (21 §5.3.3). The SQL is ClickHouse-flavoured like every analytics reader, with the dialect's own forms where they
  differ (`Ket.Analytics.dialect/0`: JSON values, regexes), so ClickHouse, DuckDB and Doris answer the same; every
  value is a bound parameter and attribute keys are quoted literals, never pasted user text.

  `plan/2` pushes the selector and the leading line and label filters (string comparisons, regexes anchored like
  RE2's full match, numbers) into the WHERE clause; the stages after them run in `Ket.Obs.LogQL.Pipeline`.
  `complete` is true when nothing is left to Ket's side: a log query then reads exactly `limit` lines and a
  counting metric (`count_over_time`, `rate`, `bytes_over_time`, `bytes_rate`) counts on the store
  (`:buckets`).
  """

  alias Ket.Error
  alias Ket.Obs.LogQL.Streams

  @max_values 1000

  @typedoc "A compiled selector and pushed-down stages."
  @type plan :: %{
          source: atom(),
          conds: [String.t()],
          params: map(),
          rest: [tuple()],
          complete: boolean()
        }

  @doc "Compiles a parsed log query's selector and leading filters (`log` as `Parser` gives it)."
  @spec plan(map()) :: plan()
  def plan(%{source: source, matchers: ms, stages: stages}) do
    {pushed, rest} = Enum.split_while(stages, &pushable?(source, &1))
    st = %{params: %{}, n: 0}
    {mconds, st} = Enum.map_reduce(ms, st, &matcher_sql(source, &1, &2))
    {sconds, st} = Enum.map_reduce(pushed, st, &stage_sql(source, &1, &2))

    %{
      source: source,
      conds: mconds ++ sconds,
      params: st.params,
      rest: rest,
      complete: rest == []
    }
  end

  @doc "Every label a query names (matchers, filters, groupings, unwraps, drop/keep, label_format sources)."
  @spec labels_used(tuple() | map()) :: [String.t()]
  def labels_used({:log, log}), do: labels_used(log)
  def labels_used({:metric, m}), do: labels_used(m)
  def labels_used({:range, _f, log, _r, _p, g}), do: labels_used(log) ++ grouping_labels(g)
  def labels_used({:agg, _op, g, _p, inner}), do: grouping_labels(g) ++ labels_used(inner)
  def labels_used({:bin, _op, a, b, _}), do: labels_used(a) ++ labels_used(b)
  def labels_used({kind, _}) when kind in [:num, :vector], do: []

  def labels_used(%{matchers: ms, stages: stages}),
    do: Enum.map(ms, &elem(&1, 0)) ++ Enum.flat_map(stages, &stage_labels/1)

  defp grouping_labels(nil), do: []
  defp grouping_labels({_kind, ls}), do: ls

  defp stage_labels({:label_filter, c}), do: cond_labels(c)
  defp stage_labels({:unwrap, l, _}), do: [l]
  defp stage_labels({kind, ms}) when kind in [:drop, :keep], do: Enum.map(ms, &elem(&1, 0))

  defp stage_labels({:label_format, fs}),
    do: Enum.flat_map(fs, fn {_dst, f} -> format_labels(f) end)

  defp stage_labels(_stage), do: []

  defp format_labels({:rename, src}), do: [src]
  defp format_labels({:tpl, tpl}), do: for({:label, l} <- tpl, do: l)

  defp cond_labels({op, a, b}) when op in [:and, :or], do: cond_labels(a) ++ cond_labels(b)
  defp cond_labels({:cmp, l, _op, _v}), do: [l]

  # ---- pushdown ----

  defp pushable?(source, {:line, _kind, _alts}), do: Streams.line_sql(source) != nil
  defp pushable?(_source, {:label_filter, c}), do: pushable_cond?(c)
  defp pushable?(_source, _stage), do: false

  defp pushable_cond?({op, a, b}) when op in [:and, :or],
    do: pushable_cond?(a) and pushable_cond?(b)

  defp pushable_cond?({:cmp, _l, _op, {t, _}}), do: t in [:str, :num]

  defp matcher_sql(source, {l, op, v}, st), do: str_cmp(Streams.label_sql(source, l), op, v, st)

  defp stage_sql(source, {:line, kind, alts}, st) do
    x = Streams.line_sql(source)
    d = Ket.Analytics.dialect()

    {parts, st} =
      Enum.map_reduce(alts, st, fn v, st ->
        case kind do
          k when k in [:contains, :not_contains] ->
            {p, st} = param(st, "String", v)
            {"#{d.position(x, p)} > 0", st}

          _ ->
            {p, st} = param(st, "String", v)
            {d.regex_match(x, p), st}
        end
      end)

    any = "(" <> Enum.join(parts, " OR ") <> ")"
    {if(kind in [:contains, :match], do: any, else: "NOT " <> any), st}
  end

  defp stage_sql(source, {:label_filter, c}, st), do: cond_sql(source, c, st)

  defp cond_sql(source, {op, a, b}, st) when op in [:and, :or] do
    {a, st} = cond_sql(source, a, st)
    {b, st} = cond_sql(source, b, st)
    {"(#{a} #{op |> to_string() |> String.upcase()} #{b})", st}
  end

  defp cond_sql(source, {:cmp, l, op, {:str, s}}, st),
    do: str_cmp(Streams.label_sql(source, l), if(op == "==", do: "=", else: op), s, st)

  defp cond_sql(source, {:cmp, l, op, {:num, n}}, st) do
    {p, st} = param(st, "Float64", n * 1.0)

    {"toFloat64OrNull(#{Streams.label_sql(source, l)}) #{if op == "==", do: "=", else: op} #{p}",
     st}
  end

  defp str_cmp(x, op, v, st) when op in ["=", "!="] do
    {p, st} = param(st, "String", v)
    {"#{x} #{op} #{p}", st}
  end

  defp str_cmp(x, op, re, st) when op in ["=~", "!~"] do
    {p, st} = param(st, "String", "^(?:" <> re <> ")$")
    m = Ket.Analytics.dialect().regex_match(x, p)
    {if(op == "=~", do: m, else: "NOT #{m}"), st}
  end

  defp param(st, type, v) do
    name = "p#{st.n}"
    {"{#{name}:#{type}}", %{st | params: Map.put(st.params, name, v), n: st.n + 1}}
  end

  # ---- statements ----

  @doc """
  One statement (`%{sql, params, settings}`) for `{env_uuid, database}`:

    * `:lines`, `{plan, window, direction, limit}`: `[ts_ms, ns | Streams.material(source)]`, newest first for
      `:backward`
    * `:buckets`, `{plan, qfrom_ms, to_ms, g_ms, group, max_rows}`: `[bucket, g0…, count, bytes]` with bucket `j`
      covering `(qfrom + (j-1)·g, qfrom + j·g]`; `group` is `:stream` (the stream columns) or a list of labels
    * `:samples`, `{plan, qfrom_ms, to_ms, max_rows}`: as `:lines` over `(qfrom, to]`, oldest first
    * `:attr_keys`, `{column, window}` (`"attrs"` or `"resource_attrs"`): `[key]`
    * `:label_values`, `{plan, label, window}`: `[value]`
    * `:series`, `{plan, window, limit}`: distinct `Streams.stream_columns(source)`
    * `:stats`, `{plan, window}`: `[entries, bytes]`

  `window` is `%{from, to}` (DateTime).
  """
  @spec statement(atom(), {String.t(), String.t()}, tuple()) :: map()
  def statement(:lines, ed, {plan, window, direction, limit}) do
    dir = if direction == :forward, do: "ASC", else: "DESC"
    order = if plan.source == :logs, do: "ts #{dir}, time_ns #{dir}", else: "ts #{dir}"

    sql = """
    SELECT toUnixTimestamp64Milli(ts), #{ns(plan.source)}, #{Enum.join(Streams.material(plan.source), ", ")}
    FROM #{table(ed, plan)}
    WHERE #{where(plan, :window)}
    ORDER BY #{order} LIMIT {limit:UInt32}
    """

    stmt(sql, plan.params, ed, window_params(window), %{"limit" => limit})
  end

  def statement(:samples, ed, {plan, qfrom, to, max}) do
    sql = """
    SELECT toUnixTimestamp64Milli(ts), #{ns(plan.source)}, #{Enum.join(Streams.material(plan.source), ", ")}
    FROM #{table(ed, plan)}
    WHERE #{where(plan, :range)}
    ORDER BY ts LIMIT {rows:UInt32}
    """

    stmt(sql, plan.params, ed, %{"from" => qfrom, "to" => to}, %{"rows" => max + 1})
  end

  def statement(:buckets, ed, {plan, qfrom, to, g, group, max}) do
    exprs =
      case group do
        :stream -> Streams.stream_columns(plan.source)
        labels -> Enum.map(labels, &Streams.label_sql(plan.source, &1))
      end

    cols = exprs |> Enum.with_index() |> Enum.map_join(fn {e, i} -> ", #{e} AS g#{i}" end)
    groups = Enum.map_join(0..(length(exprs) - 1)//1, fn i -> ", g#{i}" end)
    bytes = if line = Streams.line_sql(plan.source), do: "sum(lengthUTF8(#{line}))", else: "0"

    sql = """
    SELECT intDiv(toUnixTimestamp64Milli(ts) - {from:Int64} - 1, {g:Int64}) + 1 AS b#{cols}, count() AS n, #{bytes} AS nb
    FROM #{table(ed, plan)}
    WHERE #{where(plan, :range)}
    GROUP BY b#{groups}
    ORDER BY b LIMIT {rows:UInt32}
    """

    stmt(sql, plan.params, ed, %{"from" => qfrom, "to" => to}, %{"g" => g, "rows" => max + 1})
  end

  def statement(:attr_keys, ed, {col, window}) when col in ["attrs", "resource_attrs"] do
    d = Ket.Analytics.dialect()

    sql = """
    SELECT DISTINCT k FROM (
      SELECT #{d.unnest(d.json_keys(col))} AS k FROM #{elem(ed, 1)}.otel_logs
      WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
        AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND #{col} != '' AND #{col} != '{}'
    ) AS x
    ORDER BY k LIMIT #{@max_values}
    """

    stmt(sql, %{}, ed, window_params(window), %{})
  end

  def statement(:label_values, ed, {plan, label, window}) do
    sql = """
    SELECT v FROM (
      SELECT DISTINCT #{Streams.label_sql(plan.source, label)} AS v
      FROM #{table(ed, plan)}
      WHERE #{where(plan, :window)}
    ) AS x
    WHERE v != ''
    ORDER BY v LIMIT #{@max_values}
    """

    stmt(sql, plan.params, ed, window_params(window), %{})
  end

  def statement(:series, ed, {plan, window, limit}) do
    sql = """
    SELECT DISTINCT #{Enum.join(Streams.stream_columns(plan.source), ", ")}
    FROM #{table(ed, plan)}
    WHERE #{where(plan, :window)}
    LIMIT {limit:UInt32}
    """

    stmt(sql, plan.params, ed, window_params(window), %{"limit" => limit})
  end

  def statement(:stats, ed, {plan, window}) do
    bytes = if line = Streams.line_sql(plan.source), do: "sum(lengthUTF8(#{line}))", else: "0"

    sql = """
    SELECT count() AS n, #{bytes} AS nb
    FROM #{table(ed, plan)}
    WHERE #{where(plan, :window)}
    """

    stmt(sql, plan.params, ed, window_params(window), %{})
  end

  # otel_logs keeps the nanoseconds; the other sources have milliseconds (Streams.entry fills them in)
  defp ns(:logs), do: "toString(time_ns)"
  defp ns(_source), do: "''"

  defp table({_env, db}, plan), do: "#{db}.#{Streams.table(plan.source)}"

  defp where(plan, kind) do
    window =
      case kind do
        :window ->
          [
            "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
            "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')"
          ]

        :range ->
          [
            "ts > fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
            "ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')"
          ]
      end

    Enum.join(["env_id = {env:UUID}" | window] ++ plan.conds, " AND ")
  end

  defp window_params(%{from: from, to: to}), do: %{"from" => ms(from), "to" => ms(to)}

  defp stmt(sql, params, {env, _db}, window, extra) do
    %{
      sql: sql,
      params: params |> Map.merge(window) |> Map.merge(extra) |> Map.put("env", env),
      settings: []
    }
  end

  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

  @doc "`forbidden` when the query names a masked label."
  @spec check_masked([String.t()], MapSet.t()) :: :ok | {:error, Error.t()}
  def check_masked(labels, masked) do
    case Enum.find(labels, &MapSet.member?(masked, &1)) do
      nil -> :ok
      l -> {:error, Error.new(:forbidden, "LogQL: filtering or grouping on #{l} needs pii:read")}
    end
  end
end
