defmodule Ket.Analytics.Doris.Compat do
  @moduledoc """
  Ket's statements in Doris SQL (11 §3.4, §4.3; as built #197). The query compilers write ClickHouse SQL and call
  `Ket.Analytics.Dialect` for the constructs whose shape differs (`fill/6`, `array_join/2`, `sample/2`, `final/1`,
  `merge/2`, the funnel fold); `rewrite/1` turns the rest of a statement into Doris SQL right before it runs, and the
  Doris goldens (`test/support/golden/doris`) pin its output. The DuckDB backend does the same with schema macros
  (#194); Doris has no SQL-bodied functions that take any type, so here the rewrite is Ket-side.

  What it rewrites, on the text with string literals, quoted identifiers, comments and `{name:Type}` placeholders
  masked (their text never changes):

    * ClickHouse functions to Doris ones (`@moduledoc` of `fun/3` below lists the families): conversions, time
      (instants stay UTC `DATETIME`s; a `tz` argument is applied by `convert_tz` around the calendar step, like
      ClickHouse's `DateTime('tz')`), `-If`/`-State`/`-Merge` aggregates (`if(c, x, NULL)`, Doris `_state`/`_merge`
      combinators), parametric aggregates (`quantilesIf(0.5)(x, c)`), arrays and lambdas, tuples (`struct`,
      `struct_element` for `t.1`), bitmaps, JSON sub-columns `properties.k` (VARIANT `properties['k']`);
    * scalar `WITH expr AS name` (inlined: Doris `WITH` takes subqueries only), `LIMIT n BY k` (a `row_number()`
      window), `arrayJoin(…)` in a select list and inline `ARRAY JOIN` (`LATERAL VIEW explode`), `FINAL` (the
      dialect's `final/1`), `ANY`/`SEMI`/`ANTI` join strictness, `GLOBAL IN`, trailing `SETTINGS`/`FORMAT`;
    * an alias for every derived table (Doris requires one).

  `unsupported/1` names the ClickHouse functions a rewritten statement still holds (camel-case names Doris does
  not have, e.g. `arrayFold`); the Doris backend refuses such a statement with `capability_missing` instead of
  sending it. A raw `doris` editor query is never rewritten.

  shortcut: `length(x)` becomes `size(x)` (every compiler use is an array); a KetQL query calling `length` on a
  string gets the array function. Upgrade to a typed rewrite when KetQL keeps column types.
  """

  alias Ket.Analytics.Dialect.Doris, as: D

  @parametric Map.new(
                ~w(quantile quantiles quantileExact quantilesExact quantileIf quantilesIf quantileTDigest
                   quantileIfState quantileIfMerge quantileState quantileMerge quantilesState quantilesMerge
                   quantilesStateIf quantilesIfState groupArray groupUniqArray groupArraySorted windowFunnel topK),
                &{&1, true}
              )
  @zone "__ket_tz"
  # a zone/2 marker (recursive balanced group), with a calendar step after it
  @zoned ~r/__ket_tz(\((?:[^()]++|(?1))*\))(?:\s*([+-])\s*INTERVAL\s+(\d+|\x01\d+\x02)\s+(DAY|WEEK|MONTH|QUARTER|YEAR)S?\b)?/i
  @calendar_steps ~w(addDays addWeeks addMonths addYears subtractDays subtractWeeks subtractMonths subtractYears)
  @lits :ket_doris_compat_lits
  @seq :ket_doris_compat_seq
  @mask ~r/'(?:[^'\\]|\\.|'')*'|`(?:[^`\\]|\\.|``)*`|"(?:[^"\\]|\\.|"")*"|--[^\n]*|\/\*.*?\*\/|\{\w+:[^{}]+\}/s
  @token ~r/\x01(\d+)\x02/
  @soft_deleted ~w(user_id_overrides user_properties group_properties cohort_members)
  @clause ~w(WHERE PREWHERE GROUP HAVING ORDER LIMIT UNION SETTINGS FORMAT LEFT RIGHT INNER FULL CROSS JOIN ON
             USING ARRAY LATERAL WINDOW QUALIFY SAMPLE FINAL GLOBAL ANY ALL SEMI ANTI ASOF INTO OFFSET AS)

  @doc "The statement in Doris SQL."
  @spec rewrite(iodata) :: String.t()
  def rewrite(sql) do
    {masked, lits} = mask(IO.iodata_to_binary(sql))
    Process.put(@lits, lits)
    Process.put(@seq, 0)

    try do
      masked |> level() |> zones() |> unmask()
    after
      Process.delete(@lits)
      Process.delete(@seq)
    end
  end

  @doc """
  Only the derived-table aliases Doris requires, at the top level of `sql`: a raw `doris` editor query nested in
  Ket's `SELECT * FROM (…) LIMIT n` wrapper keeps its own text.
  """
  @spec top_aliases(iodata) :: String.t()
  def top_aliases(sql) do
    {masked, lits} = mask(IO.iodata_to_binary(sql))
    Process.put(@lits, lits)
    Process.put(@seq, 0)

    try do
      masked |> derived_aliases() |> unmask()
    after
      Process.delete(@lits)
      Process.delete(@seq)
    end
  end

  @doc "ClickHouse function names a rewritten statement still calls (none means Doris can run it)."
  @spec unsupported(String.t()) :: [String.t()]
  def unsupported(sql) do
    {masked, _} = mask(sql)

    # ket_canon: the ClickHouse canonical-id function, Doris has no stand-in yet (#198)
    ~r/(?<![\w.])([a-z]+[A-Z][A-Za-z0-9]*|ket_canon)\s*\(/
    |> Regex.scan(masked, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  # ---- masking ----

  defp mask(sql) do
    {parts, {lits, _}} =
      @mask
      |> Regex.split(sql, include_captures: true)
      |> Enum.with_index()
      |> Enum.map_reduce({%{}, 0}, fn
        {part, i}, {m, n} when rem(i, 2) == 1 -> {tok(n), {Map.put(m, n, part), n + 1}}
        {part, _}, acc -> {part, acc}
      end)

    {IO.iodata_to_binary(parts), lits}
  end

  defp tok(n), do: "\x01#{n}\x02"

  defp unmask(text) do
    lits = Process.get(@lits)
    Regex.replace(@token, text, fn _, i -> Map.fetch!(lits, String.to_integer(i)) end)
  end

  # a new masked literal (generated text with commas or parentheses must not be split again)
  defp lit(text) do
    lits = Process.get(@lits)
    n = map_size(lits)
    Process.put(@lits, Map.put(lits, n, text))
    tok(n)
  end

  defp lit_text(arg) do
    case Regex.run(~r/\A\s*\x01(\d+)\x02\s*\z/, arg) do
      [_, i] -> Map.fetch!(Process.get(@lits), String.to_integer(i))
      _ -> nil
    end
  end

  defp str_value(arg) do
    case lit_text(arg) do
      "'" <> _ = s -> s |> String.slice(1..-2//1) |> String.replace("''", "'")
      _ -> nil
    end
  end

  defp seq(prefix) do
    n = Process.get(@seq) + 1
    Process.put(@seq, n)
    "#{prefix}#{n}"
  end

  # ---- one parenthesized level (or the whole statement) ----

  defp level(text) do
    text
    |> inline_scalars()
    |> children()
    |> scope()
    |> exprs()
  end

  # rewrites the inside of every top-level group
  defp children(text) do
    text
    |> items()
    |> Enum.map(fn
      {o, inner, c} -> [o, level(inner), c]
      t -> t
    end)
    |> IO.iodata_to_binary()
  end

  @doc false
  # text split into depth-0 text and `{open, inner, close}` groups, always alternating (text may be "")
  def items(text), do: items(text, 0, 0, [], [])

  defp items(text, i, start, stack, acc) when i >= byte_size(text) do
    if stack != [], do: raise(ArgumentError, "unbalanced brackets in SQL")
    Enum.reverse([binary_part(text, start, i - start) | acc])
  end

  defp items(text, i, start, stack, acc) do
    case {:binary.at(text, i), stack} do
      {c, []} when c in ~c"([" ->
        items(text, i + 1, i + 1, [c], [binary_part(text, start, i - start) | acc])

      {c, _} when c in ~c"([" ->
        items(text, i + 1, start, [c | stack], acc)

      {c, [o]} when c in ~c")]" ->
        group = {<<o>>, binary_part(text, start, i - start), <<c>>}
        items(text, i + 1, i + 1, [], [group | acc])

      {c, [_ | up]} when c in ~c")]" ->
        items(text, i + 1, start, up, acc)

      {c, []} when c in ~c")]" ->
        raise ArgumentError, "unbalanced brackets in SQL"

      _ ->
        items(text, i + 1, start, stack, acc)
    end
  end

  # the text with every group's inside blanked (same length), for depth-0 keyword search
  defp flat(text) do
    text
    |> items()
    |> Enum.map(fn
      {o, inner, c} -> [o, :binary.copy(" ", byte_size(inner)), c]
      t -> t
    end)
    |> IO.iodata_to_binary()
  end

  @doc false
  # top-level comma split
  def args(text) do
    flat = flat(text)

    {parts, last} =
      flat
      |> :binary.matches(",")
      |> Enum.reduce({[], 0}, fn {p, _}, {acc, s} ->
        {[binary_part(text, s, p - s) | acc], p + 1}
      end)

    Enum.reverse([binary_part(text, last, byte_size(text) - last) | parts])
    |> Enum.map(&String.trim/1)
    |> then(&if(&1 == [""], do: [], else: &1))
  end

  # ---- scalar WITH ----

  defp inline_scalars(text) do
    flat = flat(text)

    with [{0, w}] <- Regex.run(~r/\A\s*WITH\b/i, flat, return: :index),
         [{s, _}] <- Regex.run(~r/\bSELECT\b/i, flat, return: :index) do
      head = binary_part(text, w, s - w)
      rest = binary_part(text, s, byte_size(text) - s)

      {ctes, scalars} =
        head
        |> args()
        |> Enum.split_with(&Regex.match?(~r/\A[A-Za-z_]\w*\s+AS\s*\(/is, &1))

      if scalars == [], do: text, else: inline(ctes, scalars, rest)
    else
      _ -> text
    end
  end

  # each scalar with the earlier ones already inlined, then all of them into the CTEs and the rest of the scope
  defp inline(ctes, scalars, rest) do
    resolved = Enum.reduce(scalars, [], &resolve_scalar/2)
    sub = fn s -> Enum.reduce(resolved, s, fn {n, e}, acc -> subst(acc, n, e) end) end
    rest = sub.(rest)
    if ctes == [], do: rest, else: "WITH " <> Enum.map_join(ctes, ", ", sub) <> "\n" <> rest
  end

  defp resolve_scalar(item, done) do
    [_, expr, name] = Regex.run(~r/\A(.*)\s+AS\s+([A-Za-z_]\w*)\z/is, item)
    [{name, Enum.reduce(done, expr, fn {n, e}, acc -> subst(acc, n, e) end)} | done]
  end

  # `name` as a value (not a column of an alias, a function or the target of AS)
  defp subst(text, name, expr) do
    Regex.replace(
      ~r/(?<![\w.\x01])(?<!AS )(?<!as )\b#{name}\b(?!\s*\()(?!\x02)/,
      text,
      "(#{expr})"
    )
  end

  # ---- SELECT scope passes ----

  # a SELECT (or WITH) scope, after any leading comments
  defp select?(text), do: Regex.match?(~r/\A(?:\s|\x01\d+\x02)*(SELECT|WITH)\b/i, text)

  defp scope(text) do
    if select?(text) do
      case Regex.scan(~r/\bUNION\s+(?:ALL|DISTINCT)\b/i, flat(text), return: :index) do
        [] -> one_select(text)
        seps -> union(text, Enum.map(seps, &hd/1))
      end
    else
      text
    end
  end

  # each UNION member is its own SELECT scope; the separators stay
  defp union(text, seps) do
    {parts, last} =
      Enum.reduce(seps, {[], 0}, fn {s, l}, {acc, from} ->
        {[binary_part(text, s, l), one_select(binary_part(text, from, s - from)) | acc], s + l}
      end)

    [one_select(binary_part(text, last, byte_size(text) - last)) | parts]
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  # ---- WITH FILL: a grid of every bucket, joined with the body ----

  @doc """
  `body` with every `unit` bucket of `col` from `from` (inclusive) to `to` (exclusive) present for each distinct
  `keys` value, ordered by keys and col (ClickHouse `ORDER BY keys, col WITH FILL FROM from TO to STEP INTERVAL 1
  unit`); an added row has `defaults` (`[{column, sql}]`, NULL kept as is). Days and longer step in the local
  calendar of the `tz` param. shortcut: a key group exists only when the body has a row for it (ClickHouse fills an
  empty input with the default key); every Ket fill reads at least one row per group it shows. shortcut: body rows
  outside [from, to) are dropped (ClickHouse keeps them); every Ket compiler reads only that range (`ts >= from_ts
  AND ts < to_ts`, lifecycle filters `x >= from_fill`). Upgrade to a UNION of the out-of-grid rows if one does not.
  """
  @spec fill(String.t(), [String.t()], String.t(), String.t(), [{String.t(), String.t()}], tuple) ::
          String.t()
  def fill(body, keys, col, unit, defaults, {from, to, indent}) do
    tz = "{tz:String}"
    u = unit |> String.upcase() |> String.trim_trailing("S")
    sub_day? = u in ["SECOND", "MINUTE", "HOUR"]
    {start, stop} = if sub_day?, do: {from, to}, else: {local(from, tz), local(to, tz)}
    step = "#{String.downcase(u)}s_add(#{start}, _ket_i)"
    bucket = if sub_day?, do: step, else: utc(step, tz)

    grid =
      "SELECT #{col} FROM (SELECT #{bucket} AS #{col} FROM (SELECT 1) AS _ket_one LATERAL VIEW " <>
        "explode(array_range(0, timestampdiff(#{u}, #{start}, #{stop}) + 1)) _ket_g AS _ket_i) AS _ket_gr " <>
        "WHERE #{col} < #{to}"

    values =
      for {c, d} <- defaults,
          do: if(d == "NULL", do: "f.#{c} AS #{c}", else: "ifnull(f.#{c}, #{d}) AS #{c}")

    select = Enum.map(keys, &"k.#{&1} AS #{&1}") ++ ["g.#{col} AS #{col}"] ++ values
    on = Enum.map(keys, &"f.#{&1} <=> k.#{&1}") ++ ["f.#{col} = g.#{col}"]

    source =
      if keys == [],
        do: "(#{grid}) AS g",
        else:
          "(SELECT DISTINCT #{Enum.join(keys, ", ")} FROM (#{String.trim(body)}) AS _ket_fk) AS k\n" <>
            "#{indent}CROSS JOIN (#{grid}) AS g"

    Enum.join(
      [
        "#{indent}SELECT #{Enum.join(select, ", ")}",
        "#{indent}FROM #{source}",
        "#{indent}LEFT JOIN (\n#{body}\n#{indent}) AS f ON #{Enum.join(on, " AND ")}",
        "#{indent}ORDER BY #{Enum.join(keys ++ [col], ", ")}"
      ],
      "\n"
    )
  end

  # an `ORDER BY …, col WITH FILL FROM a TO b STEP INTERVAL 1 U` the compilers did not route through `fill/6`
  # (revenue): the columns that are not keys get 0, ClickHouse's fill value for numbers
  defp with_fill(text) do
    flat = flat(text)

    re =
      ~r/\bORDER\s+BY\s+(.+?)\s+WITH\s+FILL\s+FROM\s+(.+?)\s+TO\s+(.+?)\s+STEP\s+INTERVAL\s+1\s+([A-Za-z]+)\s*\z/s

    case Regex.run(re, flat, return: :index) do
      [{s, _}, ord, from, to, unit] ->
        part = fn {p, l} -> String.trim(binary_part(text, p, l)) end
        body = binary_part(text, 0, s)
        order = ord |> part.() |> args()
        {keys, [col]} = Enum.split(order, -1)
        names = body |> output_names() |> String.split(", ")

        defaults = for n <- names, n not in order, do: {n, "0"}

        if names == ["*"],
          do: text,
          else:
            fill(
              body |> String.trim_trailing() |> finish(),
              keys,
              col,
              part.(unit),
              defaults,
              {exprs(part.(from)), exprs(part.(to)), ""}
            )

      nil ->
        text
    end
  end

  defp one_select(text), do: text |> with_fill() |> select_passes()

  defp select_passes(text) do
    text
    |> strip_tail()
    |> join_strictness()
    |> final()
    |> inline_array_join()
    |> select_array_join()
    |> limit_by()
    |> derived_aliases()
    |> outer_order()
  end

  # ClickHouse keeps a subquery's order through a plain outer SELECT; Doris may drop an ORDER BY without LIMIT in a
  # derived table, so a scope that only projects one ordered derived table orders by the same output columns
  defp outer_order(text) do
    flat = flat(text)

    with false <-
           Regex.match?(~r/\b(ORDER\s+BY|GROUP\s+BY|UNION|JOIN|LIMIT|DISTINCT|LATERAL)\b/i, flat),
         [_, {"(", inner, ")"}, _] <- from_group(text),
         [_, order] <- Regex.run(~r/\bORDER\s+BY\s+(.+?)\s*\z/is, flat(inner)),
         keys = String.split(order, ","),
         true <- Enum.all?(keys, &Regex.match?(~r/\A\s*[A-Za-z_]\w*(\s+(ASC|DESC))?\s*\z/i, &1)) do
      String.trim_trailing(text) <> "\nORDER BY #{String.trim(order)}\n"
    else
      _ -> text
    end
  end

  # `[text before, group, text after]` when the scope's last group is the derived table it reads FROM
  defp from_group(text) do
    case text |> items() |> Enum.take(-3) do
      [t, {"(", _, ")"} = g, rest] when is_binary(t) ->
        if Regex.match?(~r/\bFROM\s*\z/i, t), do: [t, g, rest], else: nil

      _ ->
        nil
    end
  end

  # a scope part that a pass moves inside a new group: the group's level is past, so its depth-0 expressions are
  # rewritten here
  defp finish(text), do: text |> select_passes() |> exprs()

  # replaces depth-0 matches of `re` in `text` (positions from the flat view) with `fun.(matched text)`
  defp replace_flat(text, re, fun) do
    flat = flat(text)

    re
    |> Regex.scan(flat, return: :index)
    |> Enum.map(&hd/1)
    |> Enum.reverse()
    |> Enum.reduce(text, fn {s, l}, acc ->
      binary_part(acc, 0, s) <>
        fun.(binary_part(acc, s, l)) <>
        binary_part(acc, s + l, byte_size(acc) - s - l)
    end)
  end

  defp strip_tail(text) do
    flat = flat(text)

    case Regex.run(~r/\s(SETTINGS|FORMAT)\s/, flat, return: :index) do
      [{s, _} | _] -> binary_part(text, 0, s)
      nil -> text
    end
  end

  defp join_strictness(text) do
    text
    |> replace_flat(~r/\bGLOBAL\s+(?=(NOT\s+)?IN\b|(LEFT|INNER|RIGHT|FULL|ANY|ALL)\b)/i, fn _ ->
      ""
    end)
    |> replace_flat(~r/\b(ANY|ALL)\s+(LEFT|INNER|RIGHT)(\s+OUTER)?\s+JOIN\b/i, fn m ->
      [_, _, side | _] = Regex.run(~r/\b(ANY|ALL)\s+(\w+)/i, m)
      "#{side} JOIN"
    end)
    |> replace_flat(~r/\b(LEFT|INNER|RIGHT)\s+(ANY|ALL)\s+JOIN\b/i, fn m ->
      [side | _] = String.split(m)
      "#{side} JOIN"
    end)
  end

  defp final(text),
    do:
      replace_flat(
        text,
        ~r/\b([A-Za-z_][\w.]*)(\s+AS\s+([A-Za-z_]\w*))?\s+FINAL\b/,
        &final_table/1
      )

  defp final_table(m) do
    [_, table | rest] = Regex.run(~r/\A([A-Za-z_][\w.]*)(?:\s+AS\s+([A-Za-z_]\w*))?/i, m)
    base = table |> String.split(".") |> List.last()
    as = List.first(rest) || base

    cond do
      base in @soft_deleted -> "(SELECT * FROM #{table} WHERE is_deleted = 0) AS #{as}"
      rest == [] -> table
      true -> "#{table} AS #{as}"
    end
  end

  defp inline_array_join(text) do
    flat = flat(text)

    case Regex.run(~r/\b(LEFT\s+)?ARRAY\s+JOIN\b/i, flat, return: :index) do
      [{s, l} | outer] ->
        stop = clause_end(flat, s + l)
        list = binary_part(text, s + l, stop - s - l)
        fun = if outer != [] and elem(hd(outer), 1) > 0, do: "explode_outer", else: "explode"

        views =
          list
          |> args()
          |> Enum.map_join(" ", fn item ->
            {expr, as} = split_alias(item)
            "LATERAL VIEW #{fun}(#{exprs(expr)}) #{seq("_ket_lv")} AS #{as}"
          end)

        # shortcut: several arrays become nested LATERAL VIEWs (a cross product, ClickHouse zips them); every
        # Ket statement joins one array
        inline_array_join(
          binary_part(text, 0, s) <>
            views <>
            " " <>
            binary_part(text, stop, byte_size(text) - stop)
        )

      nil ->
        text
    end
  end

  # the position of the next depth-0 clause keyword after `from` (or the end)
  defp clause_end(flat, from) do
    tail = binary_part(flat, from, byte_size(flat) - from)

    case Regex.run(
           ~r/\b(WHERE|PREWHERE|GROUP\s+BY|HAVING|ORDER\s+BY|LIMIT|QUALIFY|WINDOW|UNION|LEFT|INNER|RIGHT|FULL|CROSS|JOIN|LATERAL|ARRAY\s+JOIN)\b/i,
           tail,
           return: :index
         ) do
      [{p, _} | _] -> from + p
      nil -> byte_size(flat)
    end
  end

  defp split_alias(item) do
    case Regex.run(~r/\A(.*)\s+AS\s+([A-Za-z_]\w*)\z/is, item) do
      [_, expr, as] -> {expr, as}
      nil -> {item, seq("_ket_col")}
    end
  end

  # `SELECT …, arrayJoin(x) AS a, … FROM src WHERE …`: the array becomes a LATERAL VIEW of the source
  defp select_array_join(text) do
    flat = flat(text)

    with [{sel, sl}] <- Regex.run(~r/\bSELECT\b/i, flat, return: :index),
         list_end = select_list_end(flat, sel + sl),
         [{a, _}] <-
           Regex.run(~r/(?<![\w.])arrayJoin\(/, binary_part(flat, sel + sl, list_end - sel - sl),
             return: :index
           ) do
      start = sel + sl + a
      [_name, {"(", inner, ")"} | _] = items(binary_part(text, start, byte_size(text) - start))
      call_end = start + byte_size("arrayJoin") + 2 + byte_size(inner)
      after_call = binary_part(text, call_end, byte_size(text) - call_end)

      {as, alias_len} =
        case Regex.run(~r/\A\s+AS\s+([A-Za-z_]\w*)/i, after_call) do
          [m, as] -> {as, byte_size(m)}
          nil -> {seq("_ket_aj"), 0}
        end

      view = "LATERAL VIEW explode(#{inner}) #{seq("_ket_lv")} AS #{as}"
      head = binary_part(text, 0, start) <> as
      rest = binary_part(after_call, alias_len, byte_size(after_call) - alias_len)
      select_array_join(place_view(head, rest, view))
    else
      _ -> text
    end
  end

  # puts `view` after the FROM source of `head <> rest` (rest starts inside the select list)
  defp place_view(head, rest, view) do
    flat = flat(rest)

    case Regex.run(~r/\bFROM\b/i, flat, return: :index) do
      [{f, fl}] ->
        stop = view_point(flat, f + fl)

        head <>
          binary_part(rest, 0, stop) <>
          " " <>
          view <>
          " " <>
          binary_part(rest, stop, byte_size(rest) - stop)

      nil ->
        head <> rest <> " FROM (SELECT 1) AS #{seq("_ket_one")} " <> view
    end
  end

  defp view_point(flat, from) do
    tail = binary_part(flat, from, byte_size(flat) - from)

    case Regex.run(
           ~r/\b(WHERE|PREWHERE|GROUP\s+BY|HAVING|ORDER\s+BY|LIMIT|QUALIFY|WINDOW)\b/i,
           tail,
           return: :index
         ) do
      [{p, _} | _] -> from + p
      nil -> byte_size(flat)
    end
  end

  defp select_list_end(flat, from) do
    tail = binary_part(flat, from, byte_size(flat) - from)

    case Regex.run(~r/\bFROM\b/i, tail, return: :index) do
      [{p, _}] -> from + p
      nil -> byte_size(flat)
    end
  end

  # `… ORDER BY o LIMIT n BY k [LIMIT m]`: the first n rows per k by o, through row_number()
  defp limit_by(text) do
    flat = flat(text)

    case Regex.run(~r/\bLIMIT\s+(\d+)\s+BY\b/i, flat, return: :index) do
      [{s, l}, {ns, nl}] ->
        n = binary_part(text, ns, nl)
        key_end = limit_by_end(flat, s + l)
        keys = String.trim(binary_part(text, s + l, key_end - s - l))
        tail = String.trim(binary_part(text, key_end, byte_size(text) - key_end))
        head = binary_part(text, 0, s)

        {body, order} =
          case Regex.run(~r/\bORDER\s+BY\b/i, flat(head), return: :index) do
            [{o, ol}] ->
              {binary_part(head, 0, o),
               String.trim(binary_part(head, o + ol, byte_size(head) - o - ol))}

            nil ->
              {head, nil}
          end

        names = output_names(body)
        {keys, order, body} = {exprs(keys), order && exprs(order), finish(body)}

        over =
          if order, do: "PARTITION BY #{keys} ORDER BY #{order}", else: "PARTITION BY #{keys}"

        "SELECT #{names} FROM (SELECT *, row_number() OVER (#{over}) AS _ket_rn FROM (#{String.trim(body)}) " <>
          "AS #{seq("_ket_lb")}) AS #{seq("_ket_lb")} WHERE _ket_rn <= #{n}" <>
          if(order, do: " ORDER BY #{order}", else: "") <>
          if(tail != "", do: " " <> tail, else: "")

      nil ->
        text
    end
  end

  defp limit_by_end(flat, from) do
    tail = binary_part(flat, from, byte_size(flat) - from)

    case Regex.run(~r/\bLIMIT\b/i, tail, return: :index) do
      [{p, _}] -> from + p
      nil -> byte_size(flat)
    end
  end

  # the column names a SELECT produces (`*` when one is not a plain name or alias)
  defp output_names(select) do
    flat = flat(select)

    with [{s, l} | _] <- Regex.run(~r/\bSELECT\s+(DISTINCT\s+)?/i, flat, return: :index),
         e = select_list_end(flat, s + l),
         names = select |> binary_part(s + l, e - s - l) |> args() |> Enum.map(&output_name/1),
         false <- Enum.any?(names, &is_nil/1) do
      Enum.join(names, ", ")
    else
      _ -> "*"
    end
  end

  defp output_name(item) do
    case Regex.run(~r/(?:\bAS\s+([A-Za-z_]\w*)|\A(?:[A-Za-z_]\w*\.)?([A-Za-z_]\w*))\z/is, item) do
      [_, as] -> as
      [_, "", col] -> col
      _ -> nil
    end
  end

  # Doris needs an alias on every derived table
  defp derived_aliases(text) do
    text
    |> items()
    |> alias_groups([])
    |> IO.iodata_to_binary()
  end

  defp alias_groups([t, {"(", inner, ")"} = g, next | rest], acc) do
    if Regex.match?(~r/\b(FROM|JOIN)\s*\z/i, t) and select?(inner) and
         not aliased?(next) do
      alias_groups([" AS #{seq("_ket_d")}" <> next | rest], [g, t | acc])
    else
      alias_groups([next | rest], [g, t | acc])
    end
  end

  defp alias_groups([t, g | rest], acc), do: alias_groups(rest, [g, t | acc])
  defp alias_groups([t], acc), do: Enum.reverse([t | acc]) |> Enum.map(&group_text/1)
  defp alias_groups([], acc), do: Enum.reverse(acc) |> Enum.map(&group_text/1)

  defp group_text({o, i, c}), do: [o, i, c]
  defp group_text(t), do: t

  defp aliased?(next) do
    case Regex.run(~r/\A\s*([A-Za-z_]\w*)/, next) do
      [_, w] -> String.upcase(w) not in (@clause -- ["AS"]) or String.upcase(w) == "AS"
      nil -> false
    end
  end

  # ---- expressions at depth 0 ----

  defp exprs(text) do
    text
    |> items()
    |> walk([])
    |> IO.iodata_to_binary()
    |> json_paths()
    |> accessors()
  end

  # [text, group, text, group, …]: function calls, parametric calls, tuples, `.N` after a group
  defp walk([t, {"(", params, ")"}, "", {"(", a, ")"} | rest], acc) when is_binary(t) do
    case fname(t) do
      {pre, name} when is_map_key(@parametric, name) ->
        out = call(name, args(a), args(params))
        walk(rest, [pre <> out | acc])

      _ ->
        walk_one([t, {"(", params, ")"}, "", {"(", a, ")"} | rest], acc)
    end
  end

  defp walk(list, acc), do: walk_one(list, acc)

  defp walk_one([t, {"(", inner, ")"} | rest], acc) when is_binary(t) do
    {t, acc} = member_after_group(t, acc)

    case fname(t) do
      {pre, name} ->
        {out, rest} = call_with_window(name, args(inner), rest)
        walk(rest, [pre <> out | acc])

      nil ->
        next = List.first(rest) || ""

        if tuple_context?(t, acc) and length(args(inner)) > 1 and
             not Regex.match?(~r/\A\s*->/, next) and not select?(inner),
           do: walk(rest, ["struct(#{inner})", t | acc]),
           else: walk(rest, [["(", inner, ")"], t | acc])
    end
  end

  defp walk_one([t, {o, inner, c} | rest], acc) when is_binary(t) do
    {t, acc} = member_after_group(t, acc)
    walk(rest, [[o, inner, c], t | acc])
  end

  defp walk_one([t], acc) do
    {t, acc} = member_after_group(t, acc)
    Enum.reverse([t | acc])
  end

  defp walk_one([], acc), do: Enum.reverse(acc)

  # `x[i].2` / `(…).1`: the text after a group starts with a tuple accessor
  defp member_after_group(t, [prev | acc] = all) when is_binary(t) do
    case Regex.run(~r/\A\.(\d+)\b/, t) do
      [m, n] when not is_binary(prev) or prev == "" ->
        {operand, acc} = operand(prev, acc)

        {binary_part(t, byte_size(m), byte_size(t) - byte_size(m)),
         ["struct_element(#{operand}, #{n})" | acc]}

      _ ->
        {t, all}
    end
  end

  defp member_after_group(t, acc), do: {t, acc}

  # the operand that ends with group `g`: the identifier at the end of the text before it
  defp operand(g, [t | acc]) when is_binary(t) do
    case Regex.run(~r/\A(.*?)([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)\z/s, t) do
      [_, pre, id] -> {[id, g] |> IO.iodata_to_binary(), [pre | acc]}
      nil -> {IO.iodata_to_binary(g), [t | acc]}
    end
  end

  defp operand(g, acc), do: {IO.iodata_to_binary(g), acc}

  # a `(a, b)` is a tuple at the start of a level (the parent's `(`, `[` or `,` precedes it) or after an operator
  defp tuple_context?(t, acc) do
    case String.trim_trailing(t) do
      "" -> acc == []
      s -> Regex.match?(~r/(?:[\(\[,=]|->|\bTHEN|\bELSE)\z/i, s)
    end
  end

  # `{text before the name, name}` when `t` ends with a function name
  defp fname(t) do
    case Regex.run(~r/\A(.*?)(?<![\w.\x02])([A-Za-z_]\w*)\z/s, t) do
      [_, pre, name] -> {pre, name}
      nil -> nil
    end
  end

  # lagInFrame/leadInFrame: Doris lag/lead take no frame clause (Ket's frames are the unbounded-preceding default)
  defp call_with_window(name, args, rest) when name in ["lagInFrame", "leadInFrame"] do
    out = call(name, args, nil)

    case rest do
      [t, {"(", over, ")"}, after_over | more] ->
        if Regex.match?(~r/\A\s*OVER\s*\z/i, t),
          do: {out, [t <> "(" <> strip_frame(over) <> ")" <> after_over | more]},
          else: {out, rest}

      _ ->
        {out, rest}
    end
  end

  defp call_with_window(name, args, rest), do: {call(name, args, nil), rest}

  defp strip_frame(over), do: String.replace(over, ~r/\s+(ROWS|RANGE)\s+BETWEEN\s+.*\z/is, "")

  defp call(name, args, params) do
    case {fun(name, args, params), params} do
      {nil, nil} -> "#{name}(#{Enum.join(args, ", ")})"
      {nil, ps} -> "#{name}(#{Enum.join(ps, ", ")})(#{Enum.join(args, ", ")})"
      {out, _} -> out
    end
  end

  # ---- JSON sub-columns and tuple accessors in plain text ----

  defp json_paths(text) do
    Regex.replace(
      ~r/(?<![\w.])((?:[A-Za-z_]\w*\.)?properties)((?:\.(?:\x01\d+\x02|[A-Za-z_$][\w$]*))+)/,
      text,
      fn _, col, path ->
        keys =
          ~r/\.(\x01\d+\x02|[A-Za-z_$][\w$]*)/
          |> Regex.scan(path, capture: :all_but_first)
          |> List.flatten()
          |> Enum.map(&key_text/1)

        col <> Enum.map_join(keys, "", &"[#{lit(D.lit(&1))}]")
      end
    )
  end

  # a backticked key is unquoted; `%2E` (Ket's escaped dot, 01 S-I3) is the dot of the stored key
  defp key_text("\x01" <> _ = token) do
    case lit_text(token) do
      "`" <> _ = q ->
        q |> String.slice(1..-2//1) |> String.replace("``", "`") |> String.replace("%2E", ".")

      other ->
        other
    end
  end

  defp key_text(name), do: name

  defp accessors(text),
    do:
      Regex.replace(
        ~r/(?<![\w.\x01])([A-Za-z_]\w*)\.(\d+)\b(?![\w.])/,
        text,
        "struct_element(\\1, \\2)"
      )

  # ---- types ----

  @types %{
    "String" => "STRING",
    "FixedString" => "STRING",
    "UUID" => "STRING",
    "IPv6" => "STRING",
    "IPv4" => "STRING",
    "Float64" => "DOUBLE",
    "Float32" => "FLOAT",
    "UInt8" => "TINYINT",
    "Int8" => "TINYINT",
    "Bool" => "TINYINT",
    "UInt16" => "INT",
    "Int16" => "SMALLINT",
    "UInt32" => "BIGINT",
    "Int32" => "INT",
    "UInt64" => "BIGINT",
    "Int64" => "BIGINT",
    "UInt128" => "LARGEINT",
    "Int128" => "LARGEINT",
    "Date" => "DATE",
    "Date32" => "DATE"
  }

  @doc false
  def type(t) do
    t = String.trim(t)

    case Regex.run(~r/\A(Nullable|LowCardinality|Array)\((.*)\)\z/s, t) do
      [_, "Array", inner] -> "ARRAY<#{type(inner)}>"
      [_, _wrapper, inner] -> type(inner)
      nil -> Map.get_lazy(@types, t, fn -> prefix_type(t) end)
    end
  end

  defp prefix_type("Enum" <> _), do: "STRING"
  defp prefix_type("DateTime64" <> _), do: "DATETIME(3)"
  defp prefix_type("DateTime" <> _), do: "DATETIME"
  defp prefix_type("Decimal" <> _), do: "DECIMAL(38, 9)"
  defp prefix_type(t), do: t

  defp cast(x, t), do: "cast(#{x} AS #{t})"

  defp zoned(x, t, tz) do
    if local_value?(x) and str_value(tz) != "UTC",
      do: zone(utc(cast(x, t), tz), tz),
      else: zone(cast(x, t), tz)
  end

  # a DATE (to_date …) or text (a String parameter, a string literal): a wall clock, not an instant
  defp local_value?(x) do
    x = String.trim(x)

    String.starts_with?(x, "to_date(") or
      case lit_text(x) do
        "'" <> _ -> true
        "{" <> p -> String.ends_with?(p, ":String}")
        _ -> false
      end
  end

  # ---- time (instants are UTC DATETIMEs; tz is applied around the calendar step) ----

  @doc false
  # without a tz argument, a zoned value (`zone/2`) reads its own zone's clock
  def local(x, nil) do
    case peel(x, nil) do
      {_, nil} -> x
      {v, tz} -> local(v, tz)
    end
  end

  def local(x, tz), do: "convert_tz(#{x}, 'UTC', #{tz})"

  @doc false
  def utc(x, nil), do: x
  def utc(x, tz), do: "convert_tz(#{x}, #{tz}, 'UTC')"

  @doc """
  `x` as a value of zone `tz` (ClickHouse `DateTime('tz')`): it is the UTC instant, but `+`/`-` `INTERVAL n` of a
  day or longer and `addDays`/`subtractMonths`/… step `tz`'s calendar, and a call without a tz argument
  (`toHour(x)`, `toStartOfDay(x)`) reads `tz`'s clock. `rewrite/1` resolves the marker after the function rewrite
  (`zones/1`); text outside `rewrite/1` must not hold one.
  """
  @spec zone(String.t(), String.t() | nil) :: String.t()
  def zone(x, nil), do: x

  def zone(x, tz) do
    if str_value(tz) == "UTC" or String.trim(tz) == "'UTC'", do: x, else: "#{@zone}(#{x}, #{tz})"
  end

  # {value, tz} of a zoned value when no tz argument was given
  defp peel(x, nil) do
    with [@zone, {"(", inner, ")"}, ""] <- items(String.trim(x)),
         [v, tz] <- args(inner) do
      {v, tz}
    else
      _ -> {x, nil}
    end
  end

  defp peel(x, tz), do: {x, tz}

  # calendar steps on zoned values in their zone, then every remaining marker is the plain UTC instant
  defp zones(text) do
    Regex.replace(@zoned, text, fn _, group, op, n, unit ->
      [v, tz] = group |> binary_part(1, byte_size(group) - 2) |> args()
      v = zones(v)

      if op == "",
        do: v,
        else: utc("(#{local(v, tz)} #{op} INTERVAL #{n} #{String.upcase(unit)})", tz)
    end)
  end

  @doc "The UTC instant of the start of `x`'s local `unit` (`day`, `week` (ISO Monday), `month`, …) in `tz`, zoned."
  @spec bucket_start(String.t(), String.t(), String.t() | nil) :: String.t()
  def bucket_start(x, unit, tz) do
    {x, tz} = peel(x, tz)
    zone(utc("date_trunc(#{local(x, tz)}, '#{unit}')", tz), tz)
  end

  @units %{
    "SECOND" => 1,
    "MINUTE" => 60,
    "HOUR" => 3600
  }

  defp interval(text) do
    case Regex.run(~r/\A\s*INTERVAL\s+(\d+)\s+([A-Za-z]+)\s*\z/i, text) do
      [_, n, u] -> {String.to_integer(n), u |> String.upcase() |> String.trim_trailing("S")}
      nil -> nil
    end
  end

  defp start_of_interval(x, {n, u}, tz) do
    {x, tz} = peel(x, tz)

    cond do
      secs = @units[u] ->
        "from_second(floor(unix_timestamp(#{x}) / #{n * secs}) * #{n * secs})"

      n == 1 ->
        bucket_start(x, String.downcase(u), tz)

      true ->
        zone(utc("#{String.downcase(u)}_floor(#{local(x, tz)}, #{n})", tz), tz)
    end
  end

  @fmt %{
    "%Y" => "%Y",
    "%m" => "%m",
    "%d" => "%d",
    "%H" => "%H",
    "%i" => "%i",
    "%M" => "%M",
    "%S" => "%S",
    "%s" => "%s",
    "%F" => "%Y-%m-%d",
    "%T" => "%H:%i:%s",
    "%D" => "%m/%d/%y",
    "%y" => "%y",
    "%e" => "%e",
    "%j" => "%j",
    "%%" => "%%"
  }

  # ClickHouse formatDateTime: %z (the zone offset) has no MySQL code, so it is computed
  defp format_datetime(t, fmt, tz) do
    {t, tz} = peel(t, tz)

    case str_value(fmt) do
      nil ->
        "date_format(#{local(t, tz)}, #{fmt})"

      s ->
        pieces =
          ~r/%z/
          |> Regex.split(s)
          |> Enum.map(&format_part(&1, local(t, tz)))
          |> Enum.intersperse(offset(t, tz))
          |> Enum.reject(&is_nil/1)

        if length(pieces) == 1, do: hd(pieces), else: "concat(#{Enum.join(pieces, ", ")})"
    end
  end

  defp format_part("", _local_t), do: nil

  defp format_part(p, local_t),
    do: "date_format(#{local_t}, #{lit(D.lit(Regex.replace(~r/%./, p, &Map.get(@fmt, &1, &1))))})"

  defp offset(_t, nil), do: lit("'+0000'")

  defp offset(t, tz) do
    o = "timestampdiff(MINUTE, #{t}, #{local(t, tz)})"

    "concat(if(#{o} < 0, '-', '+'), lpad(cast(abs(#{o}) DIV 60 AS STRING), 2, '0'), " <>
      "lpad(cast(abs(#{o}) % 60 AS STRING), 2, '0'))"
  end

  defp trunc_to(x, part), do: "date_trunc(#{x}, '#{String.downcase(part)}')"

  defp date_part(arg) do
    case str_value(arg) do
      nil -> "DAY"
      s -> s |> String.upcase() |> String.trim_trailing("S")
    end
  end

  # ---- erfc (Abramowitz-Stegun 7.1.26, |error| < 1.5e-7): Doris has no error function ----

  defp erfc(x) do
    t = "(1 / (1 + 0.3275911 * abs(#{x})))"

    poly =
      "#{t} * (0.254829592 + #{t} * (-0.284496736 + #{t} * (1.421413741 + #{t} * (-1.453152027 + #{t} * 1.061405429))))"

    e = "(#{poly} * exp(-(#{x}) * (#{x})))"
    "if(#{x} >= 0, #{e}, 2 - #{e})"
  end

  # ---- the function map ----

  @conv %{
    "toUInt8" => "TINYINT",
    "toInt8" => "TINYINT",
    "toUInt16" => "INT",
    "toInt16" => "SMALLINT",
    "toUInt32" => "BIGINT",
    "toInt32" => "INT",
    "toUInt64" => "BIGINT",
    "toInt64" => "BIGINT",
    "toFloat64" => "DOUBLE",
    "toFloat32" => "FLOAT",
    "toFloat64OrNull" => "DOUBLE",
    "toFloat32OrNull" => "FLOAT",
    "toInt64OrNull" => "BIGINT",
    "toUInt64OrNull" => "BIGINT",
    "toString" => "STRING",
    "toDecimal64" => "DECIMAL(18, 9)"
  }

  @rename %{
    "ifNull" => "ifnull",
    "nullIf" => "nullif",
    "any" => "any_value",
    "anyLast" => "any_value",
    "anyHeavy" => "any_value",
    "argMax" => "max_by",
    "argMin" => "min_by",
    "argMaxMerge" => "max_by_merge",
    "argMinMerge" => "min_by_merge",
    "argMaxIfMerge" => "max_by_merge",
    "argMinIfMerge" => "min_by_merge",
    "avgOrNull" => "avg",
    "sumOrNull" => "sum",
    "minOrNull" => "min",
    "maxOrNull" => "max",
    "uniq" => "approx_count_distinct",
    "uniqCombined" => "approx_count_distinct",
    "uniqCombined64" => "approx_count_distinct",
    "uniqHLL12" => "approx_count_distinct",
    "uniqMerge" => "hll_union_agg",
    "groupArray" => "collect_list",
    "groupUniqArray" => "collect_set",
    "sumForEach" => "sum_foreach",
    "has" => "array_contains",
    "hasAny" => "arrays_overlap",
    "arrayMap" => "array_map",
    "arrayFilter" => "array_filter",
    "arrayExists" => "array_exists",
    "arrayFirst" => "array_first",
    "arrayFirstIndex" => "array_first_index",
    "arrayLast" => "array_last",
    "arraySlice" => "array_slice",
    "arrayConcat" => "array_concat",
    "arrayPushBack" => "array_pushback",
    "arrayPushFront" => "array_pushfront",
    "arrayPopBack" => "array_popback",
    "arrayPopFront" => "array_popfront",
    "arrayMin" => "array_min",
    "arrayMax" => "array_max",
    "arraySum" => "array_sum",
    "arrayAvg" => "array_avg",
    "arrayDistinct" => "array_distinct",
    "arrayEnumerate" => "array_enumerate",
    "arrayCompact" => "array_compact",
    "arrayReverse" => "array_reverse_order",
    "arrayReverseSort" => "array_reverse_sort",
    "arrayZip" => "array_zip",
    "arrayElement" => "element_at",
    "arrayStringConcat" => "array_join",
    "indexOf" => "array_position",
    "range" => "array_range",
    "tupleElement" => "struct_element",
    "tuple" => "struct",
    "mapKeys" => "map_keys",
    "mapValues" => "map_values",
    "mapContains" => "map_contains_key",
    "startsWith" => "starts_with",
    "endsWith" => "ends_with",
    "lowerUTF8" => "lower",
    "trimBoth" => "trim",
    "trimLeft" => "ltrim",
    "trimRight" => "rtrim",
    "upperUTF8" => "upper",
    "lengthUTF8" => "char_length",
    "leftUTF8" => "left",
    "rightUTF8" => "right",
    "substringUTF8" => "substring",
    "replaceAll" => "replace",
    "replaceRegexpOne" => "regexp_replace_one",
    "replaceRegexpAll" => "regexp_replace",
    "regexpExtract" => "regexp_extract",
    "match" => "regexp",
    "domainWithoutWWW" => "domain_without_www",
    "concatWithSeparator" => "concat_ws",
    "toJSONString" => "to_json",
    "cityHash64" => "murmur_hash3_64",
    "sipHash64" => "murmur_hash3_64",
    "xxHash64" => "xxhash_64",
    "bitAnd" => "bitand",
    "bitOr" => "bitor",
    "bitXor" => "bitxor",
    "bitShiftLeft" => "bit_shift_left",
    "bitShiftRight" => "bit_shift_right",
    "bitmapContains" => "bitmap_contains",
    "bitmapCardinality" => "bitmap_count",
    "bitmapMax" => "bitmap_max",
    "bitmapMin" => "bitmap_min",
    "bitmapAnd" => "bitmap_and",
    "bitmapOr" => "bitmap_or",
    "bitmapToArray" => "bitmap_to_array",
    "bitmapSubsetInRange" => "bitmap_subset_in_range",
    "groupBitmapState" => "bitmap_agg",
    "currentDatabase" => "database",
    "generateUUIDv4" => "uuid",
    "addDays" => "days_add",
    "addHours" => "hours_add",
    "addMinutes" => "minutes_add",
    "addSeconds" => "seconds_add",
    "addWeeks" => "weeks_add",
    "addMonths" => "months_add",
    "addYears" => "years_add",
    "subtractDays" => "days_sub",
    "subtractHours" => "hours_sub",
    "subtractMinutes" => "minutes_sub",
    "subtractSeconds" => "seconds_sub",
    "subtractWeeks" => "weeks_sub",
    "subtractMonths" => "months_sub",
    "subtractYears" => "years_sub",
    "fromUnixTimestamp" => "from_second",
    "today" => "curdate",
    "row_number" => "row_number"
  }

  @start_of %{
    "toStartOfDay" => "day",
    "toStartOfHour" => "hour",
    "toStartOfMinute" => "minute",
    "toStartOfMonth" => "month",
    "toStartOfQuarter" => "quarter",
    "toStartOfYear" => "year",
    "toMonday" => "week"
  }

  @json %{
    "JSONExtractString" => "json_extract_string",
    "JSONExtractFloat" => "json_extract_double",
    "JSONExtractInt" => "json_extract_bigint",
    "JSONExtractUInt" => "json_extract_bigint",
    "JSONExtractBool" => "json_extract_bool",
    "JSONExtractRaw" => "json_extract",
    "JSONHas" => "json_exists_path",
    "JSONType" => "json_type",
    "JSONLength" => "json_length"
  }

  @doc false
  # one ClickHouse call to Doris (nil: same name, the arguments already rewritten)
  def fun(name, args, params)

  def fun(name, [x | _], nil) when is_map_key(@conv, name), do: cast(x, @conv[name])
  def fun("toFloat64OrZero", [x], nil), do: "ifnull(#{cast(x, "DOUBLE")}, 0)"
  def fun("toNullable", [x], nil), do: x
  def fun("toUUID", [x], nil), do: x
  def fun("toUUIDOrZero", [x], nil), do: "ifnull(#{x}, '00000000-0000-0000-0000-000000000000')"
  def fun("toIPv6", [x], nil), do: x

  def fun(cast, [x, t], nil) when cast in ["CAST", "cast"] and binary_part(t, 0, 1) == "\x01",
    do: cast(x, type(str_value(t) || t))

  def fun(cast, [x], nil) when cast in ["CAST", "cast"] do
    case Regex.run(~r/\A(.*)\s+AS\s+(.+)\z/is, x) do
      [_, e, t] -> cast(e, type(t))
      nil -> nil
    end
  end

  def fun(n, [x, tz | _], nil) when n in ["toDate", "toDate32"], do: "to_date(#{local(x, tz)})"
  def fun(n, [x], nil) when n in ["toDate", "toDate32"], do: "to_date(#{local(x, nil)})"

  # a date or a text in a zone is that zone's wall clock (ClickHouse parses it in the target zone); an instant stays
  def fun("toDateTime", [x, tz], nil), do: zoned(x, "DATETIME", tz)
  def fun("toDateTime", [x | _], nil), do: cast(x, "DATETIME")
  def fun("toDateTime64", [x, _p, tz], nil), do: zoned(x, "DATETIME(3)", tz)
  def fun("toDateTime64", [x | _], nil), do: cast(x, "DATETIME(3)")
  def fun("toTimeZone", [x, tz], nil), do: x |> peel(nil) |> elem(0) |> zone(tz)
  def fun("fromUnixTimestamp64Milli", [x | _], nil), do: "from_millisecond(#{x})"
  def fun("toUnixTimestamp64Milli", [x], nil), do: "cast(unix_timestamp(#{x}) * 1000 AS BIGINT)"
  def fun("toUnixTimestamp", [x | _], nil), do: "cast(unix_timestamp(#{x}) AS BIGINT)"
  def fun("now64", _, nil), do: "now(3)"
  def fun("UUIDv7ToDateTime", [x], nil), do: D.uuid_v7_time(x)

  def fun(n, [x], nil) when is_map_key(@start_of, n), do: bucket_start(x, @start_of[n], nil)
  def fun(n, [x, tz], nil) when is_map_key(@start_of, n), do: bucket_start(x, @start_of[n], tz)
  def fun("toStartOfFiveMinutes", [x | _], nil), do: start_of_interval(x, {5, "MINUTE"}, nil)
  def fun("toStartOfFifteenMinutes", [x | _], nil), do: start_of_interval(x, {15, "MINUTE"}, nil)

  def fun("toStartOfWeek", [x | rest], nil) do
    {mode, tz} =
      case rest do
        [] -> {"0", nil}
        [m] -> {String.trim(m), nil}
        [m, tz] -> {String.trim(m), tz}
      end

    {x, tz} = peel(x, tz)

    # mode 0 (ClickHouse's default) weeks start on Sunday, odd modes on Monday
    if mode in ["1", "3"],
      do: bucket_start(x, "week", tz),
      else: zone(utc("days_sub(date_trunc(days_add(#{local(x, tz)}, 1), 'week'), 1)", tz), tz)
  end

  def fun("toStartOfInterval", [x, i | rest], nil) do
    case interval(i) do
      nil -> nil
      iv -> start_of_interval(x, iv, List.first(rest))
    end
  end

  def fun("toRelativeDayNum", [x | tz], nil),
    do: "datediff(to_date(#{local(x, List.first(tz))}), '1970-01-01')"

  def fun("toRelativeMonthNum", [x | tz], nil) do
    l = local(x, List.first(tz))
    "(year(#{l}) * 12 + month(#{l}))"
  end

  def fun("toRelativeHourNum", [x | _], nil), do: "floor(unix_timestamp(#{x}) / 3600)"
  def fun("toYear", [x | tz], nil), do: "year(#{local(x, List.first(tz))})"
  def fun("toMonth", [x | tz], nil), do: "month(#{local(x, List.first(tz))})"
  def fun("toHour", [x | tz], nil), do: "hour(#{local(x, List.first(tz))})"
  def fun("toDayOfWeek", [x | rest], nil), do: "(weekday(#{local(x, Enum.at(rest, 1))}) + 1)"
  def fun("toDayOfMonth", [x | tz], nil), do: "day(#{local(x, List.first(tz))})"

  # ClickHouse counts unit boundaries crossed, timestampdiff whole elapsed units: truncate both ends first
  def fun(dd, [u, a, b | _], nil) when dd in ["dateDiff", "date_diff", "DATE_DIFF"] do
    case date_part(u) do
      "DAY" ->
        "datediff(to_date(#{b}), to_date(#{a}))"

      p when p in ~w(SECOND MINUTE HOUR WEEK MONTH QUARTER YEAR) ->
        "timestampdiff(#{p}, #{trunc_to(a, p)}, #{trunc_to(b, p)})"

      p ->
        "timestampdiff(#{p}, #{a}, #{b})"
    end
  end

  def fun("formatDateTime", [t, fmt | tz], nil), do: format_datetime(t, fmt, List.first(tz))

  def fun("parseDateTime64BestEffortOrNull", [s | _], nil), do: cast(s, "DATETIME(3)")
  def fun("parseDateTimeBestEffortOrNull", [s | _], nil), do: cast(s, "DATETIME")

  # whole seconds as SECOND ([verify] MILLISECOND intervals on the pinned Doris; Ket's sub-second ones are 1 and 999)
  def fun("toIntervalMillisecond", [n], nil) do
    case Integer.parse(n) do
      {ms, ""} when rem(ms, 1000) == 0 -> "INTERVAL #{div(ms, 1000)} SECOND"
      _ -> "INTERVAL #{n} MILLISECOND"
    end
  end

  def fun("toInterval" <> unit, [n], nil),
    do: "INTERVAL #{n} #{unit |> String.upcase() |> String.trim_trailing("S")}"

  # aggregates
  def fun("count", [], nil), do: "count(*)"
  def fun("countIf", [c], nil), do: D.count_if(c)
  def fun("sumIf", [x, c], nil), do: D.sum_if(x, c)
  def fun("avgIf", [x, c], nil), do: "avg(if(#{c}, #{x}, NULL))"
  def fun("minIf", [x, c], nil), do: "min(if(#{c}, #{x}, NULL))"
  def fun("maxIf", [x, c], nil), do: "max(if(#{c}, #{x}, NULL))"
  def fun("anyIf", [x, c], nil), do: "any_value(if(#{c}, #{x}, NULL))"
  def fun("anyIfOrNull", [x, c], nil), do: "any_value(if(#{c}, #{x}, NULL))"
  def fun("uniqIf", [x, c], nil), do: D.uniq(x, :approx, c)
  def fun("uniqExact", [x], nil), do: D.uniq(x, :exact, nil)
  def fun("uniqExactIf", [x, c], nil), do: D.uniq(x, :exact, c)

  def fun(n, [x], nil) when n in ["uniq", "uniqCombined", "uniqCombined64"],
    do: D.uniq(x, :approx, nil)

  def fun("argMaxIf", [v, k, c], nil), do: D.arg_max(v, k, c)
  def fun("argMinIf", [v, k, c], nil), do: D.arg_min(v, k, c)
  def fun("groupArrayIf", [x, c], nil), do: "collect_list(if(#{c}, #{x}, NULL))"
  def fun("groupUniqArrayIf", [x, c], nil), do: "collect_set(if(#{c}, #{x}, NULL))"

  def fun("groupUniqArrayArray", [a], nil),
    do: "array_distinct(array_flatten(collect_list(#{a})))"

  def fun("groupBitmapStateIf", [x, c], nil), do: "bitmap_agg(if(#{c}, #{x}, NULL))"
  def fun("groupBitmap", [x], nil), do: "bitmap_count(bitmap_agg(#{x}))"
  def fun("median", [x], nil), do: "percentile_approx(#{x}, 0.5)"

  # sumMap([k], [v]) over scalar k and v: the sorted keys and their sums, as the (keys, values) tuple ClickHouse
  # returns. shortcut: [verify] lambdas over aggregate results; single-key arrays only (the stickiness histogram)
  def fun("sumMap", [ks, vs], nil) do
    with [k] <- list_items(ks), [v] <- list_items(vs) do
      keys = "array_sort(collect_set(#{k}))"
      kl = "collect_list(#{k})"
      vl = "collect_list(#{v})"

      "struct(#{keys}, array_map(_ket_k -> array_sum(array_map((_ket_x, _ket_y) -> " <>
        "if(_ket_x = _ket_k, _ket_y, 0), #{kl}, #{vl})), #{keys}))"
    else
      _ -> nil
    end
  end

  # arrays
  def fun("length", [x], nil), do: "size(#{x})"
  def fun("notEmpty", [x], nil), do: "(size(#{x}) > 0)"
  def fun("empty", [x], nil), do: "(size(#{x}) = 0)"
  def fun("arrayCount", [lam, a], nil), do: "array_count(#{lam}, #{a})"
  def fun("arrayCount", [a], nil), do: "array_count(_ket_x -> _ket_x != 0, #{a})"
  def fun("arraySort", [a], nil), do: "array_sort(#{a})"
  def fun("arraySort", [lam, a], nil), do: "array_sortby(#{a}, array_map(#{lam}, #{a}))"
  def fun("arrayUniq", [a], nil), do: "size(array_distinct(#{a}))"
  def fun("splitByChar", [sep, s], nil), do: "split_by_string(#{s}, #{sep})"
  def fun("splitByString", [sep, s], nil), do: "split_by_string(#{s}, #{sep})"

  # scalars
  def fun("multiIf", args, nil) when length(args) >= 3, do: D.multi_if(args)
  def fun("isNotNull", [x], nil), do: "(#{x} IS NOT NULL)"
  def fun("isNull", [x], nil), do: "(#{x} IS NULL)"
  # Doris division by zero is NULL, never infinite
  def fun("ifNotFinite", [x, y], nil), do: "ifnull(#{x}, #{y})"
  def fun("isFinite", [x], nil), do: "(#{x} IS NOT NULL)"
  # the operands may be sums (`intDiv(x + 3, 7)`): DIV binds tighter than +
  def fun("intDiv", [a, b], nil), do: "((#{a}) DIV (#{b}))"
  def fun("modulo", [a, b], nil), do: "(#{a} % #{b})"
  def fun("log", [x], nil), do: "ln(#{x})"
  def fun("erfc", [x], nil), do: erfc(x)
  def fun("erf", [x], nil), do: "(1 - #{erfc(x)})"

  def fun("bitTest", [m, b], nil) do
    case Integer.parse(String.trim(b)) do
      {n, ""} -> "(bitand(#{m}, #{Bitwise.bsl(1, n)}) != 0)"
      _ -> "(bitand(bit_shift_right(#{m}, #{b}), 1) = 1)"
    end
  end

  def fun(n, [s, needle], nil)
      when n in ["positionCaseInsensitive", "positionCaseInsensitiveUTF8"],
      do: "locate(lower(#{needle}), lower(#{s}))"

  def fun(n, [s, needle], nil) when n in ["position", "positionUTF8"],
    do: "locate(#{needle}, #{s})"

  def fun("path", [u], nil), do: "parse_url(#{u}, 'PATH')"
  def fun("domain", [u], nil), do: "parse_url(#{u}, 'HOST')"

  def fun("extract", [s, re], nil) do
    case lit_text(re) do
      "'" <> body = l when is_binary(l) ->
        if String.contains?(body, "("),
          do: "regexp_extract(#{s}, #{re}, 1)",
          else: "regexp_extract(#{s}, #{lit("'(" <> String.slice(l, 1..-2//1) <> ")'")}, 1)"

      _ ->
        "regexp_extract(#{s}, #{re}, 1)"
    end
  end

  def fun(n, [s | keys], nil) when is_map_key(@json, n) and keys != [],
    do: "#{@json[n]}(#{s}, #{json_path(keys)})"

  def fun("JSONExtractString", [s], nil), do: D.json_string(s)
  def fun("JSONExtractKeys", [s], nil), do: "json_keys(#{s})"

  # parametric aggregates: name(params)(args)
  def fun(q, [x], [p]) when q in ["quantile", "quantileTDigest"],
    do: "percentile_approx(#{x}, #{p})"

  def fun("quantileExact", [x], [p]), do: "percentile(#{x}, #{p})"
  def fun("quantileIf", [x, c], [p]), do: "percentile_approx(if(#{c}, #{x}, NULL), #{p})"

  def fun(q, [x], ps) when q in ["quantiles", "quantilesExact"],
    do: D.quantiles(x, ps, nil, :exact)

  def fun("quantilesIf", [x, c], ps), do: D.quantiles(x, ps, c, :exact)
  def fun("quantileState", [x], [p]), do: "percentile_approx_state(#{x}, #{p})"

  def fun("quantileIfState", [x, c], [p]),
    do: "percentile_approx_state(if(#{c}, #{x}, NULL), #{p})"

  def fun(q, [s], [_]) when q in ["quantileMerge", "quantileIfMerge"],
    do: "percentile_approx_merge(#{s})"

  def fun(q, [x | c], ps) when q in ["quantilesState", "quantilesStateIf", "quantilesIfState"] do
    x = if c == [], do: x, else: "if(#{hd(c)}, #{x}, NULL)"
    "percentile_array_state(#{x}, [#{Enum.join(ps, ", ")}])"
  end

  def fun("quantilesMerge", [s], _), do: "percentile_array_merge(#{s})"
  def fun("groupArray", [x], [n]), do: "array_slice(collect_list(#{x}), 1, #{n})"
  def fun("groupUniqArray", [x], [n]), do: "array_slice(collect_set(#{x}), 1, #{n})"

  # shortcut: [verify] array_sort over structs on the pinned Doris (paths sort (ts, label) pairs)
  def fun("groupArraySorted", [x], [n]),
    do: "array_slice(array_sort(collect_list(#{x})), 1, #{n})"

  def fun("windowFunnel", conds, [w | _]), do: D.window_funnel(w, hd(conds), tl(conds))
  def fun("topK", [x], [n]), do: "topn_array(#{x}, #{n})"

  # a calendar step on a zoned value steps its zone's calendar
  def fun(name, [x, n], nil) when name in @calendar_steps do
    case peel(x, nil) do
      {_, nil} -> "#{@rename[name]}(#{x}, #{n})"
      {v, tz} -> zone(utc("#{@rename[name]}(#{local(v, tz)}, #{n})", tz), tz)
    end
  end

  def fun(name, args, nil) when is_map_key(@rename, name),
    do: "#{@rename[name]}(#{Enum.join(args, ", ")})"

  def fun("lagInFrame", args, nil), do: "lag(#{Enum.join(args, ", ")})"
  def fun("leadInFrame", args, nil), do: "lead(#{Enum.join(args, ", ")})"
  def fun(_name, _args, _params), do: nil

  defp list_items(text) do
    case items(String.trim(text)) do
      ["", {"[", inner, "]"}, ""] -> args(inner)
      _ -> nil
    end
  end

  defp json_path(keys) do
    vals = Enum.map(keys, &str_value/1)

    if Enum.any?(vals, &is_nil/1),
      do: "concat('$.', #{Enum.join(keys, ", '.', ")})",
      else: lit(D.lit("$." <> Enum.map_join(vals, ".", &~s("#{&1}"))))
  end
end
