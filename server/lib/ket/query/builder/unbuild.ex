defmodule Ket.Query.Builder.Unbuild do
  @moduledoc """
  KetQL → builder state (15 §7.4, `sql.unbuild`). The query is read with the KetQL lexer and
  `Ket.Query.Builder.Expr`, then mapped clause by clause onto the state: one view in `FROM`, the aggregated
  relations' `LEFT JOIN (…) AS … USING (…)`, filters, the summary (bucket, group keys, measures, `HAVING` on
  measures), sort and limit. The first part with no builder form ends the mapping with a positioned reason
  ("Uses a window function", "Reads from a subquery"); the result is checked with `Ket.Query.Builder.cast/1`.

  Beyond what `build/1` prints it reads the usual neighbours: `GROUP BY` by alias or position, `count(*)`,
  `count(DISTINCT x)`, `uniq`, `median`, `==`/`<>`, implicit aliases, a trailing `;` and comparisons of
  unwrapped properties.
  """
  alias Ket.Query.Builder
  alias Ket.Query.Builder.{Expr, Formula, Refs, Relations}
  alias Ket.Query.KetQL

  @clauses ~w(FROM WHERE GROUP HAVING ORDER LIMIT)
  @aggregates ~w(count countIf uniqExact uniq sum avg min max median)
  @quantiles %{
    "0.5" => "median",
    "0.75" => "p75",
    "0.9" => "p90",
    "0.95" => "p95",
    "0.99" => "p99"
  }
  @bucket_fns %{
    "toStartOfMinute" => "minute",
    "toStartOfHour" => "hour",
    "toStartOfDay" => "day",
    "toStartOfWeek" => "week",
    "toStartOfMonth" => "month",
    "toStartOfYear" => "year"
  }
  @this_fns Map.take(@bucket_fns, ~w(toStartOfDay toStartOfWeek toStartOfMonth toStartOfYear))
  @cmp %{"=" => "eq", "!=" => "neq", ">" => "gt", ">=" => "gte", "<" => "lt", "<=" => "lte"}

  @doc "See `Ket.Query.Builder.unbuild/1`."
  @spec run(term) :: {:ok, map} | {:error, [map]}
  def run(src) when is_binary(src) do
    case Expr.tokens(src) do
      {:ok, toks} -> map(src, toks)
      {:error, msg, p} -> {:error, [reason(src, msg, p)]}
    end
  end

  def run(_), do: {:error, [%{message: "query is text", position: 0, line: 1, column: 1}]}

  defp map(src, toks) do
    toks = drop_semicolon(toks)
    state = src |> statement(toks) |> to_state()

    case Builder.cast(state) do
      {:ok, s} -> {:ok, s}
      {:error, e} -> {:error, [reason(src, e.message, 0)]}
    end
  catch
    {:unfit, msg, p} -> {:error, [reason(src, msg, p)]}
  end

  defp drop_semicolon(toks) do
    case Enum.reverse(toks) do
      [{:op, ";", _, _} | rest] -> Enum.reverse(rest)
      _ -> toks
    end
  end

  defp reason(src, msg, p), do: Map.put(KetQL.location(src, p), :message, msg)

  # ---- statement ----

  defp statement(src, [t | rest]) do
    cond do
      Expr.kw?(t, "SELECT") -> select(src, rest, Expr.pos(t))
      Expr.kw?(t, "WITH") -> Expr.unfit("Uses a WITH clause", Expr.pos(t))
      true -> Expr.unfit("The builder reads one SELECT", Expr.pos(t))
    end
  end

  defp statement(src, []), do: Expr.unfit("query is empty", byte_size(src))

  defp select(src, [t | _] = toks, p) do
    if Expr.kw?(t, "DISTINCT"), do: Expr.unfit("Uses SELECT DISTINCT", Expr.pos(t))
    select_body(src, toks, p)
  end

  defp select(_src, [], p), do: Expr.unfit("expected columns after SELECT", p)

  defp select_body(src, toks, p) do
    {items, rest} = items(toks, [])
    {from, rest} = from(rest, p)
    {joins, rest} = joins(src, rest, [])
    {where, rest} = clause(rest, ["WHERE"], &one/1)
    {group, rest} = clause(rest, ["GROUP", "BY"], &exprs/1)
    {having, rest} = clause(rest, ["HAVING"], &one/1)
    {order, rest} = clause(rest, ["ORDER", "BY"], &order/1)
    {limit, rest} = limit(rest)
    leftover(rest)

    %{
      items: items,
      from: from,
      joins: joins,
      where: where,
      group: group || [],
      having: having,
      order: order || [],
      limit: limit
    }
  end

  defp items(toks, acc) do
    {e, rest} = Expr.parse(toks)
    {alias_name, rest} = alias_of(rest)
    acc = [{e, alias_name} | acc]

    case rest do
      [{:op, ",", _, _} | more] -> items(more, acc)
      _ -> {Enum.reverse(acc), rest}
    end
  end

  defp alias_of([t, {:path, _, _, [{n, _, _}]} = a | rest]) do
    if Expr.kw?(t, "AS"), do: {n, rest}, else: implicit([t, a | rest])
  end

  defp alias_of(toks), do: implicit(toks)

  defp implicit([{:path, _, _, [{n, quoted, _}]} = t | rest]) do
    if quoted or
         Expr.keyword(t) not in (@clauses ++ ~w(AS LEFT INNER RIGHT FULL CROSS JOIN ARRAY UNION)),
       do: {n, rest},
       else: {nil, [t | rest]}
  end

  defp implicit(toks), do: {nil, toks}

  defp from([t | rest], _p) do
    if not Expr.kw?(t, "FROM"), do: Expr.unfit("Uses #{show(t)}", Expr.pos(t))

    case rest do
      [{:path, _, p, [{view, _, _}]} | rest] ->
        no_table_alias(rest)
        {{view, p}, rest}

      [{:path, _, p, _} | _] ->
        Expr.unfit("Reads a qualified table", p)

      [t2 | _] ->
        Expr.unfit("Reads from a subquery or a table function", Expr.pos(t2))

      [] ->
        Expr.unfit("expected a view after FROM", Expr.pos(t))
    end
  end

  defp from([], p), do: Expr.unfit("Reads no view", p)

  defp no_table_alias([t | _]) do
    word = Expr.keyword(t)

    cond do
      word == "AS" ->
        Expr.unfit("Uses a table alias", Expr.pos(t))

      word == "FINAL" ->
        Expr.unfit("Uses FINAL", Expr.pos(t))

      match?({:path, _, _, _}, t) and
          word not in (@clauses ++
                         ~w(LEFT INNER RIGHT FULL CROSS JOIN ARRAY ANY ALL GLOBAL SEMI ANTI ASOF UNION SAMPLE PREWHERE)) ->
        Expr.unfit("Uses a table alias", Expr.pos(t))

      true ->
        :ok
    end
  end

  defp no_table_alias([]), do: :ok

  defp joins(
         src,
         [
           l,
           j,
           {:group, {:op, "(", gp, _}, ch, _},
           as,
           {:path, _, _, [{a, _, _}]},
           u,
           {:group, _, key, _} | rest
         ] = toks,
         acc
       ) do
    if Expr.kw?(l, "LEFT") and Expr.kw?(j, "JOIN") and Expr.kw?(as, "AS") and Expr.kw?(u, "USING") do
      key =
        case key do
          [{:path, _, _, [{k, _, _}]}] -> k
          _ -> Expr.unfit("Joins on more than one key", gp)
        end

      joins(src, rest, [%{sub: statement(src, ch), alias: a, key: key, pos: gp} | acc])
    else
      no_join(toks, acc)
    end
  end

  defp joins(_src, toks, acc), do: no_join(toks, acc)

  defp no_join([t | _] = toks, acc) do
    if Expr.keyword(t) in ~w(LEFT RIGHT INNER FULL CROSS JOIN ARRAY ANY ALL GLOBAL SEMI ANTI ASOF PASTE),
      do: Expr.unfit("Uses a join the builder has no relation for", Expr.pos(t)),
      else: {Enum.reverse(acc), toks}
  end

  defp no_join([], acc), do: {Enum.reverse(acc), []}

  defp clause([t | rest] = toks, [w], fun) do
    if Expr.kw?(t, w), do: fun.(rest), else: {nil, toks}
  end

  defp clause([t, b | rest] = toks, [w, "BY"], fun) do
    if Expr.kw?(t, w) and Expr.kw?(b, "BY"), do: fun.(rest), else: {nil, toks}
  end

  defp clause(toks, _, _), do: {nil, toks}

  defp one(toks), do: Expr.parse(toks)

  defp exprs(toks) do
    {e, rest} = Expr.parse(toks)

    case rest do
      [{:op, ",", _, _} | more] ->
        {es, rest} = exprs(more)
        {[e | es], rest}

      _ ->
        {[e], rest}
    end
  end

  defp order(toks) do
    {e, rest} = Expr.parse(toks)

    {dir, rest} = direction(rest)

    case rest do
      [{:op, ",", _, _} | more] ->
        {os, rest} = order(more)
        {[{e, dir} | os], rest}

      [t | _] ->
        if Expr.kw?(t, "NULLS") or Expr.kw?(t, "WITH"),
          do: Expr.unfit("Uses #{show(t)} in ORDER BY", Expr.pos(t)),
          else: {[{e, dir}], rest}

      [] ->
        {[{e, dir}], rest}
    end
  end

  defp direction([t | more] = rest) do
    case Expr.keyword(t) do
      "ASC" -> {"asc", more}
      "DESC" -> {"desc", more}
      _ -> {"asc", rest}
    end
  end

  defp direction([]), do: {"asc", []}

  defp limit([t, {:number, n, p, _} | rest] = toks) do
    if Expr.kw?(t, "LIMIT") do
      case Integer.parse(n) do
        {i, ""} when i in 1..10_000 -> {i, rest}
        _ -> Expr.unfit("LIMIT is 1 to 10000 in the builder", p)
      end
    else
      {nil, toks}
    end
  end

  defp limit([t | _] = toks) do
    if Expr.kw?(t, "LIMIT"),
      do: Expr.unfit("Uses a LIMIT the builder cannot read", Expr.pos(t)),
      else: {nil, toks}
  end

  defp limit([]), do: {nil, []}

  defp leftover([]), do: :ok
  defp leftover([t | _]), do: Expr.unfit("Uses #{show(t)}", Expr.pos(t))

  defp show(t) do
    case t do
      {:path, _, _, parts} -> parts |> Enum.map_join(".", &elem(&1, 0)) |> String.upcase()
      {:group, {:op, o, _, _}, _, _} -> o
      {:op, o, _, _} -> o
      {_, text, _, _} when is_binary(text) -> text
      _ -> "this"
    end
  end

  # ---- state ----

  defp to_state(st) do
    {source, sp} = st.from

    if source not in KetQL.views(),
      do: Expr.unfit("Reads #{source}, which is not a view the builder offers", sp)

    {joins, aggs} = Enum.map_reduce(st.joins, %{}, &join_state(&1, &2, source))
    ctx = %{source: source, aggs: aggs}
    summarized? = st.group != [] or Enum.any?(st.items, fn {e, _} -> aggregate?(e) end)
    {columns, summarize, outputs} = if summarized?, do: summary(st, ctx), else: raw(st, ctx)

    sugar = sugar_joins(st, source)

    %{
      "source" => source,
      "joins" => sugar ++ joins,
      "columns" => columns,
      "filters" => st.where && group_of(st.where, ctx),
      "summarize" => summarize && having(summarize, st.having, outputs, ctx),
      "sort" => Enum.map(st.order, &sort_of(&1, summarize, outputs, ctx)),
      "limit" => st.limit
    }
    |> having_only_with_summary(st)
  end

  defp having_only_with_summary(state, %{having: nil}), do: state

  defp having_only_with_summary(%{"summarize" => nil}, st),
    do: Expr.unfit("Uses HAVING without a summary", Expr.pos(st.having))

  defp having_only_with_summary(state, _), do: state

  # the sugar relations the query reads (they print nothing; the state lists them for the UI)
  defp sugar_joins(st, source) do
    nodes = st |> Map.drop([:joins]) |> nodes()
    paths = for {:col, _, names} <- nodes, do: names
    cohort? = Enum.any?(nodes, &match?({:call, _, "inCohort", _}, &1))
    types = for ["groups", t, "properties" | _] <- paths, uniq: true, do: t

    used = %{
      "user" => cohort? or Enum.any?(paths, &match?([u, _ | _] when u in ["user", "person"], &1)),
      "session" => Enum.any?(paths, &match?(["session", _], &1))
    }

    Enum.flat_map(Relations.list(source), fn
      %{kind: "sugar", name: "group"} = r -> Enum.map(types, &%{"relation" => r.id, "type" => &1})
      %{kind: "sugar"} = r -> if used[r.name], do: [%{"relation" => r.id}], else: []
      _ -> []
    end)
  end

  # every AST node of a parsed statement
  defp nodes(x) when is_tuple(x) and tuple_size(x) > 0 and is_atom(elem(x, 0)),
    do: [x | x |> Tuple.to_list() |> tl() |> nodes()]

  defp nodes(x) when is_tuple(x), do: x |> Tuple.to_list() |> nodes()
  defp nodes(x) when is_list(x), do: Enum.flat_map(x, &nodes/1)
  defp nodes(x) when is_map(x), do: x |> Map.values() |> nodes()
  defp nodes(_), do: []

  defp join_state(%{sub: sub, alias: a, key: key, pos: p}, aggs, source) do
    {view, _} = sub.from

    rel =
      Relations.find_aggregated(source, view, key) ||
        Expr.unfit("Joins #{view} by #{key}, which is not a builder relation of #{source}", p)

    sub_ctx = %{source: view, aggs: %{}}

    case sub.items do
      [{{:col, _, [^key]}, al} | measures] when al in [nil, key] and measures != [] ->
        plain_sub!(sub, key, p)

        ms = Enum.map(measures, fn {e, al} -> {measure_of(nullable(e), sub_ctx), al} end)
        {ms, names} = named(Enum.map(ms, fn {m, al} -> {{:measure, m}, al} end), sub_ctx)
        within = sub.where && within_of(sub.where, p)
        as = if a == "their_" <> rel.name, do: nil, else: a

        join = %{
          "relation" => rel.id,
          "as" => as,
          "measures" => Enum.map(ms, &elem(&1, 1)),
          "within" => within
        }

        {join, Map.put(aggs, a, names)}

      _ ->
        Expr.unfit("The joined subquery is not one key and its measures", p)
    end
  end

  defp plain_sub!(sub, key, p) do
    if Enum.map(sub.group, &Expr.print/1) != [Expr.print({:col, 0, [key]})],
      do: Expr.unfit("The joined subquery groups by something other than #{key}", p)

    if sub.having || sub.order != [] || sub.limit || sub.joins != [],
      do: Expr.unfit("The joined subquery has clauses the builder cannot read", p)
  end

  defp nullable({:call, _, "toNullable", [e]}), do: e
  defp nullable(e), do: e

  defp within_of(
         {:bin, _, ">=", {:col, _, ["timestamp"]},
          {:bin, _, "-", {:call, _, now, []}, {:interval, _, n, u}}},
         _p
       )
       when now in ["now64", "now"],
       do: %{"n" => String.to_integer(n), "unit" => String.downcase(u)}

  defp within_of(e, _p),
    do:
      Expr.unfit(
        "The joined subquery filters on something other than its last N units",
        Expr.pos(e)
      )

  # ---- summary ----

  defp summary(st, ctx) do
    keys = Enum.map(st.group, &group_key(&1, st.items))

    slots =
      st.items
      |> Enum.with_index()
      |> Enum.map(fn {{e, al}, i} -> slot(e, al, i, keys, ctx) end)

    for {k, i} <- keys,
        i not in Enum.map(slots, &elem(&1, 3)),
        do: Expr.unfit("Groups by an expression it does not select", Expr.pos(k))

    {buckets, rest} = Enum.split_with(slots, &match?({:bucket, _, _, _}, &1))

    with [_, {_, b, _, _} | _] <- buckets,
         do: Expr.unfit("Uses a second time bucket", Expr.pos(b.ast))

    groups = Enum.filter(rest, &match?({:group, _, _, _}, &1))
    measures = Enum.filter(rest, &match?({:measure, _, _, _}, &1))
    formulas = for {:group, %{"formula" => f}, al, _} <- groups, do: %{"formula" => f, "as" => al}

    ordered =
      Enum.map(buckets, fn {_, b, al, _} -> {{:bucket, b}, al} end) ++
        Enum.map(groups, fn {_, g, al, _} -> {{:group, group_item(g, al)}, al} end) ++
        Enum.map(measures, fn {_, m, al, _} -> {{:measure, m}, al} end)

    {named, _} = named(ordered, ctx)
    {bucket, group_by, ms} = split_named(named)
    summarize = %{"measures" => ms, "group_by" => group_by, "bucket" => bucket}
    outputs = Enum.zip(Enum.map(named, &elem(&1, 0)), Enum.map(ordered, &elem(&1, 1)))
    {formulas, summarize, {:summary, named, outputs}}
  end

  # a GROUP BY key: the select item it names (alias, 1-based position or the same expression)
  defp group_key({:num, p, n} = k, items) do
    case Integer.parse(n) do
      {i, ""} when i >= 1 and i <= length(items) -> {k, i - 1}
      _ -> Expr.unfit("GROUP BY position #{n} is not a column", p)
    end
  end

  defp group_key(k, items) do
    text = Expr.print(k)

    idx =
      Enum.find_index(items, fn {e, al} ->
        Expr.print(e) == text or (match?({:col, _, [_]}, k) and al == hd(elem(k, 2)))
      end)

    {k, idx || -1}
  end

  defp slot(e, al, i, keys, ctx) do
    grouped? = Enum.any?(keys, &(elem(&1, 1) == i))

    cond do
      aggregate?(e) ->
        {:measure, measure_of(e, ctx), al, i}

      not grouped? ->
        Expr.unfit("#{Expr.print(e)} is neither grouped nor summarized", Expr.pos(e))

      bucket = bucket_of(e, ctx) ->
        {:bucket, Map.put(bucket, :ast, e), al, i}

      true ->
        {:group, key_of(e, al, ctx), al, i}
    end
  end

  defp key_of(e, al, ctx) do
    with {names, _} <- Refs.unwrap(e),
         r when r != nil <- Refs.from_path(names, ctx) do
      %{"ref" => Refs.to_string(r, ctx)}
    else
      _ ->
        if al == nil, do: Expr.unfit("Name the grouped expression with AS", Expr.pos(e))
        %{"formula" => Expr.print(Formula.from_ketql(e, ctx.source))}
    end
  end

  defp group_item(%{"formula" => _}, al), do: %{"ref" => al}
  defp group_item(g, _al), do: g

  # {[{slot, item with "as"}], names}: `as` only where the name is not the default
  defp named(ordered, ctx) do
    {items, {_, names}} =
      Enum.map_reduce(ordered, {MapSet.new(), []}, fn {{kind, item}, al}, {taken, names} ->
        item = Map.drop(item, [:ast])
        default = Builder.unique(Builder.base({kind, item}, ctx), taken)
        name = al || default
        item = if name == default, do: item, else: Map.put(item, "as", name)
        {{kind, item}, {MapSet.put(taken, name), names ++ [name]}}
      end)

    {items, names}
  end

  defp split_named(named) do
    bucket = for {:bucket, b} <- named, do: b
    group_by = for {:group, g} <- named, do: g
    ms = for {:measure, m} <- named, do: m
    {List.first(bucket), group_by, ms}
  end

  defp raw(st, ctx) do
    columns =
      case st.items do
        [{{:star, _}, nil}] ->
          []

        items ->
          Enum.map(items, fn
            {{:star, p}, _} -> Expr.unfit("Uses * next to other columns", p)
            {e, al} -> column_of(e, al, ctx)
          end)
      end

    outputs = for %{"as" => n} <- columns, do: n
    {columns, nil, {:raw, outputs}}
  end

  defp column_of(e, al, ctx) do
    with {names, _} <- Refs.unwrap(e), r when r != nil <- Refs.from_path(names, ctx) do
      if al,
        do: %{"ref" => Refs.to_string(r, ctx), "as" => al},
        else: %{"ref" => Refs.to_string(r, ctx)}
    else
      _ ->
        if al == nil, do: Expr.unfit("Name the expression with AS", Expr.pos(e))
        %{"formula" => Expr.print(Formula.from_ketql(e, ctx.source)), "as" => al}
    end
  end

  # ---- measures and buckets ----

  defp aggregate?({:call, _, f, _}), do: f in @aggregates
  defp aggregate?({:pcall, _, "quantile", _, _}), do: true
  defp aggregate?(_), do: false

  defp measure_of({:call, _, "count", []}, _ctx), do: %{"fn" => "count"}
  defp measure_of({:call, _, "count", [{:star, _}]}, _ctx), do: %{"fn" => "count"}

  defp measure_of({:call, _, "countIf", [c]}, ctx),
    do: %{"fn" => "count_if", "where" => group_of(c, ctx)}

  defp measure_of({:call, _, f, [e]}, ctx) when f in ["uniqExact", "uniq"],
    do: %{"fn" => "uniq", "ref" => ref_of(e, ctx)}

  defp measure_of({:call, _, f, [e]}, ctx) when f in ["sum", "avg", "min", "max", "median"],
    do: %{"fn" => f, "ref" => ref_of(e, ctx)}

  defp measure_of({:pcall, p, "quantile", [{:num, _, q}], [e]}, ctx) do
    case @quantiles[q] do
      nil ->
        Expr.unfit("Uses quantile #{q}; the builder has the median, p75, p90, p95 and p99", p)

      f ->
        %{"fn" => f, "ref" => ref_of(e, ctx)}
    end
  end

  defp measure_of(e, _ctx),
    do: Expr.unfit("Uses #{Expr.print(e)}, which is not a builder measure", Expr.pos(e))

  defp bucket_of({:call, _, f, [e | extra]}, ctx) when is_map_key(@bucket_fns, f) do
    unit = @bucket_fns[f]

    with {names, :plain} <- Refs.unwrap(e),
         r when elem(r, 0) in [:col, :agg, :session] <- Refs.from_path(names, ctx),
         {:ok, tz} <- bucket_extra(unit, extra) do
      Map.reject(%{"ref" => Refs.to_string(r, ctx), "unit" => unit, "tz" => tz}, fn {_, v} ->
        is_nil(v)
      end)
    else
      _ -> nil
    end
  end

  defp bucket_of(_, _), do: nil

  defp bucket_extra("minute", []), do: {:ok, nil}
  defp bucket_extra("week", [{:num, _, "1"} | tz]), do: tz_of(tz)
  defp bucket_extra(u, tz) when u not in ["minute", "week"], do: tz_of(tz)
  defp bucket_extra(_, _), do: :error

  defp tz_of([]), do: {:ok, nil}
  defp tz_of([{:str, _, tz}]), do: {:ok, tz}
  defp tz_of(_), do: :error

  defp ref_of(e, ctx) do
    case Refs.unwrap(e) do
      {names, _} ->
        case Refs.from_path(names, ctx) do
          nil -> Expr.unfit("unknown column #{Enum.join(names, ".")}", Expr.pos(e))
          r -> Refs.to_string(r, ctx)
        end

      nil ->
        Expr.unfit("#{Expr.print(e)} is not a column", Expr.pos(e))
    end
  end

  # ---- filters ----

  defp group_of({:bin, _, "AND", _, _} = e, ctx),
    do: %{"all" => e |> flatten("AND") |> Enum.map(&item_of(&1, ctx))}

  defp group_of({:bin, _, "OR", _, _} = e, ctx),
    do: %{"any" => e |> flatten("OR") |> Enum.map(&item_of(&1, ctx))}

  defp group_of(e, ctx), do: %{"all" => [cond_of(e, ctx)]}

  defp item_of({:bin, _, op, _, _} = e, ctx) when op in ["AND", "OR"], do: group_of(e, ctx)
  defp item_of(e, ctx), do: cond_of(e, ctx)

  defp flatten({:bin, _, op, l, r}, op), do: flatten(l, op) ++ flatten(r, op)
  defp flatten(e, _op), do: [e]

  defp cond_of({:var, _, "filters"}, _ctx), do: %{"op" => "dashboard_filters"}

  defp cond_of({:call, _, "inCohort", [{:str, _, v}]}, _ctx),
    do: %{"ref" => "user", "op" => "in_cohort", "value" => v}

  defp cond_of({:not, _, {:call, _, "inCohort", [{:str, _, v}]}}, _ctx),
    do: %{"ref" => "user", "op" => "not_in_cohort", "value" => v}

  defp cond_of({:between, _, e, {:var, _, "date_from"}, {:var, _, "date_to"}}, ctx),
    do: %{"ref" => ref_of(e, ctx), "op" => "in_range"}

  defp cond_of({:between, _, e, a, b}, ctx),
    do: %{"ref" => ref_of(e, ctx), "op" => "between", "value" => [lit(a), lit(b)]}

  defp cond_of({:in, _, e, items, neg}, ctx),
    do: %{
      "ref" => ref_of(e, ctx),
      "op" => if(neg, do: "nin", else: "in"),
      "value" => Enum.map(items, &lit/1)
    }

  defp cond_of({:null?, _, e, neg}, ctx),
    do: %{"ref" => ref_of(e, ctx), "op" => if(neg, do: "is_set", else: "is_not_set")}

  defp cond_of({:call, _, f, [e, {:str, _, v}]}, ctx)
       when f in ["startsWith", "endsWith", "match"],
       do: %{
         "ref" => ref_of(e, ctx),
         "op" =>
           %{"startsWith" => "starts_with", "endsWith" => "ends_with", "match" => "regex"}[f],
         "value" => v
       }

  defp cond_of({:call, _, "has", [e, v]}, ctx),
    do: %{"ref" => ref_of(e, ctx), "op" => "has", "value" => lit(v)}

  defp cond_of({:call, _, "hasAny", [e, {:array, _, vs}]}, ctx),
    do: %{"ref" => ref_of(e, ctx), "op" => "has_any", "value" => Enum.map(vs, &lit/1)}

  defp cond_of(
         {:bin, _, op, {:call, _, "positionCaseInsensitiveUTF8", [e, {:str, _, v}]},
          {:num, _, "0"}},
         ctx
       )
       when op in [">", "="],
       do: %{
         "ref" => ref_of(e, ctx),
         "op" => if(op == ">", do: "contains", else: "not_contains"),
         "value" => v
       }

  defp cond_of({:bin, _, ">=", e, {:bin, _, "-", {:call, _, now, []}, {:interval, _, n, u}}}, ctx)
       when now in ["now64", "now"],
       do: %{
         "ref" => ref_of(e, ctx),
         "op" => "in_last",
         "value" => %{"n" => String.to_integer(n), "unit" => String.downcase(u)}
       }

  defp cond_of(
         {:bin, p, "=", {:call, _, f, [e | extra]},
          {:call, _, f, [{:call, _, "now64", []} | extra2]}},
         ctx
       )
       when is_map_key(@this_fns, f) do
    unit = @this_fns[f]
    tz_args = if unit == "week", do: week_tz(extra, p), else: extra

    if Enum.map(extra, &Expr.print/1) != Enum.map(extra2, &Expr.print/1),
      do: Expr.unfit("Compares two different periods", p)

    with_tz(%{"ref" => ref_of(e, ctx), "op" => "this", "value" => unit}, tz_args, p)
  end

  defp cond_of({:bin, p, "=", {:call, _, "toDate", [e | tz]}, {:str, _, d}}, ctx),
    do: with_tz(%{"ref" => ref_of(e, ctx), "op" => "on", "value" => d}, tz, p)

  defp cond_of({:bin, _, "=", {:call, _, "toUInt8", [e]}, {:num, _, b}}, ctx)
       when b in ["0", "1"],
       do: %{"ref" => ref_of(e, ctx), "op" => if(b == "1", do: "is_true", else: "is_false")}

  defp cond_of({:bin, _, "=", e, {:bool, _, b}}, ctx),
    do: %{"ref" => ref_of(e, ctx), "op" => if(b, do: "is_true", else: "is_false")}

  defp cond_of({:bin, p, op, e, v}, ctx) when is_map_key(@cmp, op) do
    value = lit(v)

    op =
      cond do
        is_number(value) or op in ["=", "!="] -> @cmp[op]
        op == "<" -> "before"
        op == ">" -> "after"
        true -> Expr.unfit("Compares text with #{op}", p)
      end

    %{"ref" => ref_of(e, ctx), "op" => op, "value" => value}
  end

  defp cond_of(e, _ctx), do: Expr.unfit("#{Expr.print(e)} has no builder form", Expr.pos(e))

  defp week_tz([{:num, _, "1"} | tz], _p), do: tz
  defp week_tz(_, p), do: Expr.unfit("Uses a week mode other than Monday weeks", p)

  defp with_tz(c, [], _p), do: c
  defp with_tz(c, [{:str, _, tz}], _p), do: Map.put(c, "tz", tz)
  defp with_tz(_c, _args, p), do: Expr.unfit("Uses a time zone the builder cannot read", p)

  defp lit(e) do
    case Expr.literal(e) do
      {:ok, v} -> v
      :error -> Expr.unfit("#{Expr.print(e)} is not a value", Expr.pos(e))
    end
  end

  # ---- having and sort ----

  defp having(summarize, nil, _outputs, _ctx), do: summarize

  defp having(summarize, ast, {:summary, named, _}, ctx) do
    measures =
      for {{:measure, m}, n} <- Enum.zip(Enum.map(named, & &1), names(named, ctx)), do: {m, n}

    hs = ast |> flatten("AND") |> Enum.map(&having_of(&1, measures, ctx))
    Map.put(summarize, "having", hs)
  end

  defp names(named, ctx) do
    {names, _} =
      Enum.map_reduce(named, MapSet.new(), fn {kind, item}, taken ->
        n = item["as"] || Builder.unique(Builder.base({kind, item}, ctx), taken)
        {n, MapSet.put(taken, n)}
      end)

    names
  end

  defp having_of({:between, _, lhs, a, b}, measures, ctx),
    do: %{
      "ref" => measure_name(lhs, measures, ctx),
      "op" => "between",
      "value" => [lit(a), lit(b)]
    }

  defp having_of({:bin, _, op, lhs, v}, measures, ctx) when is_map_key(@cmp, op),
    do: %{"ref" => measure_name(lhs, measures, ctx), "op" => @cmp[op], "value" => lit(v)}

  defp having_of(e, _measures, _ctx),
    do: Expr.unfit("HAVING holds something other than a measure comparison", Expr.pos(e))

  defp measure_name({:col, _, [n]} = e, measures, _ctx) do
    if Enum.any?(measures, &(elem(&1, 1) == n)),
      do: n,
      else: Expr.unfit("#{n} is not a measure", Expr.pos(e))
  end

  defp measure_name(e, measures, ctx) do
    if not aggregate?(e),
      do: Expr.unfit("HAVING compares something other than a measure", Expr.pos(e))

    m = measure_of(e, ctx)

    case Enum.find(measures, fn {mm, _} -> Map.delete(mm, "as") == m end) do
      {_, n} -> n
      nil -> Expr.unfit("HAVING uses a measure the query does not select", Expr.pos(e))
    end
  end

  defp sort_of({e, dir}, summarize, outputs, ctx) do
    out_names = output_names(outputs, ctx)

    ref =
      case e do
        {:col, _, [n]} when is_binary(n) ->
          if n in out_names, do: n, else: ref_of(e, ctx)

        _ ->
          if summarize && aggregate?(e),
            do: sort_measure(e, outputs, ctx),
            else: ref_of(e, ctx)
      end

    %{"ref" => ref, "dir" => dir}
  end

  defp output_names({:raw, names}, _ctx), do: names
  defp output_names({:summary, named, _}, ctx), do: names(named, ctx)

  defp sort_measure(e, {:summary, named, _} = outputs, ctx) do
    measures = for {{:measure, m}, n} <- Enum.zip(named, output_names(outputs, ctx)), do: {m, n}
    measure_name(e, measures, ctx)
  end
end
