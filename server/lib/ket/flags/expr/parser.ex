defmodule Ket.Flags.Expr.Parser do
  @moduledoc """
  KEX tokenizer and recursive-descent parser for the 05 §3.2 grammar. Produces an AST where every node carries
  its `{line, col}` (1-based, columns in code points):

      {:lit, pos, value} | {:id, pos, name} | {:sel, pos, base, field} | {:idx, pos, base, expr}
      {:call, pos, name, args} | {:method, pos, target, name, args} | {:list, pos, items}
      {:un, pos, op, a} | {:bin, pos, op, a, b} | {:rel, pos, op, a, b}
      {:and, pos, items} | {:or, pos, items} | {:cond, pos, c, a, b}

  Errors are thrown as `{:kex, pos, message, hint}` and turned into `{:error, ...}` by `Ket.Flags.Expr`.
  """

  @two ~w(== != <= >= && ||)
  @one ~c"<>!?:+-*/%.,()[]"
  @rel ~w(== != < <= > >= in)
  @max_int 9_223_372_036_854_775_807

  @doc false
  def parse(src) do
    case expr(lex(src, 1, 1, [])) do
      {ast, [{:eof, _, _}]} -> ast
      {_, [tok | _]} -> fail(pos(tok), "unexpected #{show(tok)}", nil)
    end
  end

  @doc false
  def fail(pos, msg, hint), do: throw({:kex, pos, msg, hint})

  ## lexer

  defp lex(<<>>, l, c, acc), do: Enum.reverse([{:eof, nil, {l, c}} | acc])
  defp lex(<<?\n, r::binary>>, l, _, acc), do: lex(r, l + 1, 1, acc)
  defp lex(<<ch, r::binary>>, l, c, acc) when ch in [?\s, ?\t, ?\r], do: lex(r, l, c + 1, acc)

  for op <- @two do
    defp lex(<<unquote(op), r::binary>>, l, c, acc),
      do: lex(r, l, c + 2, [{:op, unquote(op), {l, c}} | acc])
  end

  defp lex(<<ch, r::binary>>, l, c, acc) when ch in @one,
    do: lex(r, l, c + 1, [{:op, <<ch>>, {l, c}} | acc])

  defp lex(<<ch, _::binary>> = s, l, c, acc) when ch in ?0..?9 do
    {text, r} = number_text(s)
    if r =~ ~r/\A[A-Za-z_]/, do: fail({l, c}, "malformed number", "no hex literals or u suffix")
    lex(r, l, c + String.length(text), [{:num, number(text, {l, c}), {l, c}} | acc])
  end

  defp lex(<<q, r::binary>>, l, c, acc) when q in [?", ?'] do
    {value, r, width} = string(r, q, {l, c}, [], 1)
    lex(r, l, c + width, [{:str, value, {l, c}} | acc])
  end

  defp lex(<<ch, _::binary>> = s, l, c, acc) when ch in ?a..?z or ch in ?A..?Z or ch == ?_ do
    [name] = Regex.run(~r/\A[A-Za-z_][A-Za-z0-9_]*/, s)
    r = binary_part(s, byte_size(name), byte_size(s) - byte_size(name))
    lex(r, l, c + byte_size(name), [ident(name, {l, c}) | acc])
  end

  defp lex(<<ch::utf8, _::binary>>, l, c, _) do
    hint =
      case ch do
        ?= -> "use == for equality"
        ?& -> "use && for logical and"
        ?| -> "use || for logical or"
        _ -> nil
      end

    fail({l, c}, "unexpected character #{inspect(<<ch::utf8>>)}", hint)
  end

  defp lex(_, l, c, _), do: fail({l, c}, "invalid UTF-8", nil)

  defp ident("true", p), do: {:lit, true, p}
  defp ident("false", p), do: {:lit, false, p}
  defp ident("null", p), do: {:lit, nil, p}
  defp ident("in", p), do: {:op, "in", p}
  defp ident(name, p), do: {:id, name, p}

  defp number_text(s) do
    [text] = Regex.run(~r/\A[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?/, s, capture: :first)
    {text, binary_part(s, byte_size(text), byte_size(s) - byte_size(text))}
  end

  defp number(text, pos) do
    if text =~ ~r/\A[0-9]+\z/ do
      n = String.to_integer(text)
      if n > @max_int, do: fail(pos, "number out of range", "integers go up to 2^63 - 1"), else: n
    else
      {f, ""} = Float.parse(text)
      f
    end
  rescue
    _ -> fail(pos, "number out of range", nil)
  end

  defp string(<<q, r::binary>>, q, _, acc, w),
    do: {IO.iodata_to_binary(Enum.reverse(acc)), r, w + 1}

  defp string(<<>>, _, pos, _, _), do: fail(pos, "unterminated string", nil)
  defp string(<<?\n, _::binary>>, _, pos, _, _), do: fail(pos, "newline in string", "use \\n")

  defp string(<<?\\, e, r::binary>>, q, pos, acc, w) when e in ~c"\\\"'nt" do
    ch = Map.fetch!(%{?\\ => ?\\, ?" => ?", ?' => ?', ?n => ?\n, ?t => ?\t}, e)
    string(r, q, pos, [<<ch>> | acc], w + 2)
  end

  defp string(<<"\\u", hex::binary-4, r::binary>>, q, pos, acc, w) do
    # Integer.parse accepts signs, so check the digits first
    case hex =~ ~r/\A[0-9A-Fa-f]{4}\z/ && Integer.parse(hex, 16) do
      {cp, ""} when cp not in 0xD800..0xDFFF -> string(r, q, pos, [<<cp::utf8>> | acc], w + 6)
      _ -> fail(pos, "invalid \\u escape", "\\uXXXX with 4 hex digits, no surrogates")
    end
  end

  defp string(<<?\\, _::binary>>, _, pos, _, _),
    do:
      fail(
        pos,
        "unsupported escape in string",
        "supported: \\\\ \\\" \\' \\n \\t \\uXXXX; write a regex backslash as \\\\, e.g. \"\\\\d+\""
      )

  defp string(<<ch::utf8, r::binary>>, q, pos, acc, w),
    do: string(r, q, pos, [<<ch::utf8>> | acc], w + 1)

  defp string(_, _, pos, _, _), do: fail(pos, "invalid UTF-8 in string", nil)

  ## parser

  defp expr(ts), do: cond_(ts)

  defp cond_(ts) do
    case or_(ts) do
      {c, [{:op, "?", _} | r]} ->
        {a, r} = or_(r)
        r = expect(r, ":")
        {b, r} = cond_(r)
        {{:cond, node_pos(c), c, a, b}, r}

      res ->
        res
    end
  end

  defp or_(ts), do: nary(ts, "||", :or, &and_/1)
  defp and_(ts), do: nary(ts, "&&", :and, &rel/1)

  defp nary(ts, op, kind, next) do
    {a, r} = next.(ts)

    case collect(r, op, next, [a]) do
      {[_], r} -> {a, r}
      {items, r} -> {{kind, node_pos(a), items}, r}
    end
  end

  defp collect([{:op, op, _} | r], op, next, acc) do
    {b, r} = next.(r)
    collect(r, op, next, acc ++ [b])
  end

  defp collect(r, _, _, acc), do: {acc, r}

  defp rel(ts) do
    case add(ts) do
      {a, [{:op, op, p} | r]} when op in @rel ->
        {b, r} = add(r)

        case r do
          [{:op, op2, p2} | _] when op2 in @rel ->
            fail(p2, "comparisons cannot be chained", "join them with &&")

          _ ->
            {{:rel, p, op, a, b}, r}
        end

      res ->
        res
    end
  end

  defp add(ts), do: left(ts, ["+", "-"], &mul/1)
  defp mul(ts), do: left(ts, ["*", "/", "%"], &unary/1)

  defp left(ts, ops, next) do
    {a, r} = next.(ts)
    left_loop(a, r, ops, next)
  end

  defp left_loop(a, [{:op, op, p} | r] = ts, ops, next) do
    if op in ops do
      {b, r} = next.(r)
      left_loop({:bin, p, op, a, b}, r, ops, next)
    else
      {a, ts}
    end
  end

  defp left_loop(a, ts, _, _), do: {a, ts}

  defp unary([{:op, op, p} | r]) when op in ["!", "-"] do
    {a, r} = unary(r)
    {{:un, p, op, a}, r}
  end

  defp unary(ts), do: ts |> primary() |> member()

  defp member({base, [{:op, ".", p}, {:id, name, _}, {:op, "(", _} | r]}) do
    {args, r} = args(r, ")")
    member({{:method, p, base, name, args}, r})
  end

  defp member({base, [{:op, ".", p}, {:id, name, _} | r]}), do: member({{:sel, p, base, name}, r})

  defp member({_, [{:op, ".", p} | _]}),
    do: fail(p, "expected a field name after .", "use [\"key\"] for reserved words or odd keys")

  defp member({base, [{:op, "[", p} | r]}) do
    {e, r} = expr(r)
    member({{:idx, p, base, e}, expect(r, "]")})
  end

  defp member(res), do: res

  defp primary([{:id, name, p}, {:op, "(", _} | r]) do
    {args, r} = args(r, ")")
    {{:call, p, name, args}, r}
  end

  defp primary([{:id, name, p} | r]), do: {{:id, p, name}, r}

  defp primary([{:op, "(", _} | r]) do
    {e, r} = expr(r)
    {e, expect(r, ")")}
  end

  defp primary([{:op, "[", p} | r]) do
    {items, r} = args(r, "]")
    {{:list, p, items}, r}
  end

  defp primary([{kind, v, p} | r]) when kind in [:num, :str, :lit], do: {{:lit, p, v}, r}
  defp primary([tok | _]), do: fail(pos(tok), "expected an expression, got #{show(tok)}", nil)

  defp args([{:op, close, _} | r], close), do: {[], r}

  defp args(ts, close), do: args_more(ts, close)

  defp args_more(ts, close) do
    {e, r} = expr(ts)

    case r do
      [{:op, ",", _} | r] ->
        {more, r} = args_more(r, close)
        {[e | more], r}

      _ ->
        {[e], expect(r, close)}
    end
  end

  defp expect([{:op, op, _} | r], op), do: r
  defp expect([tok | _], op), do: fail(pos(tok), "expected #{op}, got #{show(tok)}", nil)

  defp pos({_, _, p}), do: p

  @doc false
  def node_pos(node), do: elem(node, 1)

  defp show({:eof, _, _}), do: "end of input"
  defp show({:op, op, _}), do: inspect(op)
  defp show({:id, name, _}), do: name
  defp show({:str, v, _}), do: inspect(v)
  defp show({_, v, _}), do: inspect(v)
end
