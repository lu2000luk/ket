defmodule Ket.Flags.Expr.Regex do
  @moduledoc """
  Portable regex subset for KEX `matches()` (05 §3.4): literals, `.`, classes `[...]`, `\\d \\w \\s` (ASCII),
  anchors `^ $`, groups `( )` `(?: )`, alternation, greedy quantifiers `* + ? {m,n}`. Anything else is a compile
  error.

  `canonical/1` re-emits the pattern in a form that means the same on RE2, PCRE (`:re` with `unicode` and
  `dollar_endonly`) and ECMAScript (`u` flag): `\\d \\w \\s` become explicit ASCII classes, `.` becomes `[^\\n]`
  (RE2 semantics), and metacharacters are always escaped.

  Backtracking engines (JS, PCRE) are not given a chance to blow up on the shapes that are cheap to spot: a
  repeated group (`( )*`, `+`, `{m,n}` with n > 1) may not contain a repeat or an alternation (`(a+)+`, `(a|a)*`),
  a pattern has at most 3 unbounded quantifiers (`.*.*.*.*` is polynomial), and a repeated group's size times
  its count is capped. This is a heuristic, not a proof: the real bound is the 1024-character subject cap both
  evaluators apply to `matches()` (the `re` node), which keeps the remaining polynomial shapes cheap.
  """

  import Bitwise

  @max_len 1000
  @max_rep 1000
  @max_unbounded 3
  @rep 1
  @alt 2
  @max_expansion 20_000
  @meta ~c"\\^$.|?*+()[]{}"
  @escapable ~c"\\^$.|?*+()[]{}/-"
  @classes %{?d => "0-9", ?w => "0-9A-Z_a-z", ?s => "\\t\\n\\f\\r "}

  @spec canonical(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def canonical(src) when is_binary(src) do
    if String.length(src) > @max_len do
      {:error, "regex is longer than #{@max_len} characters"}
    else
      Process.put(:ket_re_unbounded, 0)

      case alt(String.to_charlist(src)) do
        {out, _, []} -> compiled(IO.iodata_to_binary(out))
        {_, _, _} -> {:error, "unmatched )"}
      end
    end
  catch
    {:re, msg} -> {:error, msg}
  after
    Process.delete(:ket_re_unbounded)
  end

  # the validator must accept exactly what KIR.load accepts, so compile it the way load does
  # canon is a trusted flag author's pattern already reduced to the bounded subset by canonical/1
  # sobelow_skip ["DOS.Regex"]
  defp compiled(canon) do
    case :re.compile(canon, [:unicode, :dollar_endonly]) do
      {:ok, _} -> {:ok, canon}
      {:error, _} -> {:error, "regex is too large or not valid"}
    end
  end

  defp fail(msg), do: throw({:re, msg})

  defp alt(cs) do
    case seq(cs, [], 0) do
      {s, bits, [?| | r]} ->
        {s2, bits2, r2} = alt(r)
        {[s, ?|, s2], bits ||| bits2 ||| @alt, r2}

      res ->
        res
    end
  end

  # bits: @rep = contains a repeat, @alt = contains an alternation
  defp seq([c | _] = cs, acc, bits) when c not in [?|, ?)] do
    {out, inner, rest, kind} = atom(cs)
    {q, max, rest} = quant(rest)
    repeated = max == :inf or max > 1

    if q != "" and kind == :anchor, do: fail("a quantifier cannot follow ^ or $")
    if repeated, do: repeatable!(out, inner, max)
    seq(rest, [acc, out, q], bits ||| inner ||| if(repeated, do: @rep, else: 0))
  end

  defp seq(cs, acc, bits), do: {acc, bits, cs}

  defp repeatable!(out, inner, max) do
    if inner != 0, do: fail("a repeated group cannot contain a repeat or | like (a+)+ or (a|b)*")
    if group_size(out) * count(max) > @max_expansion, do: fail("repeated group is too large")
  end

  defp count(:inf), do: @max_rep
  defp count(n), do: n
  defp group_size(out), do: IO.iodata_length(out)

  defp atom([?(, ??, ?: | r]), do: group("(?:", r)
  defp atom([?(, ?? | _]), do: fail("lookaround, named groups and inline flags are not supported")
  defp atom([?( | r]), do: group("(", r)
  defp atom([?[ | r]), do: class(r)
  defp atom([?. | r]), do: {"[^\\n]", 0, r, :atom}
  defp atom([c | r]) when c in [?^, ?$], do: {<<c>>, 0, r, :anchor}
  defp atom([?\\ | r]), do: escape(r)
  defp atom([c | _]) when c in ~c"*+?", do: fail("nothing to repeat before #{<<c>>}")
  defp atom([c | _]) when c in ~c"{}]", do: fail("escape #{<<c::utf8>>} with a backslash")
  defp atom([c | r]), do: {lit(c), 0, r, :atom}

  defp group(open, r) do
    case alt(r) do
      {inner, bits, [?) | rest]} -> {[open, inner, ")"], bits, rest, :atom}
      _ -> fail("missing )")
    end
  end

  defp escape([c | r]) when is_map_key(@classes, c),
    do: {["[", @classes[c], "]"], 0, r, :atom}

  defp escape(r), do: r |> escaped() |> then(fn {c, rest} -> {lit(c), 0, rest, :atom} end)

  defp escaped([?n | r]), do: {?\n, r}
  defp escaped([?t | r]), do: {?\t, r}
  defp escaped([?r | r]), do: {?\r, r}
  defp escaped([c | r]) when c in @escapable, do: {c, r}
  defp escaped([]), do: fail("trailing backslash")
  defp escaped([c | _]), do: fail("unsupported escape \\#{<<c::utf8>>}")

  defp lit(c) when c in @meta, do: [?\\, c]
  defp lit(c), do: ctrl(c)

  defp ctrl(?\n), do: "\\n"
  defp ctrl(?\t), do: "\\t"
  defp ctrl(?\r), do: "\\r"
  defp ctrl(c), do: <<c::utf8>>

  defp quant([?* | r]), do: {"*", unbounded(), after_quant(r)}
  defp quant([?+ | r]), do: {"+", unbounded(), after_quant(r)}
  defp quant([?? | r]), do: {"?", 1, after_quant(r)}

  defp quant([?{ | r]) do
    {m, r} = int(r)

    {n, r} =
      case r do
        [?,, ?} | _] -> {:inf, tl(r)}
        [?, | r] -> int(r)
        _ -> {m, r}
      end

    case r do
      [?} | r] when is_integer(m) and (n == :inf or m <= n) and n != 0 ->
        {"{#{m}#{bound(m, n)}}", limit(n), after_quant(r)}

      _ ->
        fail("malformed {m,n} quantifier (0 < n ≤ #{@max_rep}, m ≤ n)")
    end
  end

  defp quant(r), do: {"", 1, r}

  defp limit(:inf), do: unbounded()
  defp limit(n), do: n

  defp unbounded do
    n = Process.get(:ket_re_unbounded) + 1

    if n > @max_unbounded,
      do: fail("more than #{@max_unbounded} unbounded quantifiers (* + {m,})")

    Process.put(:ket_re_unbounded, n)
    :inf
  end

  defp bound(m, m), do: ""
  defp bound(_, :inf), do: ","
  defp bound(_, n), do: ",#{n}"

  defp int(r) do
    {digits, rest} = Enum.split_while(r, &(&1 in ?0..?9))

    case digits do
      [] -> fail("malformed {m,n} quantifier")
      _ -> {digits |> List.to_integer() |> max_rep(), rest}
    end
  end

  defp max_rep(n) when n > @max_rep, do: fail("repetition count over #{@max_rep}")
  defp max_rep(n), do: n

  defp after_quant([c | _]) when c in ~c"?+*{",
    do: fail("lazy, possessive and stacked quantifiers are not supported")

  defp after_quant(r), do: r

  defp class([?^ | r]), do: class(r, "^")
  defp class(r), do: class(r, "")

  defp class([?] | _], _), do: fail("empty class; escape ] as \\]")
  defp class(r, neg), do: items(r, ["[", neg], true)

  defp items([?] | r], acc, _), do: {[acc, "]"], 0, r, :atom}
  defp items([], _, _), do: fail("missing ]")
  defp items([?-, ?] | _] = r, acc, _), do: items(tl(r), [acc, "\\-"], false)
  defp items([?- | r], acc, true), do: items(r, [acc, "\\-"], false)
  defp items([?- | _], _, _), do: fail("escape - in a class as \\-")
  defp items([?[ | _], _, _), do: fail("escape [ in a class as \\[")

  defp items([?\\, c | r], acc, _) when is_map_key(@classes, c) do
    case r do
      [?-, d | _] when d != ?] -> fail("a class shorthand cannot start a range")
      _ -> items(r, [acc, @classes[c]], false)
    end
  end

  defp items(r, acc, _) do
    {c, r} = class_char(r)

    case r do
      [?-, d | _] when d != ?] ->
        {d, r} = class_char(tl(r))
        if d < c, do: fail("class range out of order")
        items(r, [acc, cls_lit(c), "-", cls_lit(d)], false)

      _ ->
        items(r, [acc, cls_lit(c)], false)
    end
  end

  defp class_char([?\\ | r]), do: escaped(r)
  defp class_char([c | r]), do: {c, r}

  defp cls_lit(c) when c in ~c"\\]^-[", do: [?\\, c]
  defp cls_lit(c), do: ctrl(c)
end
