defmodule Ket.Query.Builder.Expr do
  @moduledoc """
  The expression layer of the visual query builder (15 §7.4): KetQL tokens (`Ket.Query.KetQL.Lexer`) parsed into a
  small AST and printed back in one canonical form, so `print(parse(print(ast)))` is `print(ast)`.

  KetQL itself passes expressions through untouched (the lexer and bracket tree are its only parse); the builder
  needs the structure to map a query onto its state, so this parser covers the expression forms the builder writes
  and the common neighbours it can map (`count(DISTINCT x)`, `<>`, `==`). Anything else (CASE, window functions,
  casts, lambdas, subqueries in expressions, LIKE) throws `{:unfit, message, position}`: the query stays in the SQL
  tab with that reason.

  Nodes (the second element is the byte offset in the source; 0 for built nodes):

      {:num, p, text} {:str, p, value} {:bool, p, boolean} {:null, p} {:col, p, [name]} {:star, p}
      {:call, p, name, args} {:pcall, p, name, params, args} {:bin, p, op, l, r} {:not, p, e} {:neg, p, e}
      {:in, p, e, items, negated?} {:between, p, e, a, b} {:null?, p, e, negated?} {:array, p, items}
      {:interval, p, n, unit} {:var, p, name}

  Binary operators are `OR AND = != < <= > >= + - * / %`; every compound operand prints in parentheses.
  """
  alias Ket.Query.KetQL.Lexer

  @vars ~w(date_from date_to filters)
  @cmp %{
    "=" => "=",
    "==" => "=",
    "!=" => "!=",
    "<>" => "!=",
    "<" => "<",
    "<=" => "<=",
    ">" => ">",
    ">=" => ">="
  }
  @word ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @member ~r/\A\$[A-Za-z0-9_]+\z/
  # words that end an expression or start a clause: never a bare column name
  @keywords ~w(SELECT FROM WHERE GROUP BY HAVING ORDER LIMIT OFFSET AS ASC DESC AND OR NOT IN IS NULL BETWEEN LIKE
    ILIKE JOIN LEFT RIGHT INNER OUTER FULL CROSS ON USING UNION WITH DISTINCT CASE WHEN THEN ELSE END INTERVAL TRUE
    FALSE OVER SETTINGS PREWHERE QUALIFY WINDOW FORMAT ARRAY SAMPLE FINAL INTO EXCEPT INTERSECT ALL ANY GLOBAL)
  @units ~w(SECOND MINUTE HOUR DAY WEEK MONTH QUARTER YEAR)

  @type ast :: tuple

  @doc "Tokens of `src` without whitespace, brackets nested; `{:error, message, position}` on a lexer error."
  @spec tokens(String.t()) :: {:ok, list} | {:error, String.t(), non_neg_integer}
  def tokens(src) do
    with {:ok, toks} <- Lexer.tokens(src, "ketql"),
         {:ok, tree} <- Lexer.tree(toks),
         do: {:ok, strip(tree)}
  end

  defp strip(toks), do: for(t <- toks, not match?({:ws, _, _, _}, t), do: strip_group(t))

  defp strip_group({:group, o, ch, c}), do: {:group, o, strip(ch), c}
  defp strip_group(t), do: t

  @doc "Parses `src` as one expression (a formula); `{:error, message, position}` when it is not one."
  @spec parse_string(String.t()) :: {:ok, ast} | {:error, String.t(), non_neg_integer}
  def parse_string(src) do
    with {:ok, toks} <- tokens(src), do: {:ok, parse_all(toks, byte_size(src))}
  catch
    {:unfit, msg, p} -> {:error, msg, p}
  end

  @doc "Parses all of `toks` as one expression; throws `{:unfit, message, position}`."
  @spec parse_all(list, non_neg_integer) :: ast
  def parse_all([], at), do: unfit("expected an expression", at)

  def parse_all(toks, _at) do
    case parse(toks) do
      {e, []} -> e
      {_, [t | _]} -> unfit("unexpected #{show(t)}", pos(t))
    end
  end

  @doc "Parses the longest expression at the head of `toks`: `{ast, rest}`."
  @spec parse(list) :: {ast, list}
  def parse(toks), do: left(toks, &and_/1, &kw_op(&1, "OR"))

  defp and_(toks), do: left(toks, &not_/1, &kw_op(&1, "AND"))

  defp not_([t | rest] = toks) do
    if kw?(t, "NOT") do
      {e, rest} = not_(rest)
      {{:not, pos(t), e}, rest}
    else
      cmp(toks)
    end
  end

  defp not_([]), do: unfit("expected an expression", 0)

  defp cmp(toks) do
    {l, rest} = add(toks)
    cmp_tail(l, rest)
  end

  defp cmp_tail(l, [{:op, o, _, _} | rest]) when is_map_key(@cmp, o) do
    {r, rest} = add(rest)
    {{:bin, pos(l), @cmp[o], l, r}, rest}
  end

  defp cmp_tail(l, [t | rest] = toks) do
    cond do
      kw?(t, "NOT") -> negated(l, rest, t)
      kw?(t, "IN") -> in_list(l, rest, false, t)
      kw?(t, "BETWEEN") -> between(l, rest)
      kw?(t, "IS") -> null_test(l, rest, t)
      kw?(t, "LIKE") or kw?(t, "ILIKE") -> unfit("Uses LIKE", pos(t))
      true -> {l, toks}
    end
  end

  defp cmp_tail(l, []), do: {l, []}

  defp negated(l, [t | rest], _not) do
    cond do
      kw?(t, "IN") -> in_list(l, rest, true, t)
      kw?(t, "LIKE") or kw?(t, "ILIKE") -> unfit("Uses LIKE", pos(t))
      true -> unfit("Uses NOT #{show(t)}", pos(t))
    end
  end

  defp negated(_l, [], n), do: unfit("expected IN after NOT", pos(n))

  defp in_list(l, [{:group, {:op, "(", p, _}, ch, _} | rest], neg, _t) do
    if ch != [] and kw?(hd(ch), "SELECT"), do: unfit("Uses a subquery", p)
    {{:in, pos(l), l, list(ch, p), neg}, rest}
  end

  defp in_list(_l, _rest, _neg, t), do: unfit("expected a list after IN", pos(t))

  defp between(l, rest) do
    {a, rest} = add(rest)

    case rest do
      [t | rest] ->
        if kw?(t, "AND") do
          {b, rest} = add(rest)
          {{:between, pos(l), l, a, b}, rest}
        else
          unfit("expected AND in BETWEEN", pos(t))
        end

      [] ->
        unfit("expected AND in BETWEEN", pos(l))
    end
  end

  defp null_test(l, rest, t) do
    case rest do
      [n | rest2] ->
        cond do
          kw?(n, "NULL") ->
            {{:null?, pos(l), l, false}, rest2}

          kw?(n, "NOT") and match?([_ | _], rest2) and kw?(hd(rest2), "NULL") ->
            {{:null?, pos(l), l, true}, tl(rest2)}

          true ->
            unfit("expected NULL after IS", pos(n))
        end

      [] ->
        unfit("expected NULL after IS", pos(t))
    end
  end

  defp add(toks), do: left(toks, &mul/1, &sym_op(&1, ["+", "-"]))
  defp mul(toks), do: left(toks, &unary/1, &sym_op(&1, ["*", "/", "%"]))

  defp unary([{:op, "-", p, _} | rest]) do
    {e, rest} = unary(rest)
    {{:neg, p, e}, rest}
  end

  defp unary(toks) do
    {e, rest} = primary(toks)

    case rest do
      [{:op, o, p, _} | _] when o in ["::", "->", "."] -> unfit("Uses #{o}", p)
      [{:group, {:op, "[", p, _}, _, _} | _] -> unfit("Uses an element access", p)
      _ -> {e, rest}
    end
  end

  defp left(toks, next, match) do
    {l, rest} = next.(toks)
    left_more(l, rest, next, match)
  end

  defp left_more(l, [t | rest] = toks, next, match) do
    case match.(t) do
      nil ->
        {l, toks}

      op ->
        {r, rest} = next.(rest)
        left_more({:bin, pos(l), op, l, r}, rest, next, match)
    end
  end

  defp left_more(l, [], _next, _match), do: {l, []}

  defp kw_op(t, word), do: if(kw?(t, word), do: word)

  defp sym_op({:op, o, _, _}, ops), do: if(o in ops, do: o)
  defp sym_op(_, _), do: nil

  # ---- primaries ----

  defp primary([{:number, text, p, _} | rest]), do: {{:num, p, text}, rest}

  defp primary([{:string, text, p, _} | rest]),
    do: {{:str, p, Lexer.unescape(binary_part(text, 1, byte_size(text) - 2), ?')}, rest}

  defp primary([{:param, _, p, {name, nil}} | rest]) when name in @vars,
    do: {{:var, p, name}, rest}

  defp primary([{:param, _, p, _} | _]), do: unfit("Uses a query parameter", p)
  defp primary([{:op, "*", p, _} | rest]), do: {{:star, p}, rest}

  defp primary([{:group, {:op, "(", p, _}, ch, _} | rest]) do
    if ch != [] and kw?(hd(ch), "SELECT"), do: unfit("Uses a subquery", p)

    case list(ch, p) do
      [e] -> {e, rest}
      _ -> unfit("Uses a tuple", p)
    end
  end

  defp primary([{:group, {:op, "[", p, _}, ch, _} | rest]), do: {{:array, p, list(ch, p)}, rest}
  defp primary([{:path, _, _, _} = t | rest]), do: path(t, rest)
  defp primary([t | _]), do: unfit("unexpected #{show(t)}", pos(t))
  defp primary([]), do: unfit("expected an expression", 0)

  defp path({:path, _, p, parts} = t, rest) do
    word = keyword(t)

    cond do
      word == "TRUE" -> {{:bool, p, true}, rest}
      word == "FALSE" -> {{:bool, p, false}, rest}
      word == "NULL" -> {{:null, p}, rest}
      word == "INTERVAL" -> interval(p, rest)
      word == "CASE" -> unfit("Uses CASE", p)
      word in @keywords -> unfit("expected an expression before #{word}", p)
      match?([{:group, {:op, "(", _, _}, _, _} | _], rest) -> fn_call(t, rest)
      true -> {{:col, p, Enum.map(parts, &elem(&1, 0))}, rest}
    end
  end

  defp interval(p, [{:number, n, _, _}, u | rest]) do
    unit = keyword(u)

    if unit in @units and Regex.match?(~r/\A\d+\z/, n),
      do: {{:interval, p, n, unit}, rest},
      else: unfit("Uses an INTERVAL the builder cannot read", p)
  end

  defp interval(p, _), do: unfit("Uses an INTERVAL the builder cannot read", p)

  defp fn_call({:path, _, p, [{name, false, _}]}, [{:group, _, args, _} | rest]) do
    # ClickHouse reads these case-insensitively (COUNT(), Sum(x))
    lower = String.downcase(name)
    name = if lower in ~w(count sum avg min max), do: lower, else: name

    case rest do
      [{:group, {:op, "(", _, _}, args2, _} | rest2] ->
        {{:pcall, p, name, list(args, p), list(args2, p)}, rest2} |> no_over()

      _ ->
        {distinct(name, args, p), rest} |> no_over()
    end
  end

  defp fn_call({:path, _, p, _}, _), do: unfit("Uses a qualified function name", p)

  # `count(DISTINCT x)` is the builder's distinct count
  defp distinct(name, [d | args], p) do
    cond do
      not kw?(d, "DISTINCT") -> {:call, p, name, list([d | args], p)}
      String.downcase(name) == "count" -> {:call, p, "uniqExact", list(args, p)}
      true -> unfit("Uses DISTINCT inside #{name}", p)
    end
  end

  defp distinct(name, [], p), do: {:call, p, name, []}

  defp no_over({e, [t | _] = rest}) do
    if kw?(t, "OVER"), do: unfit("Uses a window function", pos(t)), else: {e, rest}
  end

  defp no_over(res), do: res

  # comma-separated expressions of a bracket group
  defp list([], _p), do: []

  defp list(toks, p) do
    {e, rest} = parse(toks)

    case rest do
      [] -> [e]
      [{:op, ",", _, _} | more] -> [e | list(more, p)]
      [t | _] -> unfit("unexpected #{show(t)}", pos(t))
    end
  end

  # ---- token helpers ----

  @doc "The upper-cased word of an unquoted one-part path, else nil."
  @spec keyword(term) :: String.t() | nil
  def keyword({:path, _, _, [{n, false, _}]}), do: String.upcase(n)
  def keyword(_), do: nil

  @doc "Whether token `t` is the unquoted keyword `word`."
  def kw?(t, word), do: keyword(t) == word

  @doc "A token's or node's byte offset."
  def pos({:group, open, _, _}), do: pos(open)
  def pos(t) when is_tuple(t), do: elem(t, 1) |> pos_value(t)
  def pos(_), do: 0

  defp pos_value(p, _t) when is_integer(p), do: p
  defp pos_value(_, t) when tuple_size(t) >= 3 and is_integer(elem(t, 2)), do: elem(t, 2)
  defp pos_value(_, _), do: 0

  defp show({:group, {:op, o, _, _}, _, _}), do: o
  defp show({:path, _, _, parts}), do: Enum.map_join(parts, ".", &elem(&1, 0))
  defp show({_, text, _, _}) when is_binary(text), do: text
  defp show(_), do: "token"

  @doc false
  def unfit(msg, p), do: throw({:unfit, msg, p})

  # ---- printing ----

  @doc "The canonical text of `ast`."
  @spec print(ast) :: String.t()
  def print({:num, _, t}), do: t
  def print({:str, _, v}), do: lit(v)
  def print({:bool, _, b}), do: if(b, do: "true", else: "false")
  def print({:null, _}), do: "NULL"
  def print({:star, _}), do: "*"
  def print({:col, _, names}), do: Enum.map_join(Enum.with_index(names), ".", &ident/1)
  def print({:call, _, n, args}), do: n <> "(" <> join(args) <> ")"
  def print({:pcall, _, n, ps, args}), do: n <> "(" <> join(ps) <> ")(" <> join(args) <> ")"
  def print({:bin, _, op, l, r}), do: operand(l) <> " " <> op <> " " <> operand(r)
  def print({:not, _, e}), do: "NOT " <> operand(e)
  def print({:neg, _, {:neg, _, _} = e}), do: "-(" <> print(e) <> ")"
  def print({:neg, _, e}), do: "-" <> operand(e)

  def print({:in, _, e, items, neg}),
    do: operand(e) <> if(neg, do: " NOT IN (", else: " IN (") <> join(items) <> ")"

  def print({:between, _, e, a, b}),
    do: operand(e) <> " BETWEEN " <> operand(a) <> " AND " <> operand(b)

  def print({:null?, _, e, neg}), do: operand(e) <> if(neg, do: " IS NOT NULL", else: " IS NULL")
  def print({:array, _, items}), do: "[" <> join(items) <> "]"
  def print({:interval, _, n, u}), do: "INTERVAL " <> n <> " " <> u
  def print({:var, _, n}), do: "{" <> n <> "}"

  @doc "`print/1`, in parentheses when `ast` is compound."
  def operand(e) when elem(e, 0) in [:bin, :not, :in, :between, :null?],
    do: "(" <> print(e) <> ")"

  def operand(e), do: print(e)

  defp join(items), do: Enum.map_join(items, ", ", &print/1)

  @doc "A string literal (doubled quotes, escaped backslashes: ClickHouse's reading)."
  @spec lit(String.t()) :: String.t()
  # shortcut: a backslash prints as `\\` (ClickHouse); DuckDB reads it as two characters. Upgrade if values with
  # backslashes (regexes) must match across backends.
  def lit(v), do: "'" <> (v |> String.replace("\\", "\\\\") |> String.replace("'", "''")) <> "'"

  @doc "An identifier: bare when it is a plain word and no keyword, else in backticks."
  @spec ident(String.t() | {String.t(), non_neg_integer}) :: String.t()
  def ident({name, i}) do
    if i > 0 and Regex.match?(@member, name), do: name, else: ident(name)
  end

  def ident(name) do
    if Regex.match?(@word, name) and String.upcase(name) not in @keywords,
      do: name,
      else: "`" <> (name |> String.replace("\\", "\\\\") |> String.replace("`", "\\`")) <> "`"
  end

  @doc "A JSON number as literal text."
  @spec num(number) :: String.t()
  def num(n) when is_integer(n), do: Integer.to_string(n)
  def num(n) when is_float(n), do: :erlang.float_to_binary(n, [:short])

  @doc "A literal node for a JSON value."
  def value(v) when is_binary(v), do: {:str, 0, v}
  def value(v) when is_boolean(v), do: {:bool, 0, v}
  def value(v) when is_number(v) and v < 0, do: {:neg, 0, {:num, 0, num(-v)}}
  def value(v) when is_number(v), do: {:num, 0, num(v)}

  @doc "The JSON value of a literal node, or `:error`."
  def literal({:str, _, v}), do: {:ok, v}
  def literal({:bool, _, b}), do: {:ok, b}
  def literal({:num, _, t}), do: {:ok, number(t)}
  def literal({:neg, _, {:num, _, t}}), do: {:ok, -number(t)}
  def literal(_), do: :error

  defp number(t) do
    case Integer.parse(t) do
      {i, ""} ->
        i

      _ ->
        case Float.parse(t) do
          {f, ""} -> f
          _ -> unfit("Uses a number the builder cannot read", 0)
        end
    end
  end

  @doc "A call node."
  def call(name, args), do: {:call, 0, name, args}
end
