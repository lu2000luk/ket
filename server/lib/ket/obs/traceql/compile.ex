defmodule Ket.Obs.TraceQL.Compile do
  @moduledoc """
  TraceQL (`Ket.Obs.TraceQL.Parser`) to `Ket.Analytics` statements over `otel_spans` (21 §5.3.2). The SQL is
  ClickHouse-flavoured like every analytics reader, with the dialect's own forms where they differ
  (`Ket.Analytics.dialect/0`: JSON values, regexes, quantiles), so ClickHouse, DuckDB and Doris answer the same; every
  value is a bound parameter and attribute keys are quoted literals, never pasted user text.

  `plan/2` numbers the query's spanset filters and the fields its stages read. A search is two statements:
  `:candidates` (the newest traces whose spans can satisfy the query: a `countIf(filter) > 0` per filter, combined
  as the spanset operators combine them) and `:spans` (those traces' spans with one flag column per filter and one
  text column per field); `Ket.Obs.TraceQL.Eval` then applies the spanset operators, structure and pipeline exactly.
  `:summaries` reads the traces' root and duration from the `otel_traces` rollup. Metrics are one `:metrics`
  statement grouped by step and the `by()` fields; `:tags` and `:tag_values` list attribute keys and values.
  """

  alias Ket.Error
  alias Ket.Obs.TraceQL.Parser
  alias Ket.Otel.Read

  @trace_level [:root_name, :root_service, :trace_duration]
  @numeric [:status, :kind, :duration, :trace_duration]
  @max_values 1000

  @typedoc "A compiled query: the numbered query, the filters' SQL, the fields, params and what it needs."
  @type plan :: %{
          query: map(),
          conds: [String.t()],
          fields: [term()],
          params: map(),
          trace_level: boolean(),
          tree: boolean()
        }

  @doc """
  Numbers the filters and fields of a parsed query and compiles the filters. `opts`: `masked` (attribute keys whose
  values are masked for the caller: a filter on one is `forbidden`).
  """
  @spec plan(map(), keyword()) :: {:ok, plan()} | {:error, Error.t()}
  def plan(query, opts \\ []) do
    {q, acc} = number_query(query, %{conds: [], fields: []})
    conds = Enum.reverse(acc.conds)
    fields = Enum.reverse(acc.fields)
    masked = Keyword.get(opts, :masked, MapSet.new())

    with :ok <- check_masked(conds, masked),
         :ok <- check_masked_fields(query, masked) do
      {sqls, st} = Enum.map_reduce(conds, %{params: %{}, n: 0}, &cond_sql/2)

      {:ok,
       %{
         query: q,
         conds: sqls,
         fields: fields,
         params: st.params,
         trace_level: Enum.any?(conds, &trace_level?/1) or Enum.any?(fields, &trace_level?/1),
         tree: tree?(q.expr)
       }}
    end
  catch
    {:traceql, msg} -> {:error, Error.new(:invalid_input, "TraceQL: " <> msg)}
  end

  # ---- numbering ----

  defp number_query(q, acc) do
    {expr, acc} = number_expr(q.expr, acc)
    {stages, acc} = Enum.map_reduce(q.stages, acc, &number_stage/2)

    {metrics, acc} =
      case q.metrics do
        nil ->
          {nil, acc}

        m ->
          {field, acc} = field_index(m.field, acc)
          {by, acc} = Enum.map_reduce(m.by, acc, &field_index/2)
          {%{m | field: field, by: by}, acc}
      end

    {%{q | expr: expr, stages: stages, metrics: metrics}, acc}
  end

  defp number_expr({:filter, c}, acc), do: cond_index(c, acc)

  defp number_expr({op, a, b}, acc) when op in [:and, :or] do
    {a, acc} = number_expr(a, acc)
    {b, acc} = number_expr(b, acc)
    {{op, a, b}, acc}
  end

  defp number_expr({:struct, op, a, b}, acc) do
    {a, acc} = number_expr(a, acc)
    {b, acc} = number_expr(b, acc)
    {{:struct, op, a, b}, acc}
  end

  defp number_expr({:sub, q}, acc) do
    {q, acc} = number_query(q, acc)
    {{:sub, q}, acc}
  end

  defp number_stage({:filter, c}, acc), do: cond_index(c, acc)

  defp number_stage({:agg, fun, field, op, v}, acc) do
    {i, acc} = field_index(field, acc)
    {{:agg, fun, i, op, v}, acc}
  end

  defp number_stage({kind, fields}, acc) when kind in [:select, :by] do
    {is, acc} = Enum.map_reduce(fields, acc, &field_index/2)
    {{kind, is}, acc}
  end

  defp cond_index(c, acc),
    do: {{:filter, length(acc.conds)}, %{acc | conds: [c | acc.conds]}}

  defp field_index(nil, acc), do: {nil, acc}

  defp field_index(f, acc) do
    case Enum.find_index(Enum.reverse(acc.fields), &(&1 == f)) do
      nil -> {{length(acc.fields), f}, %{acc | fields: [f | acc.fields]}}
      i -> {{i, f}, acc}
    end
  end

  defp tree?({:struct, _, _, _}), do: true
  defp tree?({op, a, b}) when op in [:and, :or], do: tree?(a) or tree?(b)
  defp tree?({:sub, q}), do: tree?(q.expr)
  defp tree?(_), do: false

  defp trace_level?({:intrinsic, i}), do: i in @trace_level
  defp trace_level?({:cmp, _, f, _}), do: trace_level?(f)
  defp trace_level?({:exists, f}), do: trace_level?(f)
  defp trace_level?({:not, c}), do: trace_level?(c)
  defp trace_level?({op, a, b}) when op in [:and, :or], do: trace_level?(a) or trace_level?(b)
  defp trace_level?(_), do: false

  defp check_masked(conds, masked) do
    keys = conds |> Enum.flat_map(&attr_keys/1) |> Enum.filter(&MapSet.member?(masked, &1))

    case keys do
      [] -> :ok
      [k | _] -> {:error, Error.new(:forbidden, "TraceQL: filtering on #{k} needs pii:read")}
    end
  end

  # metrics `by()`/field and aggregate stages expose or compare raw values; search `select`/`by` mask on output
  defp check_masked_fields(query, masked) do
    keys = for {:attr, _, k} <- value_fields(query), MapSet.member?(masked, k), do: k

    case keys do
      [] -> :ok
      [k | _] -> {:error, Error.new(:forbidden, "TraceQL: reading #{k} needs pii:read")}
    end
  end

  defp value_fields(q) do
    stages = for {:agg, _, f, _, _} <- q.stages, do: f
    metrics = if q.metrics, do: [q.metrics.field | q.metrics.by], else: []
    sub_fields(q.expr) ++ stages ++ metrics
  end

  defp sub_fields({:sub, q}), do: value_fields(q)
  defp sub_fields({op, a, b}) when op in [:and, :or], do: sub_fields(a) ++ sub_fields(b)
  defp sub_fields({:struct, _, a, b}), do: sub_fields(a) ++ sub_fields(b)
  defp sub_fields(_), do: []

  defp attr_keys({:cmp, _, {:attr, _, k}, _}), do: [k]
  defp attr_keys({:exists, {:attr, _, k}}), do: [k]
  defp attr_keys({:not, c}), do: attr_keys(c)
  defp attr_keys({op, a, b}) when op in [:and, :or], do: attr_keys(a) ++ attr_keys(b)
  defp attr_keys(_), do: []

  # ---- conditions ----

  defp cond_sql(true, st), do: {"true", st}

  defp cond_sql({op, a, b}, st) when op in [:and, :or] do
    {a, st} = cond_sql(a, st)
    {b, st} = cond_sql(b, st)
    {"(#{a} #{op |> to_string() |> String.upcase()} #{b})", st}
  end

  defp cond_sql({:not, c}, st) do
    {c, st} = cond_sql(c, st)
    {"NOT (#{c})", st}
  end

  defp cond_sql({:exists, {:intrinsic, _}}, st), do: {"true", st}
  defp cond_sql({:exists, f}, st), do: {"#{field_sql(f)} != ''", st}

  defp cond_sql({:cmp, op, {:intrinsic, i} = f, v}, st) when i in @numeric,
    do: numeric_cmp(field_sql(f), op, intrinsic_value(i, v), st)

  defp cond_sql({:cmp, op, f, {:str, s}}, st) when op in ["=~", "!~"] do
    {p, st} = param(st, "String", anchored(s))
    x = field_sql(f)
    m = Ket.Analytics.dialect().regex_match(x, p)
    if op == "=~", do: {m, st}, else: {"(#{x} != '' AND NOT #{m})", st}
  end

  defp cond_sql({:cmp, op, f, {:str, s}}, st) do
    {p, st} = param(st, "String", s)
    x = field_sql(f)

    case {op, f} do
      {"!=", {:attr, _, _}} -> {"(#{x} != '' AND #{x} != #{p})", st}
      _ -> {"#{x} #{op} #{p}", st}
    end
  end

  defp cond_sql({:cmp, op, f, {:bool, b}}, st) when op in ["=", "!="] do
    {p, st} = param(st, "String", to_string(b))
    {"#{field_sql(f)} #{op} #{p}", st}
  end

  defp cond_sql({:cmp, _op, _f, {:bool, _}}, _st),
    do: throw({:traceql, "booleans compare with = or !="})

  defp cond_sql({:cmp, op, f, {t, n}}, st) when t in [:num, :dur],
    do: float_cmp("toFloat64OrNull(#{field_sql(f)})", op, n, st)

  defp cond_sql({:cmp, _op, f, {t, _}}, _st),
    do: throw({:traceql, "#{field_name(f)} cannot compare with a #{t} value"})

  defp numeric_cmp(x, op, n, st) when is_integer(n) do
    {p, st} = param(st, "Int64", n)
    {"#{x} #{op} #{p}", st}
  end

  defp numeric_cmp(x, op, n, st), do: float_cmp(x, op, n, st)

  defp float_cmp(x, op, n, st) do
    {p, st} = param(st, "Float64", n * 1.0)
    {"#{x} #{op} #{p}", st}
  end

  defp intrinsic_value(:status, {:status, n}), do: n
  defp intrinsic_value(:kind, {:kind, n}), do: n
  defp intrinsic_value(i, {:str, s}) when i in [:status, :kind], do: named_value(i, s)
  defp intrinsic_value(i, {:num, n}) when i in [:status, :kind] and is_integer(n), do: n

  defp intrinsic_value(i, {t, n}) when i in [:duration, :trace_duration] and t in [:dur, :num],
    do: n

  defp intrinsic_value(i, {t, _}),
    do: throw({:traceql, "#{field_name({:intrinsic, i})} cannot compare with a #{t} value"})

  defp named_value(i, s) do
    names =
      if i == :status, do: Parser.statuses(), else: Parser.kinds()

    case Map.fetch(names, s) do
      {:ok, n} -> n
      :error -> throw({:traceql, "unknown #{i} #{inspect(s)}"})
    end
  end

  # TraceQL regexes match the whole value (RE2: no lookaround, no backreferences). Compiled here only to check
  # the syntax (≤ 1024 bytes, never run); the backend matches it.
  # sobelow_skip ["DOS.Regex"]
  defp anchored(re) do
    cond do
      byte_size(re) > 1024 ->
        throw({:traceql, "the regex is longer than 1024 bytes"})

      re =~ ~r/\(\?[=!<]|\\[1-9]/ ->
        throw({:traceql, "unsupported regex: lookaround and backreferences are not RE2"})

      match?({:error, _}, Regex.compile(re)) ->
        throw({:traceql, "invalid regex #{inspect(re)}"})

      true ->
        "^(?:" <> re <> ")$"
    end
  end

  defp param(st, type, v) do
    name = "p#{st.n}"
    {"{#{name}:#{type}}", %{st | params: Map.put(st.params, name, v), n: st.n + 1}}
  end

  @doc "The SQL of a field over the spans alias `sp` (and the rollup alias `t` for trace-level intrinsics)."
  @spec field_sql(term()) :: String.t()
  def field_sql({:intrinsic, :name}), do: "sp.name"
  def field_sql({:intrinsic, :service}), do: "sp.service_name"
  def field_sql({:intrinsic, :status}), do: "sp.status_code"
  def field_sql({:intrinsic, :status_message}), do: "sp.status_message"
  def field_sql({:intrinsic, :kind}), do: "sp.kind"
  def field_sql({:intrinsic, :duration}), do: "sp.duration_ns"
  def field_sql({:intrinsic, :span_id}), do: "sp.span_id"
  def field_sql({:intrinsic, :parent_id}), do: "sp.parent_span_id"
  def field_sql({:intrinsic, :trace_id}), do: "sp.trace_id"
  def field_sql({:intrinsic, :root_name}), do: "t.root_name"
  def field_sql({:intrinsic, :root_service}), do: "t.root_service"
  def field_sql({:intrinsic, :trace_duration}), do: "((t.e - t.s) * 1000000)"

  def field_sql({:attr, :span, k}), do: Ket.Analytics.dialect().json_scalar("sp.attrs", k)

  def field_sql({:attr, :resource, k}),
    do: Ket.Analytics.dialect().json_scalar("sp.resource_attrs", k)

  def field_sql({:attr, :any, k}) do
    d = Ket.Analytics.dialect()
    span = d.json_scalar("sp.attrs", k)
    d.if_("#{span} != ''", span, d.json_scalar("sp.resource_attrs", k))
  end

  @doc "A field as TraceQL writes it (`span.http.method`, `duration`), for labels and errors."
  @spec field_name(term()) :: String.t()
  def field_name({:intrinsic, :service}), do: "resource.service.name"
  def field_name({:intrinsic, :status_message}), do: "statusMessage"
  def field_name({:intrinsic, :root_name}), do: "rootName"
  def field_name({:intrinsic, :root_service}), do: "rootServiceName"
  def field_name({:intrinsic, :trace_duration}), do: "traceDuration"
  def field_name({:intrinsic, :span_id}), do: "span:id"
  def field_name({:intrinsic, :parent_id}), do: "span:parentID"
  def field_name({:intrinsic, :trace_id}), do: "trace:id"
  def field_name({:intrinsic, i}), do: to_string(i)
  def field_name({:attr, :any, k}), do: "." <> k
  def field_name({:attr, scope, k}), do: "#{scope}.#{k}"

  # a field as text (status and kind as their numbers; `Ket.Obs.TraceQL.Eval` names them)
  defp text_sql({:intrinsic, i} = f) when i in @numeric, do: "toString(#{field_sql(f)})"
  defp text_sql(f), do: field_sql(f)

  # ---- statements ----

  @doc """
  One statement (`%{sql, params, settings}`) for `{env_uuid, database}`:

    * `:candidates`, `{plan, window, limit}`: `[trace_id, start_ms]` rows, newest first
    * `:spans`, `{plan, window, trace_ids, max_rows}`: `[trace_id, span_id, parent_span_id, name, service, start_ns,
      duration_ns, status, kind, f0…, v0…]` rows
    * `:summaries`, `{window, trace_ids}`: `[trace_id, start_ms, end_ms, root_service, root_name, span_count]`
    * `:metrics`, `{plan, window, step_ms, max_rows}`: `[bucket_ms, g0…, (h), value]`
    * `:tags`, `{scope, window}` (`:span` or `:resource`): `[key]`
    * `:tag_values`, `{field, plan | nil, window}`: `[value]`

  `window` is `%{from, to}` (DateTime).
  """
  @spec statement(atom(), {String.t(), String.t()}, tuple()) :: map()
  def statement(:candidates, {env, db}, {plan, window, limit}) do
    nec = nec_sql(necessary(plan.query.expr), plan)

    sql = """
    SELECT sp.trace_id AS trace_id, toUnixTimestamp64Milli(min(sp.ts)) AS st
    FROM #{from(db, plan)}
    WHERE #{where(plan, prefilter(plan))}
    GROUP BY sp.trace_id#{if nec == "true", do: "", else: "\nHAVING " <> nec}
    ORDER BY st DESC, trace_id DESC LIMIT {limit:UInt32}
    """

    stmt(sql, plan.params, env, window, %{"limit" => limit})
  end

  def statement(:spans, {env, db}, {plan, window, tids, max}) do
    flags = plan.conds |> Enum.with_index() |> Enum.map(fn {c, i} -> ", (#{c}) AS f#{i}" end)

    values =
      plan.fields |> Enum.with_index() |> Enum.map(fn {f, i} -> ", #{text_sql(f)} AS v#{i}" end)

    # without structure only the matching spans and the roots are needed
    only =
      if plan.tree or "true" in plan.conds,
        do: [],
        else: ["(#{Enum.join(plan.conds ++ ["sp.parent_span_id = ''"], " OR ")})"]

    sql = """
    SELECT sp.trace_id, sp.span_id, sp.parent_span_id, sp.name, sp.service_name, toString(sp.start_ns),
           toString(sp.duration_ns), sp.status_code, sp.kind#{flags}#{values}
    FROM #{from(db, plan)}
    WHERE #{where(plan, ["sp.trace_id IN {traces:Array(String)}" | only])}
    ORDER BY sp.trace_id, sp.start_ns, sp.span_id LIMIT {rows:UInt32}
    """

    stmt(sql, plan.params, env, window, %{"traces" => tids, "rows" => max + 1})
  end

  def statement(:summaries, {env, db}, {window, tids}) do
    sql = """
    SELECT trace_id, s, e, root_service, root_name, spans FROM (
    #{Read.trace_rollup(db, %{}, "trace_id IN {traces:Array(String)}")}
    ) AS t
    """

    stmt(sql, %{}, env, window, %{"traces" => tids})
  end

  def statement(:metrics, {env, db}, {plan, window, step_ms, max}) do
    m = plan.query.metrics
    by = m.by |> Enum.with_index() |> Enum.map(fn {{_, f}, i} -> ", #{text_sql(f)} AS g#{i}" end)
    groups = Enum.map(0..(length(m.by) - 1)//1, &", g#{&1}")

    {hist, hgroup} =
      if m.fun == :histogram_over_time,
        do: {", floor(log2(greatest(#{metric_x(m)}, 1))) AS h", [", h"]},
        else: {"", []}

    filter = if "true" in plan.conds, do: [], else: ["(#{Enum.join(plan.conds, " OR ")})"]

    sql = """
    SELECT intDiv(toUnixTimestamp64Milli(sp.ts) - {from:Int64}, {step:Int64}) * {step:Int64} + {from:Int64} AS b#{by}#{hist},
           #{metric_agg(m)} AS n
    FROM #{from(db, plan)}
    WHERE #{where(plan, filter)}
    GROUP BY b#{groups}#{hgroup}
    ORDER BY b LIMIT {rows:UInt32}
    """

    stmt(sql, plan.params, env, window, %{"step" => step_ms, "rows" => max + 1})
  end

  def statement(:tags, {env, db}, {scope, window}) do
    col = if scope == :resource, do: "resource_attrs", else: "attrs"
    d = Ket.Analytics.dialect()

    sql = """
    SELECT DISTINCT k FROM (
      SELECT #{d.unnest(d.json_keys(col))} AS k FROM #{db}.otel_spans
      WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
        AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND length(#{col}) > 2
    ) AS x
    ORDER BY k LIMIT #{@max_values}
    """

    stmt(sql, %{}, env, window, %{})
  end

  def statement(:tag_values, {env, db}, {field, plan, window}) do
    {plan, filter} =
      case plan do
        nil ->
          {%{trace_level: trace_level?(field), params: %{}}, []}

        p ->
          {%{p | trace_level: p.trace_level or trace_level?(field)},
           ["(#{Enum.join(p.conds, " OR ")})"]}
      end

    sql = """
    SELECT v FROM (
      SELECT DISTINCT #{text_sql(field)} AS v
      FROM #{from(db, plan)}
      WHERE #{where(plan, filter)}
    ) AS x
    WHERE v != ''
    ORDER BY v LIMIT #{@max_values}
    """

    stmt(sql, plan.params, env, window, %{})
  end

  defp metric_x(%{field: {_, f}}), do: numeric_sql(f)
  defp metric_x(%{field: nil}), do: "sp.duration_ns"

  defp numeric_sql({:intrinsic, i} = f) when i in @numeric, do: field_sql(f)
  defp numeric_sql(f), do: "toFloat64OrNull(#{field_sql(f)})"

  defp metric_agg(%{fun: f}) when f in [:rate, :count_over_time, :histogram_over_time],
    do: "count()"

  defp metric_agg(%{fun: :quantile_over_time, quantiles: qs} = m),
    do: Ket.Analytics.dialect().quantiles(metric_x(m), qs, nil, :approx)

  defp metric_agg(%{fun: :min_over_time} = m), do: "min(#{metric_x(m)})"
  defp metric_agg(%{fun: :max_over_time} = m), do: "max(#{metric_x(m)})"
  defp metric_agg(%{fun: :avg_over_time} = m), do: "avg(#{metric_x(m)})"
  defp metric_agg(%{fun: :sum_over_time} = m), do: "sum(#{metric_x(m)})"

  defp from(db, %{trace_level: true}),
    do:
      "#{db}.otel_spans AS sp LEFT JOIN (\n#{Read.trace_rollup(db, %{})}\n) AS t ON t.trace_id = sp.trace_id"

  defp from(db, _plan), do: "#{db}.otel_spans AS sp"

  defp where(_plan, extra) do
    Enum.join(
      [
        "sp.env_id = {env:UUID}",
        "sp.ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
        "sp.ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')" | extra
      ],
      " AND "
    )
  end

  # rows that match no filter count for nothing in `necessary/1`
  defp prefilter(plan) do
    if "true" in plan.conds or plan.conds == [],
      do: [],
      else: ["(#{Enum.join(plan.conds, " OR ")})"]
  end

  # a necessary condition per trace: each filter that must match does so on some span
  defp necessary({:filter, i}), do: {:has, i}
  defp necessary({:and, a, b}), do: both(necessary(a), necessary(b))
  defp necessary({:struct, _op, a, b}), do: both(necessary(a), necessary(b))
  defp necessary({:or, a, b}), do: either(necessary(a), necessary(b))
  defp necessary({:sub, q}), do: necessary(q.expr)

  defp both(a, b), do: {:all, a, b}
  defp either(a, b), do: {:any, a, b}

  defp nec_sql({:has, i}, plan) do
    case Enum.at(plan.conds, i) do
      "true" -> "true"
      c -> "countIf(#{c}) > 0"
    end
  end

  defp nec_sql({:all, a, b}, plan), do: "(#{nec_sql(a, plan)} AND #{nec_sql(b, plan)})"
  defp nec_sql({:any, a, b}, plan), do: "(#{nec_sql(a, plan)} OR #{nec_sql(b, plan)})"

  defp stmt(sql, params, env, window, extra) do
    %{
      sql: sql,
      params:
        params
        |> Map.merge(extra)
        |> Map.merge(%{"env" => env, "from" => ms(window.from), "to" => ms(window.to)}),
      settings: []
    }
  end

  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)
end
