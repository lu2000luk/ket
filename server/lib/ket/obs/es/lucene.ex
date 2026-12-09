defmodule Ket.Obs.ES.Lucene do
  @moduledoc """
  The Lucene query string subset of `query_string` (21 §5.3.5) as an AST: `field:value`, bare terms (the
  index's default fields), `"phrases"`, wildcards `*` and `?`, ranges `[a TO b]`, `{a TO b}` (mixed brackets
  too, `*` for open ends), comparisons `field:>=5`, grouped values `field:(a OR b)`, `_exists_:field`, `AND`/`&&`,
  `OR`/`||`, `NOT`/`!`/`-`, `+` and parentheses. Between two clauses without an operator the default operator
  applies; `AND` binds tighter than `OR`.

  AST: `{:and, a, b}`, `{:or, a, b}`, `{:not, a}`, `:all`, `{:exists, field}`, `{:term, field | nil, text,
  wildcard?}`, `{:phrase, field | nil, text}`, `{:range, field | nil, {lo, lo_incl?}, {hi, hi_incl?}}` (`nil`
  for an open end).
  """

  @doc "Parses a query string; `{:ok, ast}` or `{:error, message}`."
  @spec parse(String.t(), :or | :and) :: {:ok, term()} | {:error, String.t()}
  def parse(q, default_op \\ :or) when is_binary(q) do
    toks = lex(q, [])

    case or_expr(toks, default_op) do
      {ast, []} -> {:ok, ast}
      {_ast, [t | _]} -> {:error, "unexpected #{inspect(t)}"}
    end
  catch
    {:lucene, msg} -> {:error, msg}
  end

  # ---- lexer ----

  defp lex("", acc), do: Enum.reverse(acc)
  defp lex(<<c, rest::binary>>, acc) when c in [?\s, ?\t, ?\n, ?\r], do: lex(rest, acc)
  defp lex("&&" <> rest, acc), do: lex(rest, [:and | acc])
  defp lex("||" <> rest, acc), do: lex(rest, [:or | acc])
  defp lex("(" <> rest, acc), do: lex(rest, [:lparen | acc])
  defp lex(")" <> rest, acc), do: lex(rest, [:rparen | acc])

  defp lex("\"" <> rest, acc) do
    {s, rest} = phrase(rest, "")
    lex(rest, [{:phrase, s} | acc])
  end

  defp lex(<<c, rest::binary>>, acc) when c in [?[, ?{] do
    case :binary.split(rest, ["]", "}"]) do
      [inner, _] ->
        close = binary_part(rest, byte_size(inner), 1)
        tail = binary_part(rest, byte_size(inner) + 1, byte_size(rest) - byte_size(inner) - 1)
        lex(tail, [{:range, c == ?[, inner, close == "]"} | acc])

      _ ->
        throw({:lucene, "unterminated range"})
    end
  end

  defp lex(s, acc) do
    {word, rest} = word(s, "")

    tok =
      case word do
        "AND" -> :and
        "OR" -> :or
        "NOT" -> :not
        "" -> throw({:lucene, "unexpected #{String.first(s)}"})
        w -> {:word, w}
      end

    lex(rest, [tok | acc])
  end

  defp phrase("\"" <> rest, acc), do: {acc, rest}
  defp phrase(<<?\\, c::utf8, rest::binary>>, acc), do: phrase(rest, acc <> <<c::utf8>>)
  defp phrase(<<c::utf8, rest::binary>>, acc), do: phrase(rest, acc <> <<c::utf8>>)
  defp phrase("", _acc), do: throw({:lucene, "unterminated phrase"})

  # a word ends at whitespace or a bracket; `\x` escapes; `field:` ends a field name
  defp word(<<?\\, c::utf8, rest::binary>>, acc), do: word(rest, acc <> <<?\\, c::utf8>>)

  defp word(<<c, _::binary>> = s, acc) when c in [?\s, ?\t, ?\n, ?\r, ?(, ?), ?", ?[, ?{],
    do: {acc, s}

  defp word(<<?:, rest::binary>>, acc) when acc != "", do: {acc <> ":", rest}
  defp word(<<c::utf8, rest::binary>>, acc), do: word(rest, acc <> <<c::utf8>>)
  defp word("", acc), do: {acc, ""}

  # ---- grammar ----

  defp or_expr(toks, d) do
    {a, rest} = and_expr(toks, d)

    case rest do
      [:or | rest] ->
        {b, rest} = or_expr(rest, d)
        {{:or, a, b}, rest}

      rest ->
        {a, rest}
    end
  end

  defp and_expr(toks, d) do
    {a, rest} = unary(toks, d)

    case rest do
      [:and | rest] ->
        {b, rest} = and_expr(rest, d)
        {{:and, a, b}, rest}

      [t | _] = rest when t not in [:or, :rparen] ->
        implicit(a, rest, d)

      rest ->
        {a, rest}
    end
  end

  # two clauses side by side: the default operator (OR keeps AND's tighter binding to its right)
  defp implicit(a, rest, :and) do
    {b, rest} = and_expr(rest, :and)
    {{:and, a, b}, rest}
  end

  defp implicit(a, rest, :or) do
    {b, rest} = or_expr(rest, :or)
    {{:or, a, b}, rest}
  end

  defp unary([:not | rest], d), do: negate(rest, d)
  defp unary([{:word, "!"} | rest], d), do: negate(rest, d)
  defp unary([{:word, "-" <> w} | rest], d) when w != "", do: negate([{:word, w} | rest], d)
  defp unary([{:word, "+" <> w} | rest], d) when w != "", do: unary([{:word, w} | rest], d)
  defp unary(toks, d), do: primary(toks, d)

  defp negate(toks, d) do
    {a, rest} = unary(toks, d)
    {{:not, a}, rest}
  end

  defp primary([:lparen | rest], d) do
    case or_expr(rest, d) do
      {a, [:rparen | rest]} -> {a, rest}
      _ -> throw({:lucene, "missing )"})
    end
  end

  defp primary([{:word, w} | rest], d) do
    if String.ends_with?(w, ":") and not escaped_colon?(w),
      do: fielded(unescape(String.trim_trailing(w, ":")), rest, d),
      else: {value(nil, w), rest}
  end

  defp primary([{:phrase, p} | rest], _d), do: {{:phrase, nil, p}, rest}
  defp primary([{:range, li, inner, hi} | rest], _d), do: {range(nil, li, inner, hi), rest}
  defp primary([t | _], _d), do: throw({:lucene, "unexpected #{inspect(t)}"})
  defp primary([], _d), do: throw({:lucene, "unexpected end of query"})

  defp escaped_colon?(w), do: String.ends_with?(w, "\\:")

  defp fielded("_exists_", [{:word, f} | rest], _d), do: {{:exists, unescape(f)}, rest}
  defp fielded(f, [{:phrase, p} | rest], _d), do: {{:phrase, f, p}, rest}
  defp fielded(f, [{:range, li, inner, hi} | rest], _d), do: {range(f, li, inner, hi), rest}

  defp fielded(f, [:lparen | rest], d) do
    case or_expr(rest, d) do
      {a, [:rparen | rest]} -> {with_field(a, f), rest}
      _ -> throw({:lucene, "missing )"})
    end
  end

  defp fielded(f, [{:word, w} | rest], _d), do: {value(f, w), rest}
  defp fielded(f, _toks, _d), do: throw({:lucene, "missing value after #{f}:"})

  defp value(nil, "*"), do: :all
  defp value(f, "*"), do: {:exists, f}
  defp value(f, ">=" <> v), do: {:range, f, {unescape(v), true}, nil}
  defp value(f, ">" <> v), do: {:range, f, {unescape(v), false}, nil}
  defp value(f, "<=" <> v), do: {:range, f, nil, {unescape(v), true}}
  defp value(f, "<" <> v), do: {:range, f, nil, {unescape(v), false}}

  defp value(f, w) do
    wild? = Regex.match?(~r/(?<!\\)[*?]/, w)
    {:term, f, if(wild?, do: w, else: unescape(w)), wild?}
  end

  defp range(f, lo_incl, inner, hi_incl) do
    case String.split(inner, ~r/\s+TO\s+/, parts: 2) do
      [a, b] -> {:range, f, bound(a, lo_incl), bound(b, hi_incl)}
      _ -> throw({:lucene, "a range is [a TO b]"})
    end
  end

  defp bound(v, incl) do
    case String.trim(v) |> String.trim("\"") do
      "*" -> nil
      v -> {v, incl}
    end
  end

  defp with_field({op, a, b}, f) when op in [:and, :or],
    do: {op, with_field(a, f), with_field(b, f)}

  defp with_field({:not, a}, f), do: {:not, with_field(a, f)}
  defp with_field({:term, nil, v, w}, f), do: {:term, f, v, w}
  defp with_field({:phrase, nil, p}, f), do: {:phrase, f, p}
  defp with_field({:range, nil, lo, hi}, f), do: {:range, f, lo, hi}
  defp with_field(:all, f), do: {:exists, f}
  defp with_field(other, _f), do: other

  @doc false
  def unescape(s), do: Regex.replace(~r/\\(.)/u, s, "\\1")
end
