defmodule Ket.Analytics.DuckDB.Compat do
  @moduledoc """
  The syntax half of DuckDB's ClickHouse shim (11 §3.4, as built #194). The query compilers write ClickHouse
  function names, which `priv/duckdb/compat.sql` defines as schema macros; the few ClickHouse forms a macro cannot
  express are rewritten here, on Ket's own statements only (never on a raw `duckdb` editor query):

    * parametric aggregates `quantile(0.5)(x)`, `quantilesIf(0.5, 0.9)(x, c)`, `groupUniqArray(10)(x)`, the
      `quantiles…State`/`…Merge` pairs (a state is the list of values) and `windowFunnel(w)(ts, c…)`;
    * JSON sub-columns `properties.a`, ``properties.`a%2Eb` `` (their text, `json_extract_string`; `toString(…)` of
      a missing path is `''` like ClickHouse's, `::Nullable(T)` a cast), keys unescaped as DuckDB stores them;
    * tuple elements `t.1`, `f(…).2`, `a[i].3` (`[n]`), `any(x)` (`any_value(x)`), `ARRAY JOIN e AS a` (a
      lateral `unnest`) and `… ORDER BY o LIMIT n BY k` (`QUALIFY row_number() …`);
    * `t FINAL` (keyed tables hold one row per key), the `-Merge` state reads of the merge tables
      (`uniqMerge(c)`, `argMaxMerge(c)`, … as `Ket.Analytics.Dialect.DuckDB.merge/2`) and `` `name` `` (`"name"`);
    * scalar `WITH expr AS name, …` (`split_scalars/1`: the backend evaluates them first and inlines literals).

  String literals, quoted identifiers and comments are masked before any rewrite, so their text never changes.
  """

  alias Ket.Analytics.Dialect.DuckDB, as: DuckDBDialect
  alias Ket.Analytics.DuckDB.Layout

  @parametric ~w(quantile quantiles quantileExact quantilesExact quantileIf quantilesIf quantileIfState
                 quantileIfMerge quantilesStateIf quantilesMerge groupUniqArray groupUniqArrayIf groupArray
                 groupArraySorted windowFunnel)

  @doc "Rewrites the ClickHouse syntax forms of a Ket statement into DuckDB's."
  @spec rewrite(String.t()) :: String.t()
  def rewrite(sql) do
    {masked, lits} = mask(sql)

    masked
    |> casts(lits)
    |> parametric()
    |> multi_lambdas()
    |> multi_ifs()
    |> maps()
    |> array_join()
    |> limit_by()
    |> json_paths()
    |> then(&Regex.replace(~r/\b([A-Za-z_][A-Za-z0-9_]*)\.(\d+)\b/, &1, "\\1[\\2]"))
    |> then(&Regex.replace(~r/([\])])\.(\d+)\b/, &1, "\\1[\\2]"))
    |> then(&Regex.replace(~r/(?<![\w.])any\(/, &1, "any_value("))
    |> extracts(lits)
    # ClickHouse's window `lagInFrame` over Ket's unbounded-preceding frames is `lag`
    |> then(&Regex.replace(~r/(?<![\w.])lagInFrame\(/, &1, "lag("))
    # a statement's trailing `SETTINGS k = v, …` (join_use_nulls: DuckDB's outer joins give NULLs anyway)
    |> then(
      &Regex.replace(
        ~r/\s+SETTINGS\s+\w+\s*=\s*[^,()\s]+(?:\s*,\s*\w+\s*=\s*[^,()\s]+)*\s*\z/,
        &1,
        "\n"
      )
    )
    # a bound interval length (`INTERVAL {n:UInt32} DAY`) needs parentheses in DuckDB
    |> then(&Regex.replace(~r/\bINTERVAL\s+(CAST\(\$\w+ AS \w+\))/, &1, "INTERVAL (\\1)"))
    # `now('UTC')`: the zone only names how ClickHouse shows the instant
    |> then(
      &Regex.replace(
        ~r/(?<![\w.])now\(\s*\x01\d+\x02\s*\)/,
        &1,
        "CAST(current_timestamp AS TIMESTAMP)"
      )
    )
    # ClickHouse's `log` is the natural logarithm (DuckDB's is base 10)
    |> then(&Regex.replace(~r/(?<![\w.])log\(/, &1, "ln("))
    |> merges()
    # keyed tables hold one row per key (11 §4.1): `t FINAL` is `t`
    |> then(&Regex.replace(~r/\s+FINAL\b/, &1, ""))
    |> unmask(escapes(lits))
    |> backticks()
  end

  # ClickHouse reads `\t` and `\n` in a string literal as the control characters; DuckDB has no escapes
  defp escapes(lits) do
    lits
    |> Tuple.to_list()
    |> Enum.map(fn
      "'" <> _ = lit -> lit |> String.replace("\\t", "\t") |> String.replace("\\n", "\n")
      other -> other
    end)
    |> List.to_tuple()
  end

  # `name` (ClickHouse) is "name" in DuckDB; strings, double-quoted names and comments stay as they are
  @quoted ~r/'(?:[^'\\]|\\.|'')*'|"(?:[^"]|"")*"|--[^\n]*|`((?:[^`]|``)+)`/

  defp backticks(sql) do
    Regex.replace(@quoted, sql, fn
      whole, "" ->
        whole

      _, name ->
        ~s(") <> (name |> String.replace("``", "`") |> String.replace(~s("), ~s(""))) <> ~s(")
    end)
  end

  # state reads of the merge tables (`-Merge` over AggregatingMergeTree columns) are the DuckDB layout's reads
  @merges %{
    "uniqMerge" => :uniq,
    "argMaxMerge" => :arg_max,
    "argMaxIfMerge" => :arg_max,
    "argMinMerge" => :arg_min,
    "argMinIfMerge" => :arg_min
  }

  defp merges(text) do
    Regex.replace(
      ~r/\b(uniqMerge|argMaxIfMerge|argMaxMerge|argMinIfMerge|argMinMerge)\(([\w.]+)\)/,
      text,
      fn
        _, f, col -> DuckDBDialect.merge(Map.fetch!(@merges, f), col)
      end
    )
  end

  # ---- masking ----

  @lit ~r/'(?:[^'\\]|\\.|'')*'|"(?:[^"]|"")*"|--[^\n]*/

  @doc false
  def mask(sql) do
    {parts, lits} =
      @lit
      |> Regex.split(sql, include_captures: true)
      |> Enum.with_index()
      |> Enum.map_reduce([], fn {part, i}, acc ->
        if rem(i, 2) == 1, do: {"\x01#{length(acc)}\x02", [part | acc]}, else: {part, acc}
      end)

    {IO.iodata_to_binary(parts), lits |> Enum.reverse() |> List.to_tuple()}
  end

  @doc false
  def unmask(text, lits),
    do: Regex.replace(~r/\x01(\d+)\x02/, text, fn _, i -> elem(lits, String.to_integer(i)) end)

  # ---- balanced scanning (masked text: only parentheses matter) ----

  # the index just past the `)` matching the `(` at `i`
  defp close(text, i), do: close(text, i + 1, 1)
  defp close(_text, i, 0), do: i

  defp close(text, i, depth) when i < byte_size(text) do
    case :binary.at(text, i) do
      ?( -> close(text, i + 1, depth + 1)
      ?) -> close(text, i + 1, depth - 1)
      _ -> close(text, i + 1, depth)
    end
  end

  defp close(_text, _i, _depth), do: raise(ArgumentError, "unbalanced parentheses in SQL")

  @doc false
  # top-level comma split of an argument list
  def args(text) do
    {last, acc, _} =
      for <<c <- text>>, reduce: {[], [], 0} do
        {cur, acc, d} ->
          case c do
            ?, when d == 0 ->
              {[], [cur |> Enum.reverse() |> to_string() |> String.trim() | acc], d}

            ?( ->
              {[c | cur], acc, d + 1}

            ?[ ->
              {[c | cur], acc, d + 1}

            ?) ->
              {[c | cur], acc, d - 1}

            ?] ->
              {[c | cur], acc, d - 1}

            _ ->
              {[c | cur], acc, d}
          end
      end

    [last |> Enum.reverse() |> to_string() |> String.trim() | acc]
    |> Enum.reverse()
    |> Enum.reject(&(&1 == ""))
  end

  # ---- parametric aggregates ----

  defp parametric(text) do
    re = ~r/\b(#{Enum.join(@parametric, "|")})\(/

    case Regex.run(re, text, return: :index) do
      nil ->
        text

      [{start, len}, {ns, nl}] ->
        name = binary_part(text, ns, nl)
        p_open = start + len - 1
        p_close = close(text, p_open)

        if p_close < byte_size(text) and :binary.at(text, p_close) == ?( do
          a_close = close(text, p_close)
          params = args(binary_part(text, p_open + 1, p_close - p_open - 2))
          inner = parametric(binary_part(text, p_close + 1, a_close - p_close - 2))
          call = aggregate(name, params, args(inner))

          binary_part(text, 0, start) <>
            call <> parametric(binary_part(text, a_close, byte_size(text) - a_close))
        else
          # a plain call (`groupArray(x)`): the macro handles it
          binary_part(text, 0, p_close) <>
            parametric(binary_part(text, p_close, byte_size(text) - p_close))
        end
    end
  end

  defp nulls(list, q), do: "coalesce(#{list}, list_resize([]::DOUBLE[], #{length(q)}))"

  defp qlist(q), do: "[" <> Enum.join(q, ", ") <> "]"

  defp exact(x, q) do
    n = "count(#{x})"

    "list_sort(list(#{x}) FILTER (WHERE #{x} IS NOT NULL))" <>
      "[CAST(least(floor((#{q}) * #{n}), #{n} - 1) AS BIGINT) + 1]"
  end

  defp qs([q]), do: q
  defp qs(list), do: "[" <> Enum.join(list, ", ") <> "]"

  defp aggregate("quantile", [q], [x]), do: "quantile_cont(#{x}, #{q})"
  # a group without values: one NULL per level (ClickHouse: nan)
  defp aggregate("quantiles", q, [x]), do: nulls("quantile_cont(#{x}, #{qlist(q)})", q)

  # ClickHouse's exact quantile is the sorted values' element at floor(level * n) (0-based): the upper median
  defp aggregate("quantileExact", [q], [x]), do: exact(x, q)

  defp aggregate("quantilesExact", q, [x]),
    do: nulls("[" <> Enum.map_join(q, ", ", &exact(x, &1)) <> "]", q)

  defp aggregate("quantileIf", [q], [x, c]), do: "quantile_cont(#{x}, #{q}) FILTER (WHERE #{c})"

  defp aggregate("quantilesIf", q, [x, c]),
    do: nulls("quantile_cont(#{x}, #{qlist(q)}) FILTER (WHERE #{c})", q)

  # a quantile state is the list of its values; the merge flattens the states of the group
  defp aggregate(state, _q, [x, c]) when state in ["quantileIfState", "quantilesStateIf"],
    do: "coalesce(list(#{x}) FILTER (WHERE (#{c}) AND #{x} IS NOT NULL), [])"

  defp aggregate("quantileIfMerge", q, [s]),
    do: "list_aggregate(flatten(list(#{s})), 'quantile_cont', #{qs(q)})"

  defp aggregate("quantilesMerge", q, [s]),
    do: nulls("list_aggregate(flatten(list(#{s})), 'quantile_cont', #{qlist(q)})", q)

  defp aggregate("groupUniqArray", [n], [x]),
    do: "coalesce(list_slice(list(DISTINCT #{x}) FILTER (WHERE #{x} IS NOT NULL), 1, #{n}), [])"

  defp aggregate("groupUniqArrayIf", [n], [x, c]),
    do:
      "coalesce(list_slice(list(DISTINCT #{x}) FILTER (WHERE (#{c}) AND #{x} IS NOT NULL), 1, #{n}), [])"

  defp aggregate("groupArray", [n], [x]),
    do: "coalesce(list_slice(list(#{x}) FILTER (WHERE #{x} IS NOT NULL), 1, #{n}), [])"

  defp aggregate("groupArraySorted", [n], [x]),
    do:
      "coalesce(list_slice(list(#{x} ORDER BY #{x}) FILTER (WHERE #{x} IS NOT NULL), 1, #{n}), [])"

  defp aggregate("windowFunnel", [w], [ts | conds]),
    do: DuckDBDialect.window_funnel_expr(w, ts, conds)

  defp aggregate(name, params, args),
    do:
      raise(
        ArgumentError,
        "no DuckDB form of #{name}(#{Enum.join(params, ", ")})(#{length(args)} args)"
      )

  # ---- lambdas over several arrays: `arrayMap((a, b) -> e, A, B)` ----

  @hof ~r/\b(arrayMap|arrayFilter|arrayExists|arrayCount|arraySum|arrayAll|arrayFirst)\(/
  @tuple_lambda ~r/\A\(\s*([A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)+)\s*\)\s*->\s*(.*)\z/s

  # DuckDB's lambdas take one list: the call runs over the indexes of the first array and the body reads every
  # array at that index
  defp multi_lambdas(text) do
    case Regex.run(@hof, text, return: :index) do
      nil ->
        text

      [{start, len}, {ns, nl}] ->
        name = binary_part(text, ns, nl)
        open = start + len - 1
        stop = close(text, open)
        inner = binary_part(text, open + 1, stop - open - 2)
        rest = binary_part(text, stop, byte_size(text) - stop)
        binary_part(text, 0, start) <> hof(name, inner) <> multi_lambdas(rest)
    end
  end

  # ClickHouse's `CAST(x, 'Type')` is `CAST(x AS <DuckDB type>)` (the type a masked literal)
  defp casts(text, lits) do
    case Regex.run(~r/\bCAST\(/i, text, return: :index) do
      nil ->
        text

      [{start, len}] ->
        open = start + len - 1
        stop = close(text, open)
        inner = text |> binary_part(open + 1, stop - open - 2) |> casts(lits)
        rest = binary_part(text, stop, byte_size(text) - stop)
        binary_part(text, 0, start) <> cast(inner, lits) <> casts(rest, lits)
    end
  end

  defp cast(inner, lits) do
    with [x, t] <- args(inner),
         [_, i] <- Regex.run(~r/\A\x01(\d+)\x02\z/, t),
         "'" <> quoted <- elem(lits, String.to_integer(i)) do
      cast_to(x, String.trim_trailing(quoted, "'"))
    else
      _ -> "CAST(" <> inner <> ")"
    end
  rescue
    # a type DuckDB has no name for: DuckDB reports the original text
    ArgumentError -> "CAST(" <> inner <> ")"
  end

  # a tuple type names no DuckDB type (a STRUCT needs field names): the value already has the positional shape
  defp cast_to(x, ch_type) do
    if String.contains?(ch_type, "Tuple("),
      do: x,
      else: "CAST(#{x} AS #{Layout.type(ch_type)})"
  end

  # ClickHouse's regex `extract(s, re)` returns the first group when `re` has one, else the match (DuckDB's
  # `extract` is `EXTRACT(part FROM t)`)
  defp extracts(text, lits) do
    case Regex.run(~r/(?<![\w.])extract\(/, text, return: :index) do
      nil ->
        text

      [{start, len}] ->
        open = start + len - 1
        stop = close(text, open)
        inner = text |> binary_part(open + 1, stop - open - 2) |> extracts(lits)
        rest = binary_part(text, stop, byte_size(text) - stop)
        group = if group?(inner, lits), do: ", 1", else: ""
        binary_part(text, 0, start) <> "regexp_extract(#{inner}#{group})" <> extracts(rest, lits)
    end
  end

  defp group?(inner, lits) do
    with [_, re] <- args(inner),
         [_, i] <- Regex.run(~r/\A\x01(\d+)\x02\z/, re) do
      Regex.match?(~r/(?<!\\)\((?!\?)/, elem(lits, String.to_integer(i)))
    else
      _ -> false
    end
  end

  # `multiIf(c1, v1, …, else)` of any length is a CASE
  defp multi_ifs(text) do
    case Regex.run(~r/\bmultiIf\(/, text, return: :index) do
      nil ->
        text

      [{start, len}] ->
        open = start + len - 1
        stop = close(text, open)
        parts = text |> binary_part(open + 1, stop - open - 2) |> multi_ifs() |> args()
        rest = binary_part(text, stop, byte_size(text) - stop)
        {pairs, [default]} = Enum.split(parts, length(parts) - 1)

        whens =
          pairs
          |> Enum.chunk_every(2)
          |> Enum.map_join(" ", fn [c, v] -> "WHEN #{c} THEN #{v}" end)

        binary_part(text, 0, start) <> "(CASE #{whens} ELSE #{default} END)" <> multi_ifs(rest)
    end
  end

  # ClickHouse's `map(k1, v1, k2, v2, …)` is DuckDB's `map([k1, k2, …], [v1, v2, …])`
  defp maps(text) do
    case Regex.run(~r/(?<![\w.])map\((?!\s*\))/, text, return: :index) do
      nil ->
        text

      [{start, len}] ->
        open = start + len - 1
        stop = close(text, open)
        parts = text |> binary_part(open + 1, stop - open - 2) |> maps() |> args()
        rest = binary_part(text, stop, byte_size(text) - stop)
        pairs = Enum.chunk_every(parts, 2)
        keys = Enum.map_join(pairs, ", ", &hd/1)
        vals = Enum.map_join(pairs, ", ", &List.last/1)
        binary_part(text, 0, start) <> "map([#{keys}], [#{vals}])" <> maps(rest)
    end
  end

  defp hof(name, inner) do
    with [f | [_, _ | _] = arrays] <- args(inner),
         [_, ps, body] <- Regex.run(@tuple_lambda, f),
         names = ps |> String.split(",") |> Enum.map(&String.trim/1),
         true <- length(names) == length(arrays) do
      zip_call(name, names, multi_lambdas(body), Enum.map(arrays, &multi_lambdas/1))
    else
      _ -> name <> "(" <> multi_lambdas(inner) <> ")"
    end
  end

  defp zip_call(name, names, body, [first | _] = arrays) do
    k = "__k#{:erlang.phash2({names, body, arrays})}"

    body =
      names
      |> Enum.zip(arrays)
      |> Enum.reduce(body, fn {n, a}, b ->
        Regex.replace(~r/(?<![\w.$])#{n}(?![\w(])/, b, "(#{a})[#{k}]")
      end)

    idx = "range(1, len(#{first}) + 1)"
    each = "lambda #{k}: #{body}"

    case name do
      "arrayMap" ->
        "list_transform(#{idx}, #{each})"

      "arrayFilter" ->
        "list_transform(list_filter(#{idx}, #{each}), lambda #{k}: (#{first})[#{k}])"

      "arrayExists" ->
        "(len(list_filter(#{idx}, #{each})) > 0)"

      "arrayCount" ->
        "len(list_filter(#{idx}, #{each}))"

      "arraySum" ->
        "coalesce(list_sum(list_transform(#{idx}, #{each})), 0)"

      "arrayAll" ->
        "(len(list_filter(#{idx}, lambda #{k}: NOT (#{body}))) = 0)"

      "arrayFirst" ->
        "(#{first})[list_filter(#{idx}, #{each})[1]]"
    end
  end

  # ---- ARRAY JOIN e AS a ----

  defp array_join(text) do
    case Regex.run(~r/\bARRAY JOIN\s+/, text, return: :index) do
      nil ->
        text

      [{start, len}] ->
        from = start + len
        {expr, alias_name, stop} = until_as(text, from, from, 0)
        rest = binary_part(text, stop, byte_size(text) - stop)

        binary_part(text, 0, start) <>
          "CROSS JOIN unnest(#{expr}) AS _aj_#{alias_name}(#{alias_name})" <> array_join(rest)
    end
  end

  # the expression up to ` AS <alias>` at depth 0
  defp until_as(text, from, i, depth) do
    rest = binary_part(text, i, byte_size(text) - i)

    case {depth, Regex.run(~r/\A\s+AS\s+([A-Za-z_]\w*)/, rest)} do
      {0, [whole, name]} ->
        {String.trim(binary_part(text, from, i - from)), name, i + byte_size(whole)}

      _ ->
        case :binary.at(text, i) do
          c when c in [?(, ?[] -> until_as(text, from, i + 1, depth + 1)
          c when c in [?), ?]] -> until_as(text, from, i + 1, depth - 1)
          _ -> until_as(text, from, i + 1, depth)
        end
    end
  end

  # ---- ORDER BY o LIMIT n BY k ----

  defp limit_by(text) do
    case Regex.run(~r/\bLIMIT\s+(\d+|CAST\(\$\w+ AS \w+\))\s+BY\s+/, text, return: :index) do
      nil ->
        text

      [{start, len}, {ns, nl}] ->
        n = binary_part(text, ns, nl)
        k_from = start + len
        k_to = clause_end(text, k_from, 0)
        keys = text |> binary_part(k_from, k_to - k_from) |> String.trim()
        head = binary_part(text, 0, start)
        tail = binary_part(text, k_to, byte_size(text) - k_to)

        {head, order} = last_order(head)

        over =
          if order, do: "PARTITION BY #{keys} ORDER BY #{order}", else: "PARTITION BY #{keys}"

        qualify = "QUALIFY row_number() OVER (#{over}) <= #{n}"
        ordered = if order, do: " ORDER BY #{order}", else: ""

        limit_by(head <> qualify <> ordered <> " " <> tail)
    end
  end

  # the end of a clause: a `)` closing the enclosing level, or a top-level LIMIT / UNION / SETTINGS
  defp clause_end(text, i, depth) when i < byte_size(text) do
    c = :binary.at(text, i)
    rest = binary_part(text, i, byte_size(text) - i)

    cond do
      depth == 0 and c == ?) -> i
      depth == 0 and Regex.match?(~r/\A\s(LIMIT|UNION|SETTINGS|FORMAT)\b/, rest) -> i
      c == ?( -> clause_end(text, i + 1, depth + 1)
      c == ?) -> clause_end(text, i + 1, depth - 1)
      true -> clause_end(text, i + 1, depth)
    end
  end

  defp clause_end(text, _i, _depth), do: byte_size(text)

  # the last `ORDER BY` of the query level that ends `head`: `{head before it, its expression}`
  defp last_order(head) do
    ~r/\bORDER BY\s+/
    |> Regex.scan(head, return: :index)
    |> Enum.reverse()
    |> Enum.find_value({head, nil}, fn [{os, ol}] ->
      expr = binary_part(head, os + ol, byte_size(head) - os - ol)
      if level?(expr), do: {binary_part(head, 0, os), String.trim(expr)}
    end)
  end

  # parentheses balance and never close past the start
  defp level?(text) do
    Enum.reduce_while(:binary.bin_to_list(text), 0, fn
      ?(, d -> {:cont, d + 1}
      ?), 0 -> {:halt, :closed}
      ?), d -> {:cont, d - 1}
      _, d -> {:cont, d}
    end) == 0
  end

  # ---- JSON sub-columns ----

  # properties.a, e.properties.a and KetQL's quoted form (`events`.`properties`.`a`)
  @path ~S"((?:(?:`\w+`|\w+)\.)?(?:`properties`|properties))((?:\.(?:`[^`]+`|[A-Za-z_$][\w$]*))+)"

  @json_casts %{
    "String" => "VARCHAR",
    "Float64" => "DOUBLE",
    "Bool" => "BOOLEAN",
    "DateTime64(3)" => "TIMESTAMP"
  }

  defp json_paths(text) do
    text
    # ClickHouse's toString of a missing (or JSON null) path is ''
    |> then(
      &Regex.replace(~r/\btoString\(#{@path}\)/, &1, fn _, col, p ->
        "coalesce(#{json_text(col, p)}, '')"
      end)
    )
    |> then(
      &Regex.replace(~r/#{@path}::Nullable\((\w+)\)/, &1, fn
        _, col, p, "String" -> json_text(col, p)
        _, col, p, _num -> "TRY_CAST(#{json_text(col, p)} AS DOUBLE)"
      end)
    )
    # KetQL's typed reads (`:prop_types`)
    |> then(
      &Regex.replace(~r/#{@path}::(String|Float64|Bool|DateTime64\(3\))/, &1, fn _, col, p, t ->
        "TRY_CAST(#{json_text(col, p)} AS #{Map.fetch!(@json_casts, t)})"
      end)
    )
    # a bare path is ClickHouse's Dynamic: its text here (strings unquoted, like ClickHouse shows them)
    |> then(&Regex.replace(~r/(?<![\w.])#{@path}/, &1, fn _, col, p -> json_text(col, p) end))
  end

  defp json_text(col, p), do: "json_extract_string(#{col}, #{json_path(p)})"

  defp json_path(p) do
    keys =
      ~r/\.(?:`([^`]+)`|([A-Za-z_$][\w$]*))/
      |> Regex.scan(p)
      |> Enum.map(fn
        [_, quoted] -> String.replace(quoted, "%2E", ".")
        [_, "", bare] -> bare
      end)

    # keys passed `Ket.Query.Prop`'s whitelist (no quotes); `'` is doubled anyway for the SQL literal
    "'$" <> Enum.map_join(keys, &(".\"" <> String.replace(&1, "'", "''") <> "\"")) <> "'"
  end

  # ---- scalar WITH ----

  @doc """
  Splits a leading `WITH expr AS name, …` list off a statement: `{:ok, select, names, template}` where `select`
  evaluates every scalar in one row (later ones may use earlier names, DuckDB's lateral aliases) and
  `template.(values)` is the rest of the statement with each name replaced by its value's SQL literal; `:none`
  when the statement starts with no scalar.
  """
  @spec split_scalars(String.t()) ::
          :none | {:ok, String.t(), [String.t()], (map -> String.t())}
  def split_scalars(sql) do
    {masked, lits} = mask(sql)
    masked = hoist(masked, 0, [])

    with [_, pre] <- Regex.run(~r/\A(\s*WITH\s+)/, masked),
         {items, rest} <- with_items(masked, byte_size(pre)),
         {scalars, ctes} <- Enum.split_with(items, &scalar?/1),
         [_ | _] <- scalars do
      pairs = for item <- scalars, do: scalar(item)
      names = Enum.map(pairs, &elem(&1, 1))
      select = "SELECT " <> Enum.map_join(pairs, ", ", fn {e, n} -> "#{e} AS #{n}" end)
      body = with_body(ctes, rest)
      re = ~r/(?<![\w.$])(#{Enum.join(names, "|")})(?![\w(])/
      {:ok, unmask(select, lits), names, &fill(&1, re, body, lits)}
    else
      _ -> :none
    end
  end

  defp fill(values, re, body, lits),
    do: re |> Regex.replace(body, fn _, name -> Map.fetch!(values, name) end) |> unmask(lits)

  defp with_body([], rest), do: rest
  defp with_body(ctes, rest), do: "WITH " <> Enum.join(ctes, ",\n") <> "\n" <> rest

  # scalar WITHs of a subquery (`… FROM (WITH now() AS t SELECT …)`, a compiled insight inside a cohort's INSERT)
  # move to the statement's own WITH, in order and before its own scalars, so they are evaluated once like those
  defp hoist(text, from, acc) do
    case Regex.run(~r/\(\s*WITH\s+/, binary_part(text, from, byte_size(text) - from),
           return: :index
         ) do
      nil ->
        prepend(text, Enum.reverse(acc))

      [{rel, len}] ->
        open = from + rel
        hoist_at(text, open, close(text, open), len, acc)
    end
  end

  defp hoist_at(text, open, stop, len, acc) do
    inner = binary_part(text, open + 1, stop - open - 2)

    with {items, rest} <- with_items(inner, len - 1),
         {[_ | _] = scalars, ctes} <- Enum.split_with(items, &scalar?/1) do
      text =
        binary_part(text, 0, open + 1) <>
          with_body(ctes, rest) <> binary_part(text, stop - 1, byte_size(text) - stop + 1)

      hoist(text, open + 1, Enum.reverse(scalars) ++ acc)
    else
      _ -> hoist(text, open + 1, acc)
    end
  end

  defp prepend(text, []), do: text

  defp prepend(text, scalars) do
    list = Enum.join(scalars, ",\n     ")

    case Regex.run(~r/\A\s*WITH\s+/, text) do
      [pre] ->
        "WITH " <>
          list <>
          ",\n     " <> binary_part(text, byte_size(pre), byte_size(text) - byte_size(pre))

      nil ->
        "WITH " <> list <> "\n" <> text
    end
  end

  defp scalar?(item),
    do: not Regex.match?(~r/\A\s*[A-Za-z_]\w*\s+AS\s+(MATERIALIZED\s+)?\(/is, item)

  defp scalar(item) do
    [_, e, n] = Regex.run(~r/\A\s*(.*?)\s+AS\s+([A-Za-z_]\w*)\s*\z/s, item)
    {e, n}
  end

  # the comma-separated items of a WITH list and the statement after it (from its top-level SELECT)
  defp with_items(text, i), do: with_items(text, i, i, 0, [])

  defp with_items(text, from, i, depth, acc) when i < byte_size(text) do
    c = :binary.at(text, i)

    cond do
      depth == 0 and c == ?, ->
        with_items(text, i + 1, i + 1, 0, [binary_part(text, from, i - from) | acc])

      depth == 0 and select_at?(text, i) ->
        items = Enum.reverse([binary_part(text, from, i - from) | acc])
        {Enum.map(items, &String.trim/1), binary_part(text, i, byte_size(text) - i)}

      c == ?( ->
        with_items(text, from, i + 1, depth + 1, acc)

      c == ?) ->
        with_items(text, from, i + 1, depth - 1, acc)

      true ->
        with_items(text, from, i + 1, depth, acc)
    end
  end

  defp with_items(_text, _from, _i, _depth, _acc), do: :error

  defp select_at?(text, i) do
    (i == 0 or not word?(:binary.at(text, i - 1))) and
      binary_part(text, i, min(7, byte_size(text) - i)) |> String.upcase() |> select_word?()
  end

  defp select_word?(<<"SELECT", c>>), do: not word?(c)
  defp select_word?("SELECT"), do: true
  defp select_word?(_), do: false

  defp word?(c), do: c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_

  @doc "The SQL literal of a decoded DuckDB value (a scalar `WITH` value)."
  @spec literal(term) :: String.t()
  def literal(nil), do: "NULL"
  def literal(true), do: "true"
  def literal(false), do: "false"
  def literal(i) when is_integer(i), do: Integer.to_string(i)
  def literal(:infinity), do: "CAST('inf' AS DOUBLE)"
  def literal(:negative_infinity), do: "CAST('-inf' AS DOUBLE)"
  def literal(:nan), do: "CAST('nan' AS DOUBLE)"
  def literal(f) when is_float(f), do: "CAST(#{:erlang.float_to_binary(f, [:short])} AS DOUBLE)"

  def literal(%DateTime{} = d),
    do: "TIMESTAMP '" <> (d |> DateTime.to_naive() |> NaiveDateTime.to_iso8601()) <> "'"

  def literal(%Date{} = d), do: "DATE '" <> Date.to_iso8601(d) <> "'"
  def literal(s) when is_binary(s), do: "'" <> String.replace(s, "'", "''") <> "'"
  def literal(l) when is_list(l), do: "[" <> Enum.map_join(l, ", ", &literal/1) <> "]"
end
