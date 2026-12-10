defmodule Ket.Obs.PromQL.Parser do
  @moduledoc """
  The PromQL subset of 21 §5.3.4 as a type-checked AST. `parse/1` answers `{:ok, expr}` or `{:error,
  %Ket.Error{}}` (`invalid_input`, a 400): a syntax or type error names the token, a construct outside the subset
  names the construct (`details.unsupported`: subqueries, `predict_linear`, `holt_winters`,
  `double_exponential_smoothing`, the native histogram functions, `group_left`/`group_right` and `label_replace`
  groups beyond `$1`), never a silently different answer.

  Nodes:

    * `{:num, float | :nan | :inf | :ninf}`, `{:str, s}`
    * `{:sel, %{name, matchers, offset, at}}`: an instant vector selector; `matchers` `[{label, op, value}]` with
      `op` `=`, `!=`, `=~`, `!~` (the metric name is `name`, or a `__name__` matcher); `offset` in ms; `at` nil, unix
      ms, `:start` or `:end`
    * `{:range, sel, range_ms}`: a range vector selector
    * `{:call, name, args}`, `{:agg, op, param | nil, expr, nil | {:by | :without, [label]}}`
    * `{:bin, op, lhs, rhs, %{bool: boolean, match: nil | {:on | :ignoring, [label]}}}`, `{:neg, expr}`,
      `{:paren, expr}`
  """

  alias Ket.Error

  @max_bytes 16_384

  # name => {argument types, result type, required arguments}; a `:strings` last type takes any number of strings
  @math ~w(abs ceil floor sqrt exp ln log2 log10 sgn timestamp sort sort_desc sin cos tan asin acos atan sinh cosh
    tanh asinh acosh atanh deg rad)
  @dates ~w(minute hour day_of_week day_of_month day_of_year days_in_month month year)
  @over_time ~w(rate irate increase delta idelta resets changes deriv avg_over_time min_over_time max_over_time
    sum_over_time count_over_time last_over_time stddev_over_time stdvar_over_time present_over_time
    absent_over_time)
  @functions Map.merge(
               Map.new(@math, &{&1, {[:vector], :vector, 1}})
               |> Map.merge(Map.new(@dates, &{&1, {[:vector], :vector, 0}}))
               |> Map.merge(Map.new(@over_time, &{&1, {[:matrix], :vector, 1}})),
               %{
                 "absent" => {[:vector], :vector, 1},
                 "round" => {[:vector, :scalar], :vector, 1},
                 "clamp" => {[:vector, :scalar, :scalar], :vector, 3},
                 "clamp_min" => {[:vector, :scalar], :vector, 2},
                 "clamp_max" => {[:vector, :scalar], :vector, 2},
                 "histogram_quantile" => {[:scalar, :vector], :vector, 2},
                 "quantile_over_time" => {[:scalar, :matrix], :vector, 2},
                 "label_join" => {[:vector, :string, :string, :strings], :vector, 3},
                 "label_replace" => {[:vector, :string, :string, :string, :string], :vector, 5},
                 "vector" => {[:scalar], :vector, 1},
                 "scalar" => {[:vector], :scalar, 1},
                 "time" => {[], :scalar, 0},
                 "pi" => {[], :scalar, 0}
               }
             )
  @unsupported_funs ~w(predict_linear holt_winters double_exponential_smoothing histogram_count histogram_sum
    histogram_avg histogram_fraction histogram_stddev histogram_stdvar)
  @aggregations ~w(sum avg min max count stddev stdvar group topk bottomk quantile count_values)
  @param_aggs %{
    "topk" => :scalar,
    "bottomk" => :scalar,
    "quantile" => :scalar,
    "count_values" => :string
  }
  @prec %{
    "or" => 1,
    "and" => 2,
    "unless" => 2,
    "==" => 3,
    "!=" => 3,
    "<=" => 3,
    "<" => 3,
    ">=" => 3,
    ">" => 3,
    "+" => 4,
    "-" => 4,
    "*" => 5,
    "/" => 5,
    "%" => 5,
    "atan2" => 5,
    "^" => 6
  }
  @comparisons ~w(== != <= < >= >)
  @set_ops ~w(and or unless)
  @punct %{
    ?( => :lp,
    ?) => :rp,
    ?{ => :lc,
    ?} => :rc,
    ?[ => :lb,
    ?] => :rb,
    ?, => :comma,
    ?: => :colon,
    ?@ => :at
  }
  @units %{
    "ms" => 1,
    "s" => 1000,
    "m" => 60_000,
    "h" => 3_600_000,
    "d" => 86_400_000,
    "w" => 604_800_000,
    "y" => 31_536_000_000
  }

  @doc "The functions of the subset."
  def functions, do: Map.keys(@functions)

  @doc "The aggregation operators of the subset."
  def aggregations, do: @aggregations

  @doc "Comparison operators."
  def comparisons, do: @comparisons

  @doc "Parses and type-checks a query."
  @spec parse(String.t()) :: {:ok, term()} | {:error, Error.t()}
  def parse(q) when is_binary(q) and byte_size(q) <= @max_bytes do
    tokens = lex(q, [])

    case expr(tokens, 1) do
      {e, [{:eof, _}]} ->
        type(e)
        {:ok, e}

      {_e, [t | _]} ->
        fail("unexpected #{show(t)}")
    end
  catch
    {:promql, msg} ->
      {:error, Error.new(:invalid_input, "PromQL: " <> msg)}

    {:unsupported, what} ->
      {:error, Error.new(:invalid_input, "PromQL: unsupported #{what}", %{unsupported: what})}
  end

  def parse(_q), do: {:error, Error.new(:invalid_input, "PromQL: the query is empty or too long")}

  @doc """
  A vector selector alone (`match[]` of the series, labels and label values endpoints): `{:ok, sel}` (the
  `{:sel, map}` node) or `invalid_input`.
  """
  @spec selector(String.t()) :: {:ok, term()} | {:error, Error.t()}
  def selector(q) do
    case parse(q) do
      {:ok, {:sel, _} = sel} -> {:ok, sel}
      {:ok, _} -> {:error, Error.new(:invalid_input, "match[] must be a series selector")}
      error -> error
    end
  end

  @doc "The type of a parsed (so type-checked) expression: `:scalar`, `:vector`, `:matrix` or `:string`."
  @spec result_type(term()) :: :scalar | :vector | :matrix | :string
  def result_type(expr), do: type(expr)

  @doc "Every selector node of an expression (`{:sel, _}` and `{:range, _, _}`), in order."
  @spec selectors(term()) :: [term()]
  def selectors({:sel, _} = s), do: [s]
  def selectors({:range, _, _} = r), do: [r]
  def selectors({:call, _, args}), do: Enum.flat_map(args, &selectors/1)
  def selectors({:agg, _, p, e, _}), do: selectors(p) ++ selectors(e)
  def selectors({:bin, _, a, b, _}), do: selectors(a) ++ selectors(b)
  def selectors({:neg, e}), do: selectors(e)
  def selectors({:paren, e}), do: selectors(e)
  def selectors(_), do: []

  # ---- lexer ----

  defp lex(<<>>, acc), do: Enum.reverse([{:eof, "end of query"} | acc])

  defp lex(<<c, rest::binary>>, acc) when c in [?\s, ?\t, ?\n, ?\r], do: lex(rest, acc)

  defp lex(<<?#, rest::binary>>, acc) do
    case String.split(rest, "\n", parts: 2) do
      [_comment, more] -> lex(more, acc)
      [_comment] -> lex(<<>>, acc)
    end
  end

  defp lex(<<q, rest::binary>>, acc) when q in [?", ?'], do: lex_string(rest, q, [], acc)

  defp lex(<<?`, rest::binary>>, acc) do
    case String.split(rest, "`", parts: 2) do
      [s, more] -> lex(more, [{:str, s} | acc])
      _ -> fail("unterminated raw string")
    end
  end

  defp lex(<<a, b, rest::binary>>, acc)
       when <<a, b>> in ["==", "!=", "<=", ">=", "=~", "!~"],
       do: lex(rest, [{:op, <<a, b>>} | acc])

  defp lex(<<c, rest::binary>>, acc) when c in [?+, ?-, ?*, ?/, ?%, ?^, ?<, ?>, ?=],
    do: lex(rest, [{:op, <<c>>} | acc])

  defp lex(<<?:, c, _::binary>> = s, acc) when c in ?a..?z or c in ?A..?Z or c == ?_,
    do: lex_ident(s, acc)

  defp lex(<<c, rest::binary>>, acc) when is_map_key(@punct, c),
    do: lex(rest, [{Map.fetch!(@punct, c), <<c>>} | acc])

  defp lex(<<c, _::binary>> = s, acc) when c in ?0..?9 or c == ?., do: lex_number(s, acc)

  defp lex(<<c, _::binary>> = s, acc) when c in ?a..?z or c in ?A..?Z or c == ?_,
    do: lex_ident(s, acc)

  defp lex(<<c::utf8, _::binary>>, _acc), do: fail("unexpected character #{inspect(<<c::utf8>>)}")
  defp lex(_s, _acc), do: fail("the query is not valid UTF-8")

  defp lex_ident(s, acc) do
    [id] = Regex.run(~r/\A[A-Za-z_:][A-Za-z0-9_:]*/, s)
    rest = binary_part(s, byte_size(id), byte_size(s) - byte_size(id))

    tok =
      case String.downcase(id) do
        "nan" -> {:num, :nan}
        "inf" -> {:num, :inf}
        _ -> {:id, id}
      end

    lex(rest, [tok | acc])
  end

  defp lex_number(s, acc) do
    case Regex.run(~r/\A(?:\d+(?:ms|s|m|h|d|w|y))+(?![A-Za-z0-9_])/, s) do
      [d] ->
        lex(drop(s, d), [{:dur, duration_ms(d)} | acc])

      nil ->
        case Regex.run(~r/\A(?:0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)/, s) do
          [n] -> lex(drop(s, n), [{:num, number(n)} | acc])
          nil -> fail("unexpected #{inspect(String.slice(s, 0, 8))}")
        end
    end
  end

  defp drop(s, prefix), do: binary_part(s, byte_size(prefix), byte_size(s) - byte_size(prefix))

  defp number("0" <> <<x, hex::binary>>) when x in [?x, ?X],
    do: hex |> String.to_integer(16) |> Kernel.*(1.0)

  defp number(n) do
    n = if String.starts_with?(n, "."), do: "0" <> n, else: n
    n = if String.ends_with?(n, "."), do: n <> "0", else: n

    case Float.parse(n) do
      {f, ""} -> f
      _ -> fail("invalid number #{n}")
    end
  rescue
    ArgumentError -> fail("invalid number #{n}")
  end

  defp duration_ms(d) do
    ~r/(\d+)(ms|s|m|h|d|w|y)/
    |> Regex.scan(d)
    |> Enum.reduce(0, fn [_, n, u], ms -> ms + String.to_integer(n) * Map.fetch!(@units, u) end)
  end

  defp lex_string(<<q, rest::binary>>, q, buf, acc),
    do: lex(rest, [{:str, buf |> Enum.reverse() |> IO.iodata_to_binary()} | acc])

  defp lex_string(<<?\\, ?u, hex::binary-4, rest::binary>>, q, buf, acc) do
    case Integer.parse(hex, 16) do
      {cp, ""} -> lex_string(rest, q, [<<cp::utf8>> | buf], acc)
      _ -> fail("invalid escape \\u#{hex}")
    end
  end

  defp lex_string(<<?\\, c, rest::binary>>, q, buf, acc),
    do: lex_string(rest, q, [escape(c) | buf], acc)

  defp lex_string(<<?\n, _::binary>>, _q, _buf, _acc), do: fail("unterminated string")
  defp lex_string(<<c, rest::binary>>, q, buf, acc), do: lex_string(rest, q, [c | buf], acc)
  defp lex_string(<<>>, _q, _buf, _acc), do: fail("unterminated string")

  defp escape(?n), do: ?\n
  defp escape(?t), do: ?\t
  defp escape(?r), do: ?\r
  defp escape(?a), do: 7
  defp escape(?b), do: ?\b
  defp escape(?f), do: ?\f
  defp escape(?v), do: ?\v
  defp escape(c), do: c

  # ---- expressions (precedence climbing) ----

  defp expr(tokens, min) do
    {lhs, rest} = unary(tokens)
    climb(lhs, rest, min)
  end

  defp climb(lhs, [tok | rest] = tokens, min) do
    case bin_op(tok) do
      {op, p} when p >= min ->
        {mods, rest} = modifiers(op, rest)
        {rhs, rest} = expr(rest, if(op == "^", do: p, else: p + 1))
        climb({:bin, op, lhs, rhs, mods}, rest, min)

      _ ->
        {lhs, tokens}
    end
  end

  defp bin_op({:op, op}) when is_map_key(@prec, op), do: {op, @prec[op]}
  defp bin_op({:id, op}) when op in ["and", "or", "unless", "atan2"], do: {op, @prec[op]}
  defp bin_op(_tok), do: nil

  defp modifiers(op, tokens) do
    {bool, tokens} =
      case tokens do
        [{:id, "bool"} | rest] when op in @comparisons -> {true, rest}
        [{:id, "bool"} | _] -> fail("bool is only allowed on comparison operators")
        _ -> {false, tokens}
      end

    {match, tokens} =
      case tokens do
        [{:id, kind} | rest] when kind in ["on", "ignoring"] ->
          {labels, rest} = labels(rest)
          {{if(kind == "on", do: :on, else: :ignoring), labels}, rest}

        _ ->
          {nil, tokens}
      end

    case tokens do
      [{:id, g} | _] when g in ["group_left", "group_right"] -> unsupported(g)
      _ -> {%{bool: bool, match: match}, tokens}
    end
  end

  defp unary([{:op, s} | rest]) when s in ["-", "+"] do
    {e, rest} = expr(rest, @prec["^"])

    case {s, e} do
      {"+", e} -> {e, rest}
      {"-", {:num, n}} -> {{:num, negate(n)}, rest}
      {"-", e} -> {{:neg, e}, rest}
    end
  end

  defp unary(tokens) do
    {e, rest} = primary(tokens)
    postfix(e, rest)
  end

  defp negate(:inf), do: :ninf
  defp negate(:ninf), do: :inf
  defp negate(:nan), do: :nan
  defp negate(n), do: -n

  defp primary([{:num, n} | rest]), do: {{:num, n}, rest}
  defp primary([{:dur, ms} | rest]), do: {{:num, ms / 1000}, rest}
  defp primary([{:str, s} | rest]), do: {{:str, s}, rest}

  defp primary([{:lp, _} | rest]) do
    {e, rest} = expr(rest, 1)
    {{:paren, e}, expect(rest, :rp, ")")}
  end

  defp primary([{:lc, _} | _] = tokens) do
    {matchers, rest} = matchers(tokens)
    {selector(nil, matchers), rest}
  end

  defp primary([{:id, name}, {:lp, _} | rest]) when name in @aggregations,
    do: aggregation(name, nil, [{:lp, "("} | rest])

  defp primary([{:id, name}, {:id, g} | rest])
       when name in @aggregations and g in ["by", "without"] do
    {labels, rest} = labels(rest)
    aggregation(name, {grouping(g), labels}, rest)
  end

  defp primary([{:id, name}, {:lp, _} | rest]), do: call(name, rest)

  defp primary([{:id, name} | _])
       when name in ~w(by without on ignoring bool offset group_left group_right),
       do: fail("unexpected #{name}")

  defp primary([{:id, name}, {:lc, _} | _] = tokens) do
    {matchers, rest} = matchers(tl(tokens))
    {selector(name, matchers), rest}
  end

  defp primary([{:id, name} | rest]), do: {selector(name, []), rest}
  defp primary([t | _]), do: fail("unexpected #{show(t)}")

  defp selector(name, matchers) do
    {name, matchers} =
      case {name, Enum.split_with(matchers, &match?({"__name__", "=", _}, &1))} do
        {nil, {[{_, _, n} | more], rest}} -> {n, more ++ rest}
        {name, {named, rest}} -> {name, named ++ rest}
      end

    sel = %{name: name, matchers: matchers, offset: 0, at: nil}
    check_selector(sel)
    {:sel, sel}
  end

  # Prometheus: a selector must name the metric or have a matcher that does not match the empty string
  defp check_selector(%{name: name, matchers: ms}) do
    Enum.each(ms, fn {_l, op, v} -> if op in ["=~", "!~"], do: regex!(v) end)

    unless is_binary(name) or Enum.any?(ms, &non_empty?/1),
      do: fail("a vector selector must contain at least one non-empty matcher")
  end

  defp non_empty?({_l, "=", v}), do: v != ""
  defp non_empty?({_l, "!=", v}), do: v == ""
  defp non_empty?({_l, "=~", re}), do: not Regex.match?(regex!(re), "")
  defp non_empty?({_l, "!~", re}), do: Regex.match?(regex!(re), "")

  @doc """
  A matcher's regex, fully anchored like Prometheus's (RE2: no lookaround or backreferences; ≤ 1024 bytes). Throws
  `{:promql, message}` when it is not one.
  """
  # a key holder's own label regex (≤ 1024 bytes, RE2 syntax only), matched against label values of their env
  # sobelow_skip ["DOS.Regex"]
  def regex!(re) do
    cond do
      byte_size(re) > 1024 ->
        fail("the regex is longer than 1024 bytes")

      re =~ ~r/\(\?[=!<]|\\[1-9]/ ->
        fail("unsupported regex: lookaround and backreferences are not RE2")

      true ->
        case Regex.compile("^(?:" <> re <> ")$", "su") do
          {:ok, r} -> r
          {:error, _} -> fail("invalid regex #{inspect(re)}")
        end
    end
  end

  defp matchers([{:lc, _} | rest]), do: matcher_list(rest, [])

  defp matcher_list([{:rc, _} | rest], acc), do: {Enum.reverse(acc), rest}

  defp matcher_list(tokens, acc) do
    {m, rest} = matcher(tokens)

    case rest do
      [{:comma, _}, {:rc, _} | rest] -> {Enum.reverse([m | acc]), rest}
      [{:comma, _} | rest] -> matcher_list(rest, [m | acc])
      [{:rc, _} | rest] -> {Enum.reverse([m | acc]), rest}
      [t | _] -> fail("unexpected #{show(t)} in label matchers")
    end
  end

  defp matcher([{kind, label}, {:op, op}, {:str, v} | rest])
       when kind in [:id, :str] and op in ["=", "!=", "=~", "!~"],
       do: {{label, op, v}, rest}

  # a quoted metric name alone: `{"http.server.duration"}`
  defp matcher([{:str, name} | rest]), do: {{"__name__", "=", name}, rest}

  defp matcher([{:id, _}, {:op, _}, t | _]),
    do: fail("unexpected #{show(t)}: a label value is a quoted string")

  defp matcher([t | _]), do: fail("unexpected #{show(t)} in label matchers")

  defp labels([{:lp, _} | rest]), do: label_list(rest, [])
  defp labels([t | _]), do: fail("unexpected #{show(t)}: expected a label list")

  defp label_list([{:rp, _} | rest], acc), do: {Enum.reverse(acc), rest}

  defp label_list([{kind, l} | rest], acc) when kind in [:id, :str] do
    case rest do
      [{:comma, _} | more] -> label_list(more, [l | acc])
      [{:rp, _} | more] -> {Enum.reverse([l | acc]), more}
      [t | _] -> fail("unexpected #{show(t)} in a label list")
    end
  end

  defp label_list([t | _], _acc), do: fail("unexpected #{show(t)} in a label list")

  defp aggregation(op, grouping, tokens) do
    {args, rest} = args(expect(tokens, :lp, "("), [])

    {grouping, rest} =
      case {grouping, rest} do
        {nil, [{:id, g} | more]} when g in ["by", "without"] ->
          {labels, more} = labels(more)
          {{grouping(g), labels}, more}

        _ ->
          {grouping, rest}
      end

    case {Map.has_key?(@param_aggs, op), args} do
      {true, [p, e]} -> {{:agg, op, p, e, grouping}, rest}
      {false, [e]} -> {{:agg, op, nil, e, grouping}, rest}
      {true, _} -> fail("#{op} takes a parameter and an expression")
      {false, _} -> fail("#{op} takes one expression")
    end
  end

  defp grouping("by"), do: :by
  defp grouping("without"), do: :without

  defp call(name, tokens) do
    cond do
      name in @unsupported_funs -> unsupported(name)
      not Map.has_key?(@functions, name) -> fail("unknown function #{name}")
      true -> :ok
    end

    {args, rest} = args(tokens, [])
    {{:call, name, args}, rest}
  end

  defp args([{:rp, _} | rest], []), do: {[], rest}

  defp args(tokens, acc) do
    {e, rest} = expr(tokens, 1)

    case rest do
      [{:comma, _} | more] -> args(more, [e | acc])
      [{:rp, _} | more] -> {Enum.reverse([e | acc]), more}
      [t | _] -> fail("unexpected #{show(t)} in arguments")
    end
  end

  defp postfix(e, [{:lb, _} | rest]) do
    {ms, rest} = duration(rest)

    case rest do
      [{:colon, _} | _] ->
        unsupported("subqueries")

      [{:rb, _} | more] ->
        case e do
          {:sel, %{offset: 0, at: nil}} -> postfix({:range, e, ms}, more)
          _ -> fail("ranges are only allowed for vector selectors")
        end

      [t | _] ->
        fail("unexpected #{show(t)} in a range")
    end
  end

  defp postfix(e, [{:id, "offset"} | rest]) do
    {sign, rest} =
      case rest do
        [{:op, "-"} | more] -> {-1, more}
        _ -> {1, rest}
      end

    {ms, rest} = duration(rest)
    postfix(modify(e, :offset, sign * ms), rest)
  end

  defp postfix(e, [{:at, _} | rest]) do
    {at, rest} =
      case rest do
        [{:id, f}, {:lp, _}, {:rp, _} | more] when f in ["start", "end"] ->
          {if(f == "start", do: :start, else: :end), more}

        [{:op, "-"}, {:num, n} | more] when is_float(n) ->
          {round(-n * 1000), more}

        [{:num, n} | more] when is_float(n) ->
          {round(n * 1000), more}

        [t | _] ->
          fail("unexpected #{show(t)} after @")
      end

    postfix(modify(e, :at, at), rest)
  end

  defp postfix(e, rest), do: {e, rest}

  defp modify({:sel, s}, key, v), do: {:sel, set_once(s, key, v)}
  defp modify({:range, {:sel, s}, r}, key, v), do: {:range, {:sel, set_once(s, key, v)}, r}
  defp modify(_e, key, _v), do: fail("#{key} is only allowed on selectors")

  defp set_once(s, :offset, v) when s.offset == 0, do: %{s | offset: v}
  defp set_once(s, :at, v) when s.at == nil, do: %{s | at: v}
  defp set_once(_s, key, _v), do: fail("#{key} is given twice")

  defp duration([{:dur, ms} | rest]) when ms > 0, do: {ms, rest}
  defp duration([{:num, n} | rest]) when is_float(n) and n > 0, do: {round(n * 1000), rest}
  defp duration([t | _]), do: fail("unexpected #{show(t)}: expected a duration")

  defp expect([{kind, _} | rest], kind, _what), do: rest
  defp expect([t | _], _kind, what), do: fail("unexpected #{show(t)}: expected #{what}")

  # ---- types ----

  defp type({:num, _}), do: :scalar
  defp type({:str, _}), do: :string
  defp type({:sel, _}), do: :vector
  defp type({:range, _, _}), do: :matrix
  defp type({:paren, e}), do: type(e)

  defp type({:neg, e}) do
    t = type(e)
    if t in [:scalar, :vector], do: t, else: fail("unary - needs a scalar or an instant vector")
  end

  defp type({:call, name, args}) do
    {types, ret, min} = Map.fetch!(@functions, name)
    check_args(name, args, types, min)
    if name == "label_replace", do: check_replacement(Enum.at(args, 2))
    ret
  end

  defp type({:agg, op, param, e, _grouping}) do
    unless type(e) == :vector, do: fail("#{op} aggregates an instant vector")

    case {@param_aggs[op], param} do
      {nil, nil} -> :ok
      {want, p} -> unless type(p) == want, do: fail("the #{op} parameter is a #{want}")
    end

    :vector
  end

  defp type({:bin, op, a, b, mods}) do
    types = {type(a), type(b)}

    if Enum.any?(Tuple.to_list(types), &(&1 in [:string, :matrix])),
      do: fail("#{op} takes scalars and instant vectors")

    if types == {:scalar, :scalar}, do: scalar_bin(op, mods), else: vector_bin(op, types, mods)
  end

  defp scalar_bin(op, mods) do
    cond do
      op in @set_ops ->
        fail("#{op} is only defined between instant vectors")

      mods.match != nil ->
        fail("on() and ignoring() are only allowed between instant vectors")

      op in @comparisons and not mods.bool ->
        fail("comparisons between scalars must use the bool modifier")

      true ->
        :scalar
    end
  end

  defp vector_bin(op, types, mods) do
    cond do
      op in @set_ops and types != {:vector, :vector} ->
        fail("#{op} is only defined between instant vectors")

      mods.match != nil and types != {:vector, :vector} ->
        fail("on() and ignoring() are only allowed between instant vectors")

      true ->
        :vector
    end
  end

  defp check_args(name, args, types, min) do
    variadic = List.last(types) == :strings
    fixed = if variadic, do: length(types) - 1, else: length(types)
    n = length(args)

    if n < min or (not variadic and n > fixed),
      do: fail("wrong number of arguments to #{name}")

    args
    |> Enum.with_index()
    |> Enum.each(fn {arg, i} ->
      want = if i >= fixed, do: :string, else: Enum.at(types, i)
      got = type(arg)
      unless got == want, do: fail("#{name} expects a #{want} as argument #{i + 1}, got a #{got}")
    end)
  end

  defp check_replacement({:str, s}) do
    if s =~ ~r/\$(\{?[2-9a-zA-Z_])/, do: unsupported("label_replace groups beyond $1")
  end

  defp check_replacement(_arg), do: :ok

  defp show({:eof, _}), do: "end of query"
  defp show({:str, s}), do: inspect(s)
  defp show({:num, n}), do: to_string(n)
  defp show({:dur, ms}), do: "duration #{ms}ms"
  defp show({_kind, v}), do: inspect(v)

  defp fail(msg), do: throw({:promql, msg})
  defp unsupported(what), do: throw({:unsupported, what})
end
