defmodule Ket.Obs.TraceQL.Parser do
  @moduledoc """
  The TraceQL subset of 21 §5.3.2 as an AST. `parse/1` answers `{:ok, query}` or `{:error, %Ket.Error{}}`
  (`invalid_input`, a 400): a syntax error names the token, a construct outside the subset names the construct
  (`details.unsupported`), never a silently different answer.

  A query is `%{expr: spanset, stages: [stage], metrics: nil | metrics}`:

    * spanset: `{:filter, cond}` (`{ … }`), `{:and, a, b}` / `{:or, a, b}` (spanset `&&` / `||`),
      `{:struct, :child | :descendant | :parent | :ancestor | :sibling, a, b}` (`>`, `>>`, `<`, `<<`, `~`),
      `{:sub, query}` (a parenthesized query with its own stages)
    * cond: `true`, `{:and, a, b}`, `{:or, a, b}`, `{:not, c}`, `{:cmp, op, field, value}` (`op` one of `=`, `!=`,
      `>`, `>=`, `<`, `<=`, `=~`, `!~`), `{:exists, field}` (`!= nil`)
    * field: `{:intrinsic, name}` (`:name`, `:status`, `:status_message`, `:kind`, `:duration`, `:span_id`,
      `:parent_id`, `:trace_id`, `:root_name`, `:root_service`, `:trace_duration`) or `{:attr, :span | :resource |
      :any, key}`
    * value: `{:str, s}`, `{:num, n}`, `{:dur, ns}`, `{:bool, b}`, `{:status, 0..2}`, `{:kind, 0..5}`
    * stage: `{:filter, cond}` (`| { … }`), `{:agg, :count | :avg | :min | :max | :sum, field | nil, op, value}`,
      `{:select, [field]}`, `{:by, [field]}`
    * metrics: `%{fun: :rate | :count_over_time | :quantile_over_time | :histogram_over_time | :min_over_time |
      :max_over_time | :avg_over_time | :sum_over_time, field: field | nil, quantiles: [float], by: [field]}`
  """

  alias Ket.Error

  @max_bytes 8192
  @punct %{?{ => :lbrace, ?} => :rbrace, ?( => :lparen, ?) => :rparen, ?, => :comma}

  @intrinsics %{
    "name" => :name,
    "status" => :status,
    "statusMessage" => :status_message,
    "kind" => :kind,
    "duration" => :duration,
    "rootName" => :root_name,
    "rootServiceName" => :root_service,
    "traceDuration" => :trace_duration,
    "span:name" => :name,
    "span:status" => :status,
    "span:statusMessage" => :status_message,
    "span:kind" => :kind,
    "span:duration" => :duration,
    "span:id" => :span_id,
    "span:parentID" => :parent_id,
    "trace:id" => :trace_id,
    "trace:rootName" => :root_name,
    "trace:rootService" => :root_service,
    "trace:duration" => :trace_duration
  }
  @statuses %{"unset" => 0, "ok" => 1, "error" => 2}
  @kinds %{
    "unspecified" => 0,
    "internal" => 1,
    "server" => 2,
    "client" => 3,
    "producer" => 4,
    "consumer" => 5
  }
  @struct_ops %{
    ">" => :child,
    ">>" => :descendant,
    "<" => :parent,
    "<<" => :ancestor,
    "~" => :sibling
  }
  @cmp_ops ~w(= != > >= < <= =~ !~)
  @aggs %{"count" => :count, "avg" => :avg, "min" => :min, "max" => :max, "sum" => :sum}
  @metrics %{
    "rate" => :rate,
    "count_over_time" => :count_over_time,
    "quantile_over_time" => :quantile_over_time,
    "histogram_over_time" => :histogram_over_time,
    "min_over_time" => :min_over_time,
    "max_over_time" => :max_over_time,
    "avg_over_time" => :avg_over_time,
    "sum_over_time" => :sum_over_time
  }
  @unsupported_funs %{
    "coalesce" => "`| coalesce()`",
    "compare" => "`compare()`",
    "topk" => "`topk()`",
    "bottomk" => "`bottomk()`",
    "with" => "exemplars and query hints (`with`)",
    "exemplars" => "exemplars"
  }
  # longest first
  @symbols ~w(&>> &<< !>> !<< &> &< &~ !> !< != !~ =~ >= <= >> << && || = > < ~ ! + - * / % ^)
  @word ~r/\A[A-Za-z_][A-Za-z0-9_]*/
  @attr_name ~r/\A[A-Za-z0-9_.\-\/@]+/
  @number ~r/\A[0-9]*\.?[0-9]+(?:[eE][+-]?[0-9]+)?/
  @unit ~r/\A(?:ns|us|µs|ms|s|m|h)/u

  @doc "Every intrinsic name the subset accepts, as Tempo's tag listing shows them."
  def intrinsics,
    do: ~w(name status statusMessage kind duration rootName rootServiceName traceDuration)

  @doc "The span kinds by name (`kind = server`)."
  def kinds, do: @kinds

  @doc "The span statuses by name (`status = error`)."
  def statuses, do: @statuses

  @doc "Parses a TraceQL query of the subset."
  @spec parse(term()) :: {:ok, map()} | {:error, Error.t()}
  def parse(q) when is_binary(q) and byte_size(q) <= @max_bytes do
    toks = lex(String.trim(q), [])

    case query(toks) do
      {ast, []} -> {:ok, ast}
      {_ast, [t | _]} -> fail("unexpected #{show(t)}")
    end
  catch
    {:traceql, msg, nil} -> {:error, Error.new(:invalid_input, "TraceQL: " <> msg)}
    {:traceql, msg, construct} -> unsupported_error(msg, construct)
  end

  def parse(q) when is_binary(q),
    do:
      {:error, Error.new(:invalid_input, "TraceQL: the query is longer than #{@max_bytes} bytes")}

  def parse(_q), do: {:error, Error.new(:invalid_input, "TraceQL: the query must be a string")}

  defp unsupported_error(msg, construct),
    do:
      {:error,
       Error.new(:invalid_input, "TraceQL: unsupported #{msg}", %{unsupported: construct})}

  @doc "A TraceQL string literal of `s` (quotes and backslashes escaped): Jaeger and legacy Tempo search build queries."
  @spec quote_string(String.t()) :: String.t()
  def quote_string(s),
    do: ~s(") <> (s |> String.replace("\\", "\\\\") |> String.replace(~s("), ~s(\\"))) <> ~s(")

  @doc "A Go duration (`100ms`, `1.5s`, `1h30m`) in nanoseconds, or `:error`."
  @spec parse_duration(term()) :: {:ok, integer()} | :error
  def parse_duration(s) when is_binary(s) do
    case duration(String.trim(s)) do
      {ns, ""} when ns > 0 or s == "0s" -> {:ok, ns}
      _ -> :error
    end
  end

  def parse_duration(_s), do: :error

  # ---- lexer ----

  defp lex("", acc), do: Enum.reverse(acc)

  defp lex(<<c, rest::binary>>, acc) when c in [?\s, ?\t, ?\n, ?\r], do: lex(rest, acc)

  defp lex(<<c, _::binary>>, _acc) when c in [?[, ?]],
    do: unsupported("arrays in attribute values", <<c>>)

  defp lex(<<?|, rest::binary>>, acc) do
    case pipe_or_or(rest) do
      :or -> lex(binary_part(rest, 1, byte_size(rest) - 1), [:or | acc])
      tok -> lex(rest, [tok | acc])
    end
  end

  defp lex(<<c, rest::binary>>, acc) when is_map_key(@punct, c), do: lex(rest, [@punct[c] | acc])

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

  # `.5` is a number, `.http.method` an unscoped attribute
  defp lex(<<?., d, _::binary>> = s, acc) when d in ?0..?9, do: number(s, acc)
  defp lex(<<?., rest::binary>>, acc), do: attr(:any, rest, acc)
  defp lex(<<d, _::binary>> = s, acc) when d in ?0..?9, do: number(s, acc)

  defp lex(<<?-, d, _::binary>> = s, [prev | _] = acc) when d in ?0..?9 do
    if value_position?(prev), do: number(s, acc), else: symbol(s, acc)
  end

  defp lex(s, acc) do
    case Regex.run(@word, s) do
      [w] -> word(w, binary_part(s, byte_size(w), byte_size(s) - byte_size(w)), acc)
      nil -> symbol(s, acc)
    end
  end

  defp pipe_or_or(<<?|, _::binary>>), do: :or
  defp pipe_or_or(_), do: :pipe

  defp value_position?({:sym, _}), do: true
  defp value_position?(t), do: t in [:lparen, :comma]

  defp symbol(s, acc) do
    case Enum.find(@symbols, &String.starts_with?(s, &1)) do
      nil ->
        fail("unexpected character #{inspect(String.first(s))}")

      sym ->
        lex(binary_part(s, byte_size(sym), byte_size(s) - byte_size(sym)), [{:sym, sym} | acc])
    end
  end

  defp string(<<?", rest::binary>>, acc), do: {acc, rest}
  defp string(<<?\\, ?n, rest::binary>>, acc), do: string(rest, acc <> "\n")
  defp string(<<?\\, ?t, rest::binary>>, acc), do: string(rest, acc <> "\t")
  defp string(<<?\\, c::utf8, rest::binary>>, acc), do: string(rest, acc <> <<c::utf8>>)
  defp string(<<c::utf8, rest::binary>>, acc), do: string(rest, acc <> <<c::utf8>>)
  defp string(_, _acc), do: fail("unterminated string")

  defp number(s, acc) do
    {sign, s} =
      case s do
        <<?-, r::binary>> -> {-1, r}
        _ -> {1, s}
      end

    [n] = Regex.run(@number, s)
    rest = binary_part(s, byte_size(n), byte_size(s) - byte_size(n))

    case Regex.run(@unit, rest) do
      [_] ->
        {ns, rest} = duration(s)
        lex(rest, [{:dur, sign * ns} | acc])

      nil ->
        lex(rest, [{:num, sign * to_number(n)} | acc])
    end
  end

  # Go durations, composite like 1h30m
  defp duration(s, total \\ 0) do
    with [n] <- Regex.run(@number, s),
         r = binary_part(s, byte_size(n), byte_size(s) - byte_size(n)),
         [u] <- Regex.run(@unit, r) do
      ns = round(to_number(n) * unit_ns(u))
      duration(binary_part(r, byte_size(u), byte_size(r) - byte_size(u)), total + ns)
    else
      _ -> {total, s}
    end
  end

  defp unit_ns("ns"), do: 1
  defp unit_ns(u) when u in ["us", "µs"], do: 1_000
  defp unit_ns("ms"), do: 1_000_000
  defp unit_ns("s"), do: 1_000_000_000
  defp unit_ns("m"), do: 60_000_000_000
  defp unit_ns("h"), do: 3_600_000_000_000

  defp to_number(n) do
    case Integer.parse(n) do
      {i, ""} ->
        i

      _ ->
        {f, ""} = Float.parse(if String.starts_with?(n, "."), do: "0" <> n, else: n)
        f
    end
  end

  @attr_scopes %{"span" => :span, "resource" => :resource}
  @bad_scopes %{
    "event" => "`event:` and `event.` scoped attributes",
    "link" => "`link:` and `link.` scoped attributes",
    "instrumentation" => "the `instrumentation:` scope",
    "parent" => "`parent.` scoped attributes"
  }

  defp word(w, <<?., rest::binary>>, acc) when is_map_key(@attr_scopes, w),
    do: attr(@attr_scopes[w], rest, acc)

  defp word(w, <<sep, _::binary>>, _acc) when is_map_key(@bad_scopes, w) and sep in [?., ?:],
    do: unsupported(@bad_scopes[w], w <> <<sep>>)

  defp word(w, <<?:, rest::binary>>, acc) when w in ["span", "trace"] do
    case Regex.run(@word, rest) do
      [n] ->
        lex(binary_part(rest, byte_size(n), byte_size(rest) - byte_size(n)), [
          {:ident, w <> ":" <> n} | acc
        ])

      nil ->
        fail("expected an intrinsic after #{w}:")
    end
  end

  defp word(w, rest, acc), do: lex(rest, [{:ident, w} | acc])

  defp attr(scope, <<?", rest::binary>>, acc) do
    {name, rest} = string(rest, "")
    lex(rest, [{:attr, scope, name} | acc])
  end

  defp attr(scope, rest, acc) do
    case Regex.run(@attr_name, rest) do
      [name] ->
        lex(binary_part(rest, byte_size(name), byte_size(rest) - byte_size(name)), [
          {:attr, scope, name} | acc
        ])

      nil ->
        fail("expected an attribute name after `.`")
    end
  end

  # ---- parser: spansets ----

  defp query(toks) do
    {expr, rest} = spanset_or(toks)
    {stages, metrics, rest} = stages(rest, [])
    {%{expr: expr, stages: stages, metrics: metrics}, rest}
  end

  defp spanset_or(toks) do
    {a, rest} = spanset_and(toks)
    spanset_or_more(a, rest)
  end

  defp spanset_or_more(a, [:or | rest]) do
    {b, rest} = spanset_and(rest)
    spanset_or_more({:or, a, b}, rest)
  end

  defp spanset_or_more(a, rest), do: {a, rest}

  defp spanset_and(toks) do
    {a, rest} = structural(toks)
    spanset_and_more(a, rest)
  end

  defp spanset_and_more(a, [{:sym, "&&"} | rest]) do
    {b, rest} = structural(rest)
    spanset_and_more({:and, a, b}, rest)
  end

  defp spanset_and_more(a, rest), do: {a, rest}

  defp structural(toks) do
    {first, rest} = primary(toks)
    {chain, rest} = struct_chain(rest, [])
    check_chain(Enum.map(chain, &elem(&1, 0)))

    expr =
      Enum.reduce(chain, first, fn {op, b}, a -> {:struct, Map.fetch!(@struct_ops, op), a, b} end)

    {expr, rest}
  end

  defp struct_chain([{:sym, op} | rest], acc) when is_map_key(@struct_ops, op) do
    {b, rest} = primary(rest)
    struct_chain(rest, [{op, b} | acc])
  end

  defp struct_chain([{:sym, op} | _], _acc) when op in ~w(&> &>> &< &<< &~),
    do: unsupported("union structural operators (`&>>`)", op)

  defp struct_chain([{:sym, op} | _], _acc) when op in ~w(!> !>> !< !<< !~),
    do: unsupported("negated structural operators (`#{op}`)", op)

  defp struct_chain(rest, acc), do: {Enum.reverse(acc), rest}

  defp check_chain(ops) when length(ops) < 2, do: :ok

  defp check_chain(ops) do
    cond do
      Enum.any?(ops, &(&1 in [">>", "<<"])) ->
        unsupported("`>>`/`<<` beyond one level of descendant", Enum.join(ops, " "))

      Enum.all?(ops, &(&1 == "~")) ->
        unsupported("sibling `~` with three operands", "~ ~")

      true ->
        :ok
    end
  end

  defp primary([:lbrace, :rbrace | rest]), do: {{:filter, true}, rest}

  defp primary([:lbrace | rest]) do
    {c, rest} = cond_or(rest)

    case rest do
      [:rbrace | rest] -> {{:filter, c}, rest}
      _ -> expected("}", rest)
    end
  end

  defp primary([:lparen | rest]) do
    {q, rest} = query(rest)

    if q.metrics, do: unsupported("a metrics function inside parentheses", "(")

    case {q, rest} do
      {%{expr: e, stages: []}, [:rparen | rest]} -> {e, rest}
      {q, [:rparen | rest]} -> {{:sub, q}, rest}
      {_, rest} -> expected(")", rest)
    end
  end

  defp primary(rest), do: expected("a spanset `{ … }`", rest)

  # ---- parser: pipeline stages ----

  defp stages([:pipe | rest], acc) do
    case rest do
      [:lbrace | _] ->
        {{:filter, c}, rest} = primary(rest)
        stages(rest, [{:filter, c} | acc])

      [{:ident, f}, :lparen | rest] ->
        stage(f, rest, acc)

      _ ->
        expected("a pipeline stage", rest)
    end
  end

  defp stages(rest, acc), do: {Enum.reverse(acc), nil, rest}

  defp stage(f, _rest, _acc) when is_map_key(@unsupported_funs, f),
    do: unsupported(@unsupported_funs[f], f)

  defp stage("count", [:rparen | rest], acc) do
    {op, v, rest} = agg_cmp(rest)
    stages(rest, [{:agg, :count, nil, op, v} | acc])
  end

  defp stage(f, rest, acc) when is_map_key(@aggs, f) do
    {field, rest} = field(rest)
    rest = close(rest)
    {op, v, rest} = agg_cmp(rest)
    stages(rest, [{:agg, Map.fetch!(@aggs, f), field, op, v} | acc])
  end

  defp stage(f, rest, acc) when f in ["select", "by"] do
    {fields, rest} = field_list(rest, [])
    stages(rest, [{String.to_existing_atom(f), fields} | acc])
  end

  defp stage(f, rest, acc) when is_map_key(@metrics, f) do
    fun = Map.fetch!(@metrics, f)
    {field, qs, rest} = metric_args(fun, rest)
    {by, rest} = metric_by(rest)

    case rest do
      [:pipe | _] -> unsupported("pipeline stages after a metrics function", "|")
      _ -> :ok
    end

    {Enum.reverse(acc), %{fun: fun, field: field, quantiles: qs, by: by}, rest}
  end

  defp stage(f, _rest, _acc), do: unsupported("function `#{f}()`", f)

  defp agg_cmp([{:sym, op} | rest]) when op in ~w(= != > >= < <=) do
    case rest do
      [{t, v} | rest] when t in [:num, :dur] -> {op, {t, v}, rest}
      _ -> expected("a number or duration", rest)
    end
  end

  defp agg_cmp(rest), do: expected("a comparison of the aggregate", rest)

  defp metric_args(fun, [:rparen | rest]) when fun in [:rate, :count_over_time],
    do: {nil, [], rest}

  defp metric_args(fun, _rest) when fun in [:rate, :count_over_time],
    do: fail("#{fun}() takes no arguments")

  defp metric_args(:quantile_over_time, rest) do
    {field, rest} = field(rest)
    {qs, rest} = quantiles(rest, [])
    if qs == [], do: fail("quantile_over_time() needs at least one quantile")
    {field, qs, rest}
  end

  defp metric_args(_fun, rest) do
    {field, rest} = field(rest)
    {field, [], close(rest)}
  end

  defp quantiles([:comma, {:num, q} | rest], acc) when q >= 0 and q <= 1,
    do: quantiles(rest, [q * 1.0 | acc])

  defp quantiles([:comma | rest], _acc), do: expected("a quantile between 0 and 1", rest)
  defp quantiles([:rparen | rest], acc), do: {Enum.reverse(acc), rest}
  defp quantiles(rest, _acc), do: expected(")", rest)

  defp metric_by([{:ident, "by"}, :lparen | rest]), do: field_list(rest, [])
  defp metric_by([{:ident, "with"} | _]), do: unsupported(@unsupported_funs["with"], "with")
  defp metric_by(rest), do: {[], rest}

  defp field_list(toks, acc) do
    {f, rest} = field(toks)

    case rest do
      [:comma | rest] -> field_list(rest, [f | acc])
      [:rparen | rest] -> {Enum.reverse([f | acc]), rest}
      _ -> expected(")", rest)
    end
  end

  defp close([:rparen | rest]), do: rest
  defp close(rest), do: expected(")", rest)

  # ---- parser: conditions ----

  defp cond_or(toks) do
    {a, rest} = cond_and(toks)
    cond_or_more(a, rest)
  end

  defp cond_or_more(a, [:or | rest]) do
    {b, rest} = cond_and(rest)
    cond_or_more({:or, a, b}, rest)
  end

  defp cond_or_more(a, rest), do: {a, rest}

  defp cond_and(toks) do
    {a, rest} = cond_unary(toks)
    cond_and_more(a, rest)
  end

  defp cond_and_more(a, [{:sym, "&&"} | rest]) do
    {b, rest} = cond_unary(rest)
    cond_and_more({:and, a, b}, rest)
  end

  defp cond_and_more(a, rest), do: {a, rest}

  defp cond_unary([{:sym, "!"} | rest]) do
    {c, rest} = cond_unary(rest)
    {{:not, c}, rest}
  end

  defp cond_unary([:lparen | rest]) do
    {c, rest} = cond_or(rest)
    {c, close(rest)}
  end

  defp cond_unary([{:ident, b} | rest]) when b in ["true", "false"] do
    case rest do
      [{:sym, op} | _] when op in @cmp_ops -> unsupported("comparisons of a literal", b)
      _ -> {if(b == "true", do: true, else: {:not, true}), rest}
    end
  end

  defp cond_unary(toks) do
    {f, rest} = field(toks)

    case rest do
      [{:sym, op} | rest] when op in @cmp_ops -> comparison(f, op, rest)
      [{:sym, op} | _] when op in ~w(+ - * / % ^) -> unsupported("arithmetic", op)
      _ -> unsupported("a field without a comparison", show_field(f))
    end
  end

  defp comparison(f, op, [{:ident, "nil"} | rest]) do
    if op == "!=",
      do: {{:exists, f}, rest},
      else: unsupported("`nil` comparisons other than `!= nil`", "#{op} nil")
  end

  defp comparison(f, op, toks) do
    {v, rest} = value(f, toks)

    case rest do
      [{:sym, a} | _] when a in ~w(+ - * / % ^) -> unsupported("arithmetic", a)
      _ -> :ok
    end

    check_op(f, op, v)
    {{:cmp, op, f, v}, rest}
  end

  defp check_op(_f, op, {t, _}) when op in ["=~", "!~"] and t != :str,
    do: fail("#{op} needs a string")

  defp check_op({:intrinsic, i}, op, _v) when i in [:status, :kind] and op not in ["=", "!="],
    do: fail("#{i} compares with = or !=")

  defp check_op(_f, _op, _v), do: :ok

  defp value(_f, [{t, v} | rest]) when t in [:str, :num, :dur], do: {{t, v}, rest}
  defp value(_f, [{:ident, "true"} | rest]), do: {{:bool, true}, rest}
  defp value(_f, [{:ident, "false"} | rest]), do: {{:bool, false}, rest}

  defp value({:intrinsic, :status}, [{:ident, s} | rest]) when is_map_key(@statuses, s),
    do: {{:status, @statuses[s]}, rest}

  defp value({:intrinsic, :kind}, [{:ident, k} | rest]) when is_map_key(@kinds, k),
    do: {{:kind, @kinds[k]}, rest}

  defp value(_f, [{:attr, _, _} | _]), do: unsupported("comparing two fields", "field op field")

  defp value(_f, [{:ident, i} | _]) when i != "nil",
    do: unsupported("comparing two fields", "field op #{i}")

  defp value(_f, rest), do: expected("a value", rest)

  defp field([{:attr, scope, name} | rest]), do: {attr_field(scope, name), rest}

  defp field([{:ident, i} | rest]) do
    case Map.fetch(@intrinsics, i) do
      {:ok, f} -> {{:intrinsic, f}, rest}
      :error -> unsupported("intrinsic `#{i}`", i)
    end
  end

  defp field(rest), do: expected("a field", rest)

  # `resource.service.name` is a column
  defp attr_field(scope, "service.name") when scope in [:resource, :any],
    do: {:intrinsic, :service}

  defp attr_field(scope, name), do: {:attr, scope, name}

  defp show_field({:intrinsic, i}), do: to_string(i)
  defp show_field({:attr, s, n}), do: "#{s}.#{n}"

  # ---- errors ----

  defp expected(what, [t | _]), do: fail("expected #{what}, got #{show(t)}")
  defp expected(what, []), do: fail("expected #{what}, got the end of the query")

  defp show({:sym, s}), do: "`#{s}`"
  defp show({:ident, s}), do: "`#{s}`"
  defp show({:attr, s, n}), do: "`#{s}.#{n}`"
  defp show({t, v}) when t in [:str, :num, :dur], do: inspect(v)
  defp show(t), do: "`#{tok_text(t)}`"

  defp tok_text(:lbrace), do: "{"
  defp tok_text(:rbrace), do: "}"
  defp tok_text(:lparen), do: "("
  defp tok_text(:rparen), do: ")"
  defp tok_text(:comma), do: ","
  defp tok_text(:pipe), do: "|"
  defp tok_text(:or), do: "||"

  defp fail(msg), do: throw({:traceql, msg, nil})
  defp unsupported(what, construct), do: throw({:traceql, what, construct})
end
