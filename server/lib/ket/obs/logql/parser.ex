defmodule Ket.Obs.LogQL.Parser do
  @moduledoc """
  The LogQL subset of 21 §5.3.3 as an AST. `parse/1` answers `{:ok, query}` or `{:error, %Ket.Error{}}`
  (`invalid_input`, a 400): a syntax error names the token, a construct outside the subset names the construct
  (`details.unsupported`), never a silently different answer.

  A query is `{:log, log}` or `{:metric, expr}`:

    * log: `%{matchers: [{label, op, value}], source: :logs | :events | :requests, stages: [stage]}` (`op` one of
      `=`, `!=`, `=~`, `!~`; `{__ket__="events"}` and `{__ket__="requests"}` pick the product event and request
      streams)
    * stage: `{:line, :contains | :not_contains | :match | :not_match, [value]}` (`|=`, `!=`, `|~`, `!~`, with
      `or` alternatives), `{:json, [{label, path}]}`, `{:logfmt, [{label, key}], flags}`, `{:label_filter,
      cond}`, `{:line_format, template}`, `{:label_format, [{label, {:rename, label} | {:tpl, template}}]}`,
      `{:drop, [match]}`, `{:keep, [match]}`, `{:unwrap, label, nil | :duration | :bytes}`
    * cond: `{:and, a, b}`, `{:or, a, b}`, `{:cmp, label, op, value}` with value `{:str, s}`, `{:num, f}`,
      `{:dur, seconds}` or `{:bytes, n}` (`op` also `==`, `>`, `>=`, `<`, `<=`)
    * template: `[binary | {:label, name} | :line]` (`{{.name}}`, `{{__line__}}`)
    * expr: `{:range, fun, log, range_ms, param, grouping}`, `{:agg, op, grouping, param, expr}`,
      `{:bin, op, a, b, bool?}` (one side a number), `{:num, f}`; grouping nil, `{:by, [label]}` or
      `{:without, [label]}`
  """

  alias Ket.Error

  @max_bytes 8192
  @ranges ~w(count_over_time rate bytes_over_time bytes_rate sum_over_time avg_over_time min_over_time
             max_over_time quantile_over_time stddev_over_time stdvar_over_time first_over_time last_over_time)
  @unwrapped ~w(sum_over_time avg_over_time min_over_time max_over_time quantile_over_time stddev_over_time
                stdvar_over_time first_over_time last_over_time)
  @aggs ~w(sum avg min max count stddev stdvar topk bottomk)
  @unsupported_funs %{
    "absent_over_time" => "`absent_over_time`",
    "rate_counter" => "`rate_counter`",
    "label_replace" => "`label_replace`",
    "sort" => "`sort`",
    "sort_desc" => "`sort_desc`",
    "approx_topk" => "`approx_topk`"
  }
  @unsupported_stages %{
    "pattern" => "`| pattern`",
    "regexp" => "`| regexp`",
    "unpack" => "`| unpack`",
    "decolorize" => "`| decolorize`",
    "distinct" => "`| distinct`"
  }
  @ops ~w(|= |~ |> != !~ !> =~ == >= <= = > < + - * / % ^)
  @word ~r/\A[A-Za-z_][A-Za-z0-9_]*/
  @number ~r/\A[0-9]*\.?[0-9]+(?:[eE][+-]?[0-9]+)?/
  @dur_unit ~r/\A(?:ns|us|µs|ms|s|m|h|d|w|y)(?![A-Za-z])/u
  @dur_part ~r/\A(?:ns|us|µs|ms|s|m|h|d|w|y)/u
  @bytes_unit ~r/\A(?:[KkMmGgTtPpEe][Ii]?[Bb]|[Bb])(?![A-Za-z])/
  @label ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @doc "Parses a LogQL query of the subset."
  @spec parse(term()) :: {:ok, tuple()} | {:error, Error.t()}
  def parse(q) when is_binary(q) and byte_size(q) <= @max_bytes do
    toks = lex(String.trim(q), [])

    case expr(toks) do
      {{:log, _} = ast, []} -> {:ok, ast}
      {ast, []} -> metric_root(ast)
      {_ast, [t | _]} -> fail("unexpected #{show(t)}")
    end
  catch
    {:logql, msg, nil} -> {:error, Error.new(:invalid_input, "LogQL: " <> msg)}
    {:logql, msg, construct} -> unsupported_error(msg, construct)
  end

  def parse(q) when is_binary(q),
    do: {:error, Error.new(:invalid_input, "LogQL: the query is longer than #{@max_bytes} bytes")}

  def parse(_q), do: {:error, Error.new(:invalid_input, "LogQL: the query must be a string")}

  @doc "A selector alone (`{a=\"b\"}`, the `match[]` and `query` parameters of the label APIs)."
  @spec parse_selector(term()) :: {:ok, map()} | {:error, Error.t()}
  def parse_selector(q) do
    case parse(q) do
      {:ok, {:log, log}} -> {:ok, log}
      {:ok, _} -> {:error, Error.new(:invalid_input, "LogQL: expected a stream selector")}
      err -> err
    end
  end

  defp metric_root({:num, _}), do: fail("a query needs a stream selector")
  defp metric_root(ast), do: {:ok, {:metric, ast}}

  defp unsupported_error(msg, construct),
    do:
      {:error, Error.new(:invalid_input, "LogQL: unsupported #{msg}", %{unsupported: construct})}

  @doc "A duration (`5m`, `1h30m`, `250ms`, `1.5s`) in seconds, or `:error`."
  @spec duration_seconds(term()) :: {:ok, float()} | :error
  def duration_seconds(s) when is_binary(s) do
    case duration(String.trim(s), 0.0) do
      {secs, ""} when secs > 0 or s in ["0s", "0"] -> {:ok, secs}
      _ -> :error
    end
  end

  def duration_seconds(_s), do: :error

  @doc "A byte size (`5KB`, `1.5MiB`, `10B`) in bytes, or `:error` (go-humanize: KB is 1000, KiB 1024)."
  @spec bytes(term()) :: {:ok, float()} | :error
  def bytes(s) when is_binary(s) do
    s = String.trim(s)

    with [n] <- Regex.run(@number, s),
         rest = binary_part(s, byte_size(n), byte_size(s) - byte_size(n)),
         {:ok, mult} <- byte_unit(String.trim(rest)) do
      {:ok, to_float(n) * mult}
    else
      _ -> :error
    end
  end

  def bytes(_s), do: :error

  defp byte_unit(""), do: {:ok, 1.0}

  defp byte_unit(u) do
    u = String.downcase(u)
    pow = %{"k" => 1, "m" => 2, "g" => 3, "t" => 4, "p" => 5, "e" => 6}

    case u do
      "b" -> {:ok, 1.0}
      <<p, ?i, ?b>> -> mult(pow[<<p>>], 1024)
      <<p, ?b>> -> mult(pow[<<p>>], 1000)
      <<p>> -> mult(pow[<<p>>], 1000)
      _ -> :error
    end
  end

  defp mult(nil, _base), do: :error
  defp mult(n, base), do: {:ok, :math.pow(base, n)}

  # ---- lexer ----

  defp lex("", acc), do: Enum.reverse(acc)
  defp lex(<<c, rest::binary>>, acc) when c in [?\s, ?\t, ?\n, ?\r], do: lex(rest, acc)
  defp lex(<<?{, ?{, _::binary>>, _acc), do: fail("unexpected {{")
  defp lex(<<?{, rest::binary>>, acc), do: lex(rest, [:lbrace | acc])
  defp lex(<<?}, rest::binary>>, acc), do: lex(rest, [:rbrace | acc])
  defp lex(<<?(, rest::binary>>, acc), do: lex(rest, [:lparen | acc])

  defp lex(<<?|, c, rest::binary>>, acc) when c not in [?=, ?~, ?>],
    do: lex(<<c, rest::binary>>, [:bar | acc])

  defp lex(<<?|>>, acc), do: lex("", [:bar | acc])
  defp lex(<<?), rest::binary>>, acc), do: lex(rest, [:rparen | acc])
  defp lex(<<?[, rest::binary>>, acc), do: range_lit(rest, acc)
  defp lex(<<?,, rest::binary>>, acc), do: lex(rest, [:comma | acc])

  defp lex(<<?", rest::binary>>, acc) do
    {s, rest} = string(rest, "")
    lex(rest, [{:str, s} | acc])
  end

  defp lex(<<?`, rest::binary>>, acc) do
    case :binary.split(rest, "`") do
      [s, rest] -> lex(rest, [{:str, s} | acc])
      _ -> fail("unterminated string")
    end
  end

  defp lex(<<?-, ?-, rest::binary>>, acc) do
    case Regex.run(~r/\A[a-z-]+/, rest) do
      [flag] ->
        lex(binary_part(rest, byte_size(flag), byte_size(rest) - byte_size(flag)), [
          {:flag, flag} | acc
        ])

      nil ->
        fail("unexpected --")
    end
  end

  defp lex(<<d, _::binary>> = s, acc) when d in ?0..?9, do: number(s, acc)
  defp lex(<<?., d, _::binary>> = s, acc) when d in ?0..?9, do: number(s, acc)

  defp lex(s, acc) do
    case Regex.run(@word, s) do
      [w] -> lex(binary_part(s, byte_size(w), byte_size(s) - byte_size(w)), [{:word, w} | acc])
      nil -> symbol(s, acc)
    end
  end

  # `[5m]`: a range
  defp range_lit(s, acc) do
    case :binary.split(s, "]") do
      [inner, rest] ->
        case duration_seconds(inner) do
          {:ok, secs} when secs > 0 -> lex(rest, [{:range, round(secs * 1000)} | acc])
          _ -> range_error(inner)
        end

      _ ->
        fail("unterminated [")
    end
  end

  defp range_error(inner) do
    if String.contains?(inner, ":"),
      do: unsupported("subqueries", "[#{inner}]"),
      else: fail("invalid range [#{inner}]")
  end

  defp symbol(s, acc) do
    case Enum.find(@ops, &String.starts_with?(s, &1)) do
      nil ->
        fail("unexpected character #{inspect(String.first(s))}")

      op ->
        lex(binary_part(s, byte_size(op), byte_size(s) - byte_size(op)), [{:op, op} | acc])
    end
  end

  defp string(<<?", rest::binary>>, acc), do: {acc, rest}
  defp string(<<?\\, ?n, rest::binary>>, acc), do: string(rest, acc <> "\n")
  defp string(<<?\\, ?t, rest::binary>>, acc), do: string(rest, acc <> "\t")
  defp string(<<?\\, c::utf8, rest::binary>>, acc), do: string(rest, acc <> <<c::utf8>>)
  defp string(<<c::utf8, rest::binary>>, acc), do: string(rest, acc <> <<c::utf8>>)
  defp string(_, _acc), do: fail("unterminated string")

  # a number, a duration (`5m`, `1h30m`) or a byte size (`5KB`)
  defp number(s, acc) do
    [n] = Regex.run(@number, s)
    rest = binary_part(s, byte_size(n), byte_size(s) - byte_size(n))

    cond do
      Regex.match?(@dur_part, rest) and dur_full?(s) ->
        {secs, rest} = duration(s, 0.0)
        lex(rest, [{:dur, secs} | acc])

      (u = Regex.run(@bytes_unit, rest)) != nil ->
        [unit] = u
        {:ok, b} = bytes(n <> unit)

        lex(binary_part(rest, byte_size(unit), byte_size(rest) - byte_size(unit)), [
          {:bytes, b} | acc
        ])

      true ->
        lex(rest, [{:num, to_float(n)} | acc])
    end
  end

  # `5m` is a duration, `5mb` a byte size
  defp dur_full?(s) do
    {_secs, rest} = duration(s, 0.0)
    rest == "" or not Regex.match?(~r/\A[A-Za-z]/, rest)
  end

  defp duration(s, total) do
    with [n] <- Regex.run(@number, s),
         r = binary_part(s, byte_size(n), byte_size(s) - byte_size(n)),
         [u] <- Regex.run(@dur_unit, r) || Regex.run(@dur_part, r) do
      duration(
        binary_part(r, byte_size(u), byte_size(r) - byte_size(u)),
        total + to_float(n) * unit_s(u)
      )
    else
      _ -> {total, s}
    end
  end

  defp unit_s("ns"), do: 1.0e-9
  defp unit_s(u) when u in ["us", "µs"], do: 1.0e-6
  defp unit_s("ms"), do: 0.001
  defp unit_s("s"), do: 1.0
  defp unit_s("m"), do: 60.0
  defp unit_s("h"), do: 3600.0
  defp unit_s("d"), do: 86_400.0
  defp unit_s("w"), do: 604_800.0
  defp unit_s("y"), do: 31_536_000.0

  defp to_float(n) do
    {f, ""} = Float.parse(if String.starts_with?(n, "."), do: "0" <> n, else: n)
    f
  end

  # ---- expressions (binary operators by precedence) ----

  @levels [~w(or unless and), ~w(== != > >= < <=), ~w(+ -), ~w(* / %), ~w(^)]

  defp expr(toks), do: binary(toks, @levels)

  defp binary(toks, []), do: unary(toks)

  defp binary(toks, [ops | lower]) do
    {lhs, rest} = binary(toks, lower)
    binary_rest(lhs, rest, ops, lower)
  end

  defp binary_rest(lhs, [tok | rest] = toks, ops, lower) do
    case bin_op(tok, ops) do
      nil ->
        {lhs, toks}

      op when op in ~w(or unless and) ->
        unsupported("set operators", op)

      op ->
        {bool?, rest} = bool_modifier(rest)
        {rhs, rest} = binary(rest, lower)
        binary_rest(bin(op, lhs, rhs, bool?), rest, ops, lower)
    end
  end

  defp binary_rest(lhs, [], _ops, _lower), do: {lhs, []}

  defp bin_op({:op, op}, ops), do: if(op in ops, do: op)
  defp bin_op({:word, w}, ops), do: if(w in ops, do: w)
  defp bin_op(_tok, _ops), do: nil

  defp bool_modifier([{:word, "bool"} | rest]), do: {true, rest}
  defp bool_modifier(rest), do: {false, rest}

  defp bin(op, {:num, _} = a, {:num, _} = b, bool?), do: {:bin, op, a, b, bool?}
  # two constant vectors without labels match one to one: a constant and a vector
  defp bin(op, {:vector, n}, {:vector, _} = b, bool?), do: {:bin, op, {:num, n}, b, bool?}
  defp bin(op, {:num, _} = a, b, bool?), do: {:bin, op, a, metric(b), bool?}
  defp bin(op, a, {:num, _} = b, bool?), do: {:bin, op, metric(a), b, bool?}

  defp bin(_op, _a, _b, _bool?),
    do: unsupported("binary operations between two log metric queries", "vector op vector")

  defp metric({:log, _}),
    do: fail("a log query cannot be a metric operand: wrap it in a range function")

  defp metric(m), do: m

  defp unary([{:op, "-"} | rest]) do
    case unary(rest) do
      {{:num, n}, rest} -> {{:num, -n}, rest}
      {m, rest} -> {{:bin, "*", {:num, -1.0}, metric(m), false}, rest}
    end
  end

  defp unary([{:num, n} | rest]), do: {{:num, n}, rest}
  defp unary([{:word, "vector"}, :lparen, {:num, n}, :rparen | rest]), do: {{:vector, n}, rest}

  defp unary([:lparen | rest]) do
    case expr(rest) do
      {e, [:rparen | rest]} -> {e, rest}
      {_e, rest} -> expected(")", rest)
    end
  end

  defp unary([:lbrace | _] = toks), do: log_query(toks)
  defp unary([{:word, w} | rest]) when w in @ranges, do: range_fn(w, rest)
  defp unary([{:word, w} | rest]) when w in @aggs, do: agg(w, rest)

  defp unary([{:word, w} | _]) when is_map_key(@unsupported_funs, w),
    do: unsupported(@unsupported_funs[w], w)

  defp unary(toks), do: expected("a stream selector, a function or a number", toks)

  # ---- metric functions ----

  defp range_fn(fun, [:lparen | rest]) do
    {param, rest} = fn_param(fun, rest)
    {log, range, rest} = range_body(rest)

    rest =
      case rest do
        [:rparen | rest] -> rest
        rest -> expected(")", rest)
      end

    {grouping, rest} = grouping(rest)
    check_unwrap(fun, log, grouping)
    {{:range, fun, log, range, param, grouping}, rest}
  end

  defp range_fn(fun, toks), do: expected("( after #{fun}", toks)

  defp fn_param("quantile_over_time", [{:num, q}, :comma | rest]) when q >= 0 and q <= 1,
    do: {q, rest}

  defp fn_param("quantile_over_time", toks), do: expected("a quantile 0..1", toks)
  defp fn_param(_fun, rest), do: {nil, rest}

  # the range follows the selector or the whole pipeline (`{a="b"}[5m] | json` or `{a="b"} | json [5m]`)
  defp range_body(toks) do
    {selector, rest} = selector(toks)

    {range1, rest} =
      case rest do
        [{:range, ms} | rest] -> {ms, rest}
        rest -> {nil, rest}
      end

    {stages, rest} = stages(rest, [])

    case {range1, rest} do
      {nil, [{:range, ms} | rest]} -> {log(selector, stages), ms, rest}
      {ms, rest} when is_integer(ms) -> {log(selector, stages), ms, rest}
      {nil, rest} -> expected("a range such as [5m]", rest)
    end
  end

  defp check_unwrap(fun, %{stages: stages}, grouping) do
    unwrapped? = Enum.any?(stages, &match?({:unwrap, _, _}, &1))

    cond do
      fun in @unwrapped and not unwrapped? ->
        fail("#{fun} needs | unwrap <label>")

      fun not in @unwrapped and fun != "rate" and unwrapped? ->
        fail("#{fun} does not take | unwrap")

      grouping != nil and not unwrapped? ->
        fail("by/without after #{fun} needs | unwrap")

      true ->
        :ok
    end
  end

  defp agg(op, rest) do
    {g1, rest} = grouping(rest)

    rest =
      case rest do
        [:lparen | rest] -> rest
        rest -> expected("( after #{op}", rest)
      end

    {param, rest} = agg_param(op, rest)
    {inner, rest} = expr(rest)

    rest =
      case rest do
        [:rparen | rest] -> rest
        rest -> expected(")", rest)
      end

    {g2, rest} = grouping(rest)

    if g1 && g2, do: fail("#{op} has two by/without clauses")
    {{:agg, op, g1 || g2, param, metric(inner)}, rest}
  end

  defp agg_param(op, [{:num, k}, :comma | rest]) when op in ~w(topk bottomk) and k >= 1,
    do: {trunc(k), rest}

  defp agg_param(op, toks) when op in ~w(topk bottomk),
    do: expected("k, the first #{op} parameter", toks)

  defp agg_param(_op, rest), do: {nil, rest}

  defp grouping([{:word, kind} | rest]) when kind in ["by", "without"] do
    case rest do
      [:lparen | rest] ->
        {labels, rest} = labels(rest, [])
        {{String.to_existing_atom(kind), labels}, rest}

      rest ->
        expected("( after #{kind}", rest)
    end
  end

  defp grouping(rest), do: {nil, rest}

  defp labels([:rparen | rest], acc), do: {Enum.reverse(acc), rest}
  defp labels([{:word, l}, :comma | rest], acc), do: labels(rest, [l | acc])
  defp labels([{:word, l}, :rparen | rest], acc), do: {Enum.reverse([l | acc]), rest}
  defp labels(toks, _acc), do: expected("a label", toks)

  # ---- log queries ----

  defp log_query(toks) do
    {selector, rest} = selector(toks)

    case rest do
      [{:range, _} | _] ->
        fail("a range [..] belongs inside a range function such as count_over_time")

      rest ->
        {stages, rest} = stages(rest, [])
        {{:log, log(selector, stages)}, rest}
    end
  end

  defp log({source, matchers}, stages), do: %{source: source, matchers: matchers, stages: stages}

  defp selector([:lbrace | rest]) do
    {ms, rest} = matchers(rest, [])
    {source, ms} = source(ms)

    if source == :logs and not Enum.any?(ms, &positive?/1),
      do:
        fail("a stream selector needs at least one matcher that does not match the empty string")

    {{source, ms}, rest}
  end

  defp selector(toks), do: expected("{", toks)

  defp matchers([:rbrace | rest], acc), do: {Enum.reverse(acc), rest}

  defp matchers([{:word, l}, {:op, op}, {:str, v} | rest], acc) when op in ~w(= != =~ !~) do
    m = {l, op, v}
    if op in ~w(=~ !~), do: check_regex(v)

    case rest do
      [:comma | rest] -> matchers(rest, [m | acc])
      [:rbrace | rest] -> {Enum.reverse([m | acc]), rest}
      rest -> expected(", or }", rest)
    end
  end

  defp matchers(toks, _acc), do: expected("a label matcher such as service_name=\"x\"", toks)

  defp source(ms) do
    case Enum.split_with(ms, &(elem(&1, 0) == "__ket__")) do
      {[], ms} -> {:logs, ms}
      {[{_, "=", "events"}], ms} -> {:events, ms}
      {[{_, "=", "requests"}], ms} -> {:requests, ms}
      _ -> fail(~s(__ket__ takes one matcher: __ket__="events" or __ket__="requests"))
    end
  end

  # a matcher that excludes the empty value (the regex passed check_regex/1: at most 1024 bytes, no lookaround)
  # sobelow_skip ["DOS.Regex"]
  defp positive?({_l, op, v}) do
    case op do
      "=" -> v != ""
      "=~" -> not Regex.match?(Regex.compile!(v, "u"), "")
      _ -> false
    end
  end

  defp stages([{:op, op}, {:word, "ip"} | _], _acc) when op in ~w(|= !=),
    do: unsupported("IP line filters", "ip()")

  defp stages([{:op, op}, {:str, _} | _] = toks, acc) when op in ~w(|= != |~ !~) do
    {stage, rest} = line_filter(toks)
    stages(rest, [stage | acc])
  end

  defp stages([{:op, op} | _], _acc) when op in ~w(|> !>),
    do: unsupported("pattern line filters", op)

  defp stages([:bar | rest], acc), do: stage(rest, acc)
  defp stages(rest, acc), do: {Enum.reverse(acc), rest}

  defp line_filter([{:op, op}, {:str, v} | rest]) do
    kind =
      case op do
        "|=" -> :contains
        "!=" -> :not_contains
        "|~" -> :match
        "!~" -> :not_match
      end

    if kind in [:match, :not_match], do: check_regex(v)
    {alts, rest} = alternatives(rest, [v], kind)
    {{:line, kind, alts}, rest}
  end

  defp alternatives([{:word, "or"}, {:str, v} | rest], acc, kind) do
    if kind in [:match, :not_match], do: check_regex(v)
    alternatives(rest, acc ++ [v], kind)
  end

  defp alternatives(rest, acc, _kind), do: {acc, rest}

  defp stage([{:word, "json"} | rest], acc) do
    {params, rest} = params(rest, &json_path/1)
    stages(rest, [{:json, params} | acc])
  end

  defp stage([{:word, "logfmt"} | rest], acc) do
    {flags, rest} = flags(rest, [])
    {params, rest} = params(rest, &{:ok, &1})
    stages(rest, [{:logfmt, params, flags} | acc])
  end

  defp stage([{:word, "line_format"}, {:str, t} | rest], acc),
    do: stages(rest, [{:line_format, template(t)} | acc])

  defp stage([{:word, "label_format"} | rest], acc) do
    {formats, rest} = label_formats(rest, [])
    stages(rest, [{:label_format, formats} | acc])
  end

  defp stage([{:word, w} | rest], acc) when w in ["drop", "keep"] do
    {ms, rest} = drop_keep(rest, [])
    stages(rest, [{String.to_existing_atom(w), ms} | acc])
  end

  defp stage([{:word, "unwrap"} | rest], acc) do
    {stage, rest} = unwrap(rest)
    stages(rest, [stage | acc])
  end

  defp stage([{:word, w} | _], _acc) when is_map_key(@unsupported_stages, w),
    do: unsupported(@unsupported_stages[w], w)

  defp stage(toks, acc) do
    {c, rest} = label_or(toks)
    stages(rest, [{:label_filter, c} | acc])
  end

  @logfmt_flags %{"strict" => :strict, "keep-empty" => :keep_empty}

  defp flags([{:flag, f} | rest], acc) when is_map_key(@logfmt_flags, f),
    do: flags(rest, [@logfmt_flags[f] | acc])

  defp flags([{:flag, f} | _], _acc), do: fail("unknown logfmt flag --#{f}")
  defp flags(rest, acc), do: {acc, rest}

  # `| json a="x.y", b` / `| logfmt a="k"`: extracted label = expression (a bare label reads itself)
  defp params(toks, f, acc \\ [])

  defp params([{:word, l}, {:op, "="}, {:str, p} | rest], f, acc),
    do: params_next(rest, f, [{l, path!(f, p)} | acc])

  defp params([{:word, l} | rest], f, acc), do: params_next(rest, f, [{l, path!(f, l)} | acc])
  defp params(rest, _f, acc), do: {Enum.reverse(acc), rest}

  defp params_next([:comma | rest], f, acc), do: params(rest, f, acc)
  defp params_next(rest, _f, acc), do: {Enum.reverse(acc), rest}

  defp path!(f, p) do
    case f.(p) do
      {:ok, path} -> path
      :error -> fail("invalid extraction expression #{inspect(p)}")
    end
  end

  @doc false
  # a JSON path expression `a.b`, `a["b c"]`, `a[0]` as `[key | index]`
  def json_path(p), do: json_path(p, [])

  defp json_path("", acc) when acc != [], do: {:ok, Enum.reverse(acc)}

  defp json_path(<<"[\"", rest::binary>>, acc) do
    case :binary.split(rest, "\"]") do
      [k, rest] -> json_path(String.trim_leading(rest, "."), [k | acc])
      _ -> :error
    end
  end

  defp json_path(<<"[", rest::binary>>, acc) do
    case Integer.parse(rest) do
      {i, "]" <> rest} when i >= 0 -> json_path(String.trim_leading(rest, "."), [i | acc])
      _ -> :error
    end
  end

  defp json_path(p, acc) do
    case Regex.run(~r/\A[^.\[\]"]+/, p) do
      [k] ->
        json_path(
          p |> binary_part(byte_size(k), byte_size(p) - byte_size(k)) |> String.trim_leading("."),
          [k | acc]
        )

      nil ->
        :error
    end
  end

  defp label_formats([{:word, dst}, {:op, "="}, value | rest], acc) do
    f =
      case value do
        {:word, src} -> {dst, {:rename, src}}
        {:str, t} -> {dst, {:tpl, template(t)}}
        t -> expected("a label or a template", [t])
      end

    case rest do
      [:comma | rest] -> label_formats(rest, [f | acc])
      rest -> {Enum.reverse([f | acc]), rest}
    end
  end

  defp label_formats(toks, _acc), do: expected("dst=src or dst=\"{{.label}}\"", toks)

  defp drop_keep([{:word, l}, {:op, op}, {:str, v} | rest], acc) when op in ~w(= != =~ !~) do
    if op in ~w(=~ !~), do: check_regex(v)
    drop_keep_next(rest, [{l, {op, v}} | acc])
  end

  defp drop_keep([{:word, l} | rest], acc), do: drop_keep_next(rest, [{l, nil} | acc])
  defp drop_keep(toks, _acc), do: expected("a label", toks)

  defp drop_keep_next([:comma | rest], acc), do: drop_keep(rest, acc)
  defp drop_keep_next(rest, acc), do: {Enum.reverse(acc), rest}

  defp unwrap([{:word, conv}, :lparen, {:word, l}, :rparen | rest])
       when conv in ["duration", "duration_seconds"],
       do: {{:unwrap, l, :duration}, rest}

  defp unwrap([{:word, "bytes"}, :lparen, {:word, l}, :rparen | rest]),
    do: {{:unwrap, l, :bytes}, rest}

  defp unwrap([{:word, l} | rest]), do: {{:unwrap, l, nil}, rest}
  defp unwrap(toks), do: expected("a label to unwrap", toks)

  # label filters: `or` binds loosest, then `and` / `,` / juxtaposition
  defp label_or(toks) do
    {a, rest} = label_and(toks)

    case rest do
      [{:word, "or"} | rest] ->
        {b, rest} = label_or(rest)
        {{:or, a, b}, rest}

      rest ->
        {a, rest}
    end
  end

  defp label_and(toks) do
    {a, rest} = label_atom(toks)

    case rest do
      [{:word, "and"} | rest] -> and_rest(a, rest)
      [:comma | rest] -> and_rest(a, rest)
      [{:word, w} | _] = rest when w not in ["or", "and", "by", "without"] -> and_rest(a, rest)
      [:lparen | _] = rest -> and_rest(a, rest)
      rest -> {a, rest}
    end
  end

  defp and_rest(a, rest) do
    {b, rest} = label_and(rest)
    {{:and, a, b}, rest}
  end

  defp label_atom([:lparen | rest]) do
    case label_or(rest) do
      {c, [:rparen | rest]} -> {c, rest}
      {_c, rest} -> expected(")", rest)
    end
  end

  defp label_atom([{:word, _l}, {:op, _}, {:word, "ip"} | _]),
    do: unsupported("IP label filters", "ip()")

  defp label_atom([{:word, l}, {:op, op}, {:op, "-"}, {:num, n} | rest])
       when op in ~w(== != > >= < <=),
       do: {{:cmp, l, op, {:num, -n}}, rest}

  defp label_atom([{:word, l}, {:op, op}, value | rest]) when op in ~w(= != =~ !~ == > >= < <=),
    do: {{:cmp, l, op, cmp_value(op, value)}, rest}

  defp label_atom(toks), do: expected("a label filter such as level=\"error\"", toks)

  defp cmp_value(op, {:str, s}) when op in ~w(= != =~ !~ ==) do
    if op in ~w(=~ !~), do: check_regex(s)
    {:str, s}
  end

  defp cmp_value(op, {:str, _}), do: fail("#{op} compares numbers, durations or byte sizes")
  defp cmp_value(op, _v) when op in ~w(=~ !~), do: fail("#{op} takes a string")
  defp cmp_value(_op, {:num, n}), do: {:num, n}
  defp cmp_value(_op, {:dur, s}), do: {:dur, s}
  defp cmp_value(_op, {:bytes, b}), do: {:bytes, b}
  defp cmp_value(_op, v), do: expected("a value", [v])

  # `{{.label}}` and `{{__line__}}` only; template functions are refused
  @doc false
  def template(t) do
    ~r/\{\{-?\s*(.*?)\s*-?\}\}/s
    |> Regex.split(t, include_captures: true)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&template_part/1)
  end

  defp template_part("{{" <> _ = part) do
    [_, inner] = Regex.run(~r/\{\{-?\s*(.*?)\s*-?\}\}/s, part)

    cond do
      inner == "__line__" ->
        :line

      Regex.match?(~r/\A\.[A-Za-z_][A-Za-z0-9_]*\z/, inner) ->
        {:label, binary_part(inner, 1, byte_size(inner) - 1)}

      true ->
        unsupported("template functions", inner)
    end
  end

  defp template_part(text), do: text

  # RE2 parity: no lookaround or backreferences; compiled here to check the syntax
  # sobelow_skip ["DOS.Regex"]
  defp check_regex(re) do
    cond do
      byte_size(re) > 1024 ->
        fail("the regex is longer than 1024 bytes")

      re =~ ~r/\(\?[=!<]|\\[1-9]/ ->
        fail("unsupported regex: lookaround and backreferences are not RE2")

      match?({:error, _}, Regex.compile(re, "u")) ->
        fail("invalid regex #{inspect(re)}")

      true ->
        :ok
    end
  end

  @doc "A valid label name."
  def label?(l), do: is_binary(l) and Regex.match?(@label, l)

  # ---- errors ----

  defp expected(what, [t | _]), do: fail("expected #{what}, got #{show(t)}")
  defp expected(what, []), do: fail("expected #{what}, got the end of the query")

  defp show({:word, w}), do: w
  defp show({:op, o}), do: o
  defp show({:str, s}), do: inspect(s)
  defp show({:num, n}), do: to_string(n)
  defp show({:dur, s}), do: "#{s}s"
  defp show({:bytes, b}), do: "#{b}B"
  defp show({:range, ms}), do: "[#{ms}ms]"
  defp show({:flag, f}), do: "--" <> f

  defp show(t),
    do:
      Map.get(%{lbrace: "{", rbrace: "}", lparen: "(", rparen: ")", comma: ",", bar: "|"}, t, "?")

  defp fail(msg), do: throw({:logql, msg, nil})
  defp unsupported(msg, construct), do: throw({:logql, msg, construct})
end
