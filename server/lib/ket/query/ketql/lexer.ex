defmodule Ket.Query.KetQL.Lexer do
  @moduledoc """
  Tokenizer and bracket tree for KetQL and raw ClickHouse SQL (02 §10.7.3).

  Tokens are `{type, text, pos, value}` with `pos` the byte offset in the source:

    * `:ws` - whitespace or a comment (`text` is `" "` for a comment)
    * `:path` - dotted identifier chain `a.b.c`; `value` is `[{name, quoted?, pos}]` (a quoted part is unescaped;
      KetQL also accepts `$key` parts after a dot and integer parts such as `t.1`)
    * `:string`, `:number`, `:op` - `text` is the source text
    * `:param` - `{name}` or `{name:Type}`; `value` is `{name, type | nil}`
    * `{:group, open, children, close}` - a `(…)`, `[…]` or `{…}` bracket pair (from `tree/1`)

  It is stricter than ClickHouse's lexer wherever the two could disagree (`#` and nested comments, heredocs, `$`,
  non-ASCII outside literals, a number running into letters): those are errors, so a word the checks look for cannot
  hide inside something only one side reads as a comment or a literal. Errors are `{:error, message, pos}`.
  """

  @max_bytes 65_536
  @max_depth 64
  @ops3 ["<=>"]
  @ops2 ["::", "->", "<=", ">=", "<>", "!=", "==", "||"]
  @ops1 ~c"()[]{},;.+-*/%=<>?:"
  @ws ~c" \t\r\n\f\v"
  @number ~r/\A(?:0[xX][0-9a-fA-F]+|0[bB][01]+|(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)/
  @param ~r/\A\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*((?:[A-Za-z0-9_(), ]|'[A-Za-z0-9_\/+\-]*')+?)\s*)?\}/

  defguardp word_start?(c) when c in ?a..?z or c in ?A..?Z or c == ?_
  defguardp word?(c) when word_start?(c) or c in ?0..?9

  @doc "Max input size in bytes."
  def max_bytes, do: @max_bytes

  @spec tokens(term, String.t()) :: {:ok, list} | {:error, String.t(), non_neg_integer}
  def tokens(src, _dialect) when not is_binary(src) or src == "",
    do: {:error, "query is empty", 0}

  def tokens(src, _dialect) when byte_size(src) > @max_bytes,
    do: {:error, "query is longer than #{@max_bytes} bytes", @max_bytes}

  def tokens(src, dialect) do
    if String.valid?(src),
      do: with({:ok, toks} <- lex(src, 0, dialect == "ketql", []), do: {:ok, paths(toks)}),
      else: {:error, "query is not valid UTF-8", 0}
  end

  @doc "Nests bracket pairs; depth is capped at #{@max_depth}."
  @spec tree(list) :: {:ok, list} | {:error, String.t(), non_neg_integer}
  def tree(tokens) do
    case nest(tokens, [], nil, 0) do
      {:ok, tree, []} -> {:ok, tree}
      {:ok, _, [{_, _, p, _} | _]} -> {:error, "unmatched closing bracket", p}
      error -> error
    end
  end

  @close %{"(" => ")", "[" => "]", "{" => "}"}

  defp nest([], acc, nil, _), do: {:ok, Enum.reverse(acc), []}
  defp nest([], _, {_, _, p, _}, _), do: {:error, "unclosed bracket", p}

  defp nest([{:op, o, p, _} = open | rest], acc, closing, depth) when o in ["(", "[", "{"] do
    if depth >= @max_depth do
      {:error, "query nests deeper than #{@max_depth} levels", p}
    else
      with {:ok, children, [close | rest]} <- nest(rest, [], open, depth + 1) do
        nest(rest, [{:group, open, children, close} | acc], closing, depth)
      end
    end
  end

  defp nest([{:op, c, p, _} | _] = toks, acc, open, _) when c in [")", "]", "}"] do
    case open do
      nil ->
        {:ok, Enum.reverse(acc), toks}

      {:op, o, _, _} ->
        if @close[o] == c,
          do: {:ok, Enum.reverse(acc), toks},
          else: {:error, "mismatched closing bracket", p}
    end
  end

  defp nest([t | rest], acc, open, depth), do: nest(rest, [t | acc], open, depth)

  # ---- lexing ----

  defp lex(<<>>, _, _, acc), do: {:ok, Enum.reverse(acc)}

  defp lex(<<c, _::binary>> = s, p, k, acc) when c in @ws do
    n = count(s, &(&1 in @ws))
    {text, rest} = split(s, n)
    lex(rest, p + n, k, [{:ws, text, p, nil} | acc])
  end

  defp lex("--" <> _ = s, p, k, acc) do
    n =
      case :binary.match(s, "\n") do
        {i, _} -> i
        :nomatch -> byte_size(s)
      end

    {_, rest} = split(s, n)
    lex(rest, p + n, k, [{:ws, " ", p, nil} | acc])
  end

  defp lex("/*" <> body = s, p, k, acc) do
    case :binary.match(body, "*/") do
      :nomatch ->
        {:error, "unterminated comment", p}

      {i, _} ->
        if :binary.match(binary_part(body, 0, i), "/*") != :nomatch do
          {:error, "nested comments are not supported", p}
        else
          {_, rest} = split(s, i + 4)
          lex(rest, p + i + 4, k, [{:ws, " ", p, nil} | acc])
        end
    end
  end

  defp lex(<<q, _::binary>> = s, p, k, acc) when q in [?', ?`, ?"] do
    case quoted(s, q, 1) do
      :error ->
        {:error, "unterminated #{if q == ?', do: "string", else: "quoted identifier"}", p}

      n ->
        {text, rest} = split(s, n)
        type = if q == ?', do: :string, else: :qident
        value = if q == ?', do: nil, else: unescape(binary_part(text, 1, n - 2), q)
        lex(rest, p + n, k, [{type, text, p, value} | acc])
    end
  end

  # `.` right after a word or a bracket is member access (`t.1`, `(x).2`), not the start of `.5`
  defp lex(<<c, _::binary>> = s, p, k, acc) when c in ?0..?9 or c == ?. do
    cond do
      c == ?. and (member?(acc, p) or not match?(<<_, d, _::binary>> when d in ?0..?9, s)) ->
        lex_op(s, p, k, acc)

      dot_before?(acc, p) ->
        n = count(s, &(&1 in ?0..?9))
        number(s, n, p, k, acc)

      true ->
        [{0, n}] = Regex.run(@number, s, return: :index)
        number(s, n, p, k, acc)
    end
  end

  defp lex(<<c, _::binary>> = s, p, k, acc) when word_start?(c) do
    n = count(s, &word?/1)
    {text, rest} = split(s, n)
    lex(rest, p + n, k, [{:ident, text, p, text} | acc])
  end

  # KetQL property keys: `properties.$os`
  defp lex("$" <> tail = s, p, true, acc) do
    n = count(tail, &word?/1) + 1

    cond do
      n == 1 or not dot_before?(acc, p) ->
        {:error, "unexpected character $", p}

      match?(<<_::binary-size(^n), "$", _::binary>>, s) ->
        {:error, "unexpected character $", p + n}

      true ->
        {text, rest} = split(s, n)
        lex(rest, p + n, true, [{:ident, text, p, text} | acc])
    end
  end

  defp lex("{" <> _ = s, p, k, acc) do
    case Regex.run(@param, s, return: :index) do
      [{0, n} | groups] ->
        {text, rest} = split(s, n)

        [name, type] =
          Enum.map(groups ++ [nil], fn
            {i, len} when i >= 0 -> binary_part(s, i, len)
            _ -> nil
          end)
          |> Enum.take(2)

        lex(rest, p + n, k, [{:param, text, p, {name, type}} | acc])

      nil ->
        lex_op(s, p, k, acc)
    end
  end

  defp lex(s, p, k, acc), do: lex_op(s, p, k, acc)

  defp lex_op(s, p, k, acc) do
    case Enum.find(@ops3 ++ @ops2, &String.starts_with?(s, &1)) do
      nil ->
        case s do
          <<c, rest::binary>> when c in @ops1 ->
            lex(rest, p + 1, k, [{:op, <<c>>, p, nil} | acc])

          _ ->
            {:error, "unexpected character #{String.first(s) |> inspect()}", p}
        end

      op ->
        {_, rest} = split(s, byte_size(op))
        lex(rest, p + byte_size(op), k, [{:op, op, p, nil} | acc])
    end
  end

  defp number(s, n, p, k, acc) do
    {text, rest} = split(s, n)

    case rest do
      <<c, _::binary>> when word?(c) -> {:error, "malformed number", p}
      _ -> lex(rest, p + n, k, [{:number, text, p, nil} | acc])
    end
  end

  # the previous token ends right here and is a word, quoted identifier, number or closing bracket
  defp member?([{t, text, q, _} | _], p) when t in [:ident, :qident, :number],
    do: q + byte_size(text) == p

  defp member?([{:op, c, q, _} | _], p) when c in [")", "]"], do: q + 1 == p
  defp member?(_, _), do: false

  defp dot_before?([{:op, ".", q, _} | _], p), do: q + 1 == p
  defp dot_before?(_, _), do: false

  # length of the quoted token starting at offset 0 (backslash escapes; a doubled quote is one quote)
  defp quoted(s, q, i) do
    case s do
      <<_::binary-size(^i), ?\\, _, _::binary>> -> quoted(s, q, i + 2)
      <<_::binary-size(^i), ^q, ^q, _::binary>> -> quoted(s, q, i + 2)
      <<_::binary-size(^i), ^q, _::binary>> -> i + 1
      <<_::binary-size(^i), _, _::binary>> -> quoted(s, q, i + 1)
      _ -> :error
    end
  end

  @escapes %{
    ?n => "\n",
    ?t => "\t",
    ?r => "\r",
    ?0 => <<0>>,
    ?b => "\b",
    ?f => "\f",
    ?a => "\a",
    ?v => "\v",
    ?e => "\e"
  }

  @doc "The value of a quoted body (string or identifier) with ClickHouse escapes resolved."
  @spec unescape(String.t(), char) :: String.t()
  def unescape(body, q) do
    Regex.replace(~r/\\x([0-9a-fA-F]{2})|\\(.)|#{Regex.escape(<<q, q>>)}/s, body, fn
      _, hex, _ when hex != "" -> <<String.to_integer(hex, 16)>>
      _, "", "" -> <<q>>
      _, "", <<c>> -> Map.get(@escapes, c, <<c>>)
    end)
  end

  defp count(s, fun), do: count(s, fun, 0)

  defp count(s, fun, n) do
    case s do
      <<_::binary-size(^n), c, _::binary>> -> if fun.(c), do: count(s, fun, n + 1), else: n
      _ -> n
    end
  end

  defp split(s, n), do: {binary_part(s, 0, n), binary_part(s, n, byte_size(s) - n)}

  # ---- dotted paths ----

  defp paths([]), do: []

  defp paths([{t, _, p, _} = first | rest]) when t in [:ident, :qident] do
    {parts, rest} = chain(rest, [part(first)], p + tok_len(first))
    [{:path, nil, p, Enum.reverse(parts)} | paths(rest)]
  end

  defp paths([t | rest]), do: [t | paths(rest)]

  # `a.b`: the dot touches both words; a number part must be an integer (`t.1`)
  defp chain([{:op, ".", p, _}, {t, text, q, _} = next | rest], parts, p)
       when q == p + 1 and t in [:ident, :qident, :number] do
    if t != :number or Regex.match?(~r/\A\d+\z/, text),
      do: chain(rest, [part(next) | parts], q + tok_len(next)),
      else: {parts, [{:op, ".", p, nil}, next | rest]}
  end

  defp chain(rest, parts, _), do: {parts, rest}

  defp part({:qident, _, p, name}), do: {name, true, p}
  defp part({_, text, p, _}), do: {text, false, p}

  defp tok_len({_, text, _, _}), do: byte_size(text)
end
