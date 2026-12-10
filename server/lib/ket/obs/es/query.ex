defmodule Ket.Obs.ES.Query do
  @moduledoc """
  The Elasticsearch query DSL subset (21 §5.3.5) as a SQL condition over an index's table: `bool` (`must`,
  `filter`, `should` with `minimum_should_match`, `must_not`), `term`, `terms`, `match`, `match_phrase`, `range`,
  `exists`, `prefix`, `wildcard`, `ids`, `match_all`, `match_none` and `query_string` (`Ket.Obs.ES.Lucene`).
  Any other query is a `parsing_exception`.

  Text fields (`message`, `status.message`) match case-insensitively by substring: `match` per word (any word, or
  all with `operator: and`), `match_phrase` and `term` the whole value. Keyword fields compare exactly; numbers as
  numbers; `@timestamp` takes epoch milliseconds (`format: epoch_second` for seconds), ISO dates and date math
  (`now`, `now-15m`, `now-1d/d`). A field the index does not have matches nothing, as an unmapped field.

  Errors are thrown as `{:es, type, reason}` and caught by `Ket.Obs.ES`. Every value is a bound parameter and
  attribute keys are quoted literals (`json_scalar`) or parameters (map keys).
  """

  alias Ket.Obs.ES.{Indices, Lucene}

  @masked "[masked]"

  @doc "A fresh compile state for `index`; `masked` is the set of masked keys (nil with pii:read)."
  def state(index, masked, now_ms \\ System.os_time(:millisecond)),
    do: %{index: index, masked: masked, params: %{}, n: 0, now: now_ms}

  @doc "The masked value text."
  def masked_text, do: @masked

  @doc "Compiles a query object (nil: every document): `{sql, state}`."
  @spec compile(map() | nil, map()) :: {String.t(), map()}
  def compile(nil, st), do: {"true", st}
  def compile(q, st) when is_map(q) and map_size(q) == 1, do: q |> Enum.at(0) |> clause(st)
  def compile(q, _st), do: fail("query malformed, must start with start_object: #{inspect(q)}")

  defp clause({"match_all", _}, st), do: {"true", st}
  defp clause({"match_none", _}, st), do: {"false", st}
  defp clause({"bool", b}, st) when is_map(b), do: bool(b, st)
  defp clause({"term", spec}, st), do: field_value(spec, st, &term/4)
  defp clause({"terms", spec}, st), do: terms(spec, st)
  defp clause({"match", spec}, st), do: field_value(spec, st, &match/4, "query")
  defp clause({"match_phrase", spec}, st), do: field_value(spec, st, &phrase/4, "query")
  defp clause({"range", spec}, st), do: range(spec, st)
  defp clause({"exists", %{"field" => f}}, st), do: exists(f, st)
  defp clause({"prefix", spec}, st), do: field_value(spec, st, &prefix/4)
  defp clause({"wildcard", spec}, st), do: field_value(spec, st, &wildcard/4)
  defp clause({"ids", %{"values" => ids}}, st) when is_list(ids), do: ids(ids, st)

  defp clause({"query_string", %{"query" => q} = spec}, st) when is_binary(q),
    do: query_string(q, spec, st)

  defp clause({type, _}, _st), do: fail("unknown query [#{type}]")

  # ---- bool ----

  defp bool(b, st) do
    known = ~w(must filter should must_not minimum_should_match boost _name adjust_pure_negative)
    Enum.each(Map.keys(b), &(&1 in known or fail("[bool] query does not support [#{&1}]")))

    {must, st} = all(list(b["must"]) ++ list(b["filter"]), st)
    {nots, st} = all(list(b["must_not"]), st)
    {shoulds, st} = all(list(b["should"]), st)

    min = min_should(b["minimum_should_match"], length(shoulds), must == [] and nots == [])
    parts = must ++ Enum.map(nots, &"NOT (#{&1})") ++ should_sql(shoulds, min)
    {if(parts == [], do: "true", else: "(" <> Enum.join(parts, " AND ") <> ")"), st}
  end

  defp list(nil), do: []
  defp list(l) when is_list(l), do: l
  defp list(m) when is_map(m), do: [m]

  defp all(qs, st), do: Enum.map_reduce(qs, st, &compile/2)

  defp min_should(nil, n, alone?), do: if(alone? and n > 0, do: 1, else: 0)
  defp min_should(m, _n, _alone?) when is_integer(m), do: m

  defp min_should(m, n, _alone?) when is_binary(m) do
    case Integer.parse(m) do
      {p, "%"} -> div(n * p, 100)
      {i, ""} when i < 0 -> n + i
      {i, ""} -> i
      _ -> fail("invalid minimum_should_match [#{m}]")
    end
  end

  defp should_sql([], _min), do: []
  defp should_sql(_shoulds, min) when min <= 0, do: []
  defp should_sql(shoulds, 1), do: ["(" <> Enum.join(shoulds, " OR ") <> ")"]

  defp should_sql(shoulds, min) do
    d = Ket.Analytics.dialect()
    sum = Enum.map_join(shoulds, " + ", &d.if_(&1, "1", "0"))
    ["(#{sum}) >= #{min}"]
  end

  # ---- leaf queries ----

  # `{"f": v}` or `{"f": {"value": v, …}}` (`query` for match)
  defp field_value(spec, st, fun, key \\ "value")

  defp field_value(spec, st, fun, key) when is_map(spec) and map_size(spec) == 1 do
    [{f, v}] = Map.to_list(spec)

    {value, opts} =
      case v do
        %{} = m -> {Map.get(m, key), m}
        v -> {v, %{}}
      end

    if value == nil, do: fail("[#{f}] needs a #{key}")
    fun.(f, value, opts, st)
  end

  defp field_value(_spec, _st, _fun, _key), do: fail("query names exactly one field")

  defp term(f, v, _opts, st) do
    case field(f, st) do
      {:unmapped, st} -> {"false", st}
      {x, :text, st} -> contains(x, text(v), st)
      {x, type, st} -> eq(x, type, value_for(st, f, v), st)
    end
  end

  defp terms(spec, st) when is_map(spec) do
    case Map.drop(spec, ["boost", "_name"]) |> Map.to_list() do
      [{f, vs}] when is_list(vs) ->
        {parts, st} = Enum.map_reduce(vs, st, &term(f, &1, %{}, &2))
        {if(parts == [], do: "false", else: "(" <> Enum.join(parts, " OR ") <> ")"), st}

      _ ->
        fail("[terms] query names exactly one field with a list of values")
    end
  end

  defp match(f, v, opts, st) do
    case field(f, st) do
      {:unmapped, st} ->
        {"false", st}

      {x, :text, st} ->
        words = Regex.scan(~r/[\p{L}\p{N}_]+/u, text(v)) |> List.flatten()

        join =
          if String.downcase(to_string(opts["operator"] || "or")) == "and",
            do: " AND ",
            else: " OR "

        {parts, st} = Enum.map_reduce(words, st, &contains(x, &1, &2))
        {if(parts == [], do: "false", else: "(" <> Enum.join(parts, join) <> ")"), st}

      {x, type, st} ->
        eq(x, type, value_for(st, f, v), st)
    end
  end

  defp phrase(f, v, _opts, st), do: term(f, v, %{}, st)

  defp prefix(f, v, opts, st) do
    case field(f, st) do
      {:unmapped, st} ->
        {"false", st}

      {x, _type, st} ->
        ci? = opts["case_insensitive"] == true
        {p, st} = param(st, "String", if(ci?, do: String.downcase(text(v)), else: text(v)))
        x = if ci?, do: Ket.Analytics.dialect().lower(x), else: x
        {"startsWith(#{x}, #{p})", st}
    end
  end

  defp wildcard(f, v, opts, st) do
    case field(f, st) do
      {:unmapped, st} ->
        {"false", st}

      {x, type, st} ->
        wild(x, text(v), type == :text or opts["case_insensitive"] == true, type == :text, st)
    end
  end

  # `*` any run, `?` one character; text fields match inside the value
  defp wild(x, pattern, ci?, inside?, st) do
    re =
      pattern
      |> String.graphemes()
      |> Enum.map_join(fn
        "*" -> ".*"
        "?" -> "."
        c -> Regex.escape(c)
      end)

    re = if inside?, do: re, else: "^" <> re <> "$"
    {p, st} = param(st, "String", if(ci?, do: "(?i)" <> re, else: re))
    {Ket.Analytics.dialect().regex_match(x, p), st}
  end

  defp exists(f, st) do
    case field(f, st) do
      {:unmapped, st} -> {"false", st}
      {x, type, st} when type in [:keyword, :text] -> {"#{x} != ''", st}
      {_x, _type, st} -> {"true", st}
    end
  end

  defp ids(ids, st) do
    ids =
      if st.index == "ket-requests",
        do: Enum.map(ids, &request_uuid(text(&1))),
        else: Enum.map(ids, &text/1)

    {p, st} = param(st, "Array(String)", ids)
    {"#{Indices.id_sql(st.index)} IN #{p}", st}
  end

  defp eq(x, :date, v, st) do
    {p, st} = param(st, "Int64", date_ms(v, nil, st.now, :floor))
    {"#{x} = fromUnixTimestamp64Milli(#{p}, 'UTC')", st}
  end

  defp eq(x, type, v, st) when type in [:long, :double] do
    case number(v) do
      nil ->
        {"false", st}

      n ->
        {p, st} = param(st, "Float64", n)
        {"#{x} = #{p}", st}
    end
  end

  defp eq(x, _type, v, st) do
    {p, st} = param(st, "String", text(v))
    {"#{x} = #{p}", st}
  end

  defp contains(x, v, st) do
    {p, st} = param(st, "String", v)
    {"positionCaseInsensitiveUTF8(#{x}, #{p}) > 0", st}
  end

  # ---- range ----

  defp range(spec, st) when is_map(spec) and map_size(spec) == 1 do
    [{f, opts}] = Map.to_list(spec)
    if not is_map(opts), do: fail("[range] query malformed")
    bounds = range_bounds(opts)

    case field(f, st) do
      {:unmapped, st} -> {"false", st}
      {x, type, st} -> range_sql(x, type, bounds, opts["format"], st)
    end
  end

  defp range(_spec, _st), do: fail("[range] query names exactly one field")

  defp range_bounds(opts) do
    legacy = [
      {">=" |> lower_op(opts["include_lower"]), opts["from"]},
      {"<=" |> upper_op(opts["include_upper"]), opts["to"]}
    ]

    ([{">=", opts["gte"]}, {">", opts["gt"]}, {"<=", opts["lte"]}, {"<", opts["lt"]}] ++ legacy)
    |> Enum.reject(fn {_op, v} -> v == nil end)
  end

  defp lower_op(_op, false), do: ">"
  defp lower_op(op, _), do: op
  defp upper_op(_op, false), do: "<"
  defp upper_op(op, _), do: op

  @doc false
  # `bounds` is `[{op, value}]`: the SQL of all of them on `x`
  def range_sql(_x, _type, [], _format, st), do: {"true", st}

  def range_sql(x, type, bounds, format, st) do
    {parts, st} = Enum.map_reduce(bounds, st, &bound_sql(x, type, &1, format, &2))
    {"(" <> Enum.join(parts, " AND ") <> ")", st}
  end

  defp bound_sql(x, :date, {op, v}, format, st) do
    round = if op in [">", "<="], do: :ceil, else: :floor
    {p, st} = param(st, "Int64", date_ms(v, format, st.now, round))
    {"#{x} #{op} fromUnixTimestamp64Milli(#{p}, 'UTC')", st}
  end

  defp bound_sql(x, type, {op, v}, _format, st) do
    case {number(v), type} do
      {nil, t} when t in [:long, :double] ->
        {"false", st}

      {nil, _} ->
        {p, st} = param(st, "String", text(v))
        {"#{x} #{op} #{p}", st}

      {n, t} when t in [:long, :double] ->
        {p, st} = param(st, "Float64", n)
        {"#{x} #{op} #{p}", st}

      {n, _} ->
        {p, st} = param(st, "Float64", n)
        {"toFloat64OrNull(#{x}) #{op} #{p}", st}
    end
  end

  # ---- query_string ----

  defp query_string(q, spec, st) do
    op =
      if String.upcase(to_string(spec["default_operator"] || "OR")) == "AND", do: :and, else: :or

    defaults = default_fields(spec, st.index)

    case Lucene.parse(q, op) do
      {:ok, ast} -> lucene(ast, defaults, st)
      {:error, msg} -> fail("Failed to parse query [#{q}]: #{msg}")
    end
  end

  defp default_fields(%{"fields" => [_ | _] = fs}, _index), do: Enum.map(fs, &strip_boost/1)
  defp default_fields(%{"default_field" => f}, _index) when is_binary(f) and f != "*", do: [f]
  defp default_fields(_spec, index), do: Indices.default_fields(index)

  defp strip_boost(f), do: f |> to_string() |> String.split("^") |> hd()

  defp lucene(:all, _d, st), do: {"true", st}

  defp lucene({op, a, b}, d, st) when op in [:and, :or] do
    {a, st} = lucene(a, d, st)
    {b, st} = lucene(b, d, st)
    {"(#{a} #{op |> to_string() |> String.upcase()} #{b})", st}
  end

  defp lucene({:not, a}, d, st) do
    {a, st} = lucene(a, d, st)
    {"NOT (#{a})", st}
  end

  defp lucene({:exists, f}, _d, st), do: exists(f, st)

  # a term, phrase or range without a field: any of the default fields
  defp lucene({kind, nil, a, b}, d, st), do: any_field(d, st, &lucene({kind, &1, a, b}, d, &2))
  defp lucene({:phrase, nil, p}, d, st), do: any_field(d, st, &lucene({:phrase, &1, p}, d, &2))

  defp lucene({:term, f, v, true}, _d, st), do: wildcard(f, v, %{}, st)
  defp lucene({:term, f, v, false}, _d, st), do: term(f, v, %{}, st)
  defp lucene({:phrase, f, p}, _d, st), do: term(f, p, %{}, st)

  defp lucene({:range, f, lo, hi}, _d, st) do
    bounds =
      [
        lo && {if(elem(lo, 1), do: ">=", else: ">"), elem(lo, 0)},
        hi && {if(elem(hi, 1), do: "<=", else: "<"), elem(hi, 0)}
      ]
      |> Enum.reject(&is_nil/1)

    case field(f, st) do
      {:unmapped, st} -> {"false", st}
      {x, type, st} -> range_sql(x, type, bounds, nil, st)
    end
  end

  defp any_field(fields, st, fun) do
    {parts, st} = Enum.map_reduce(fields, st, fun)
    {"(" <> Enum.join(parts, " OR ") <> ")", st}
  end

  # ---- fields ----

  @doc """
  A field's SQL for the state's index: `{sql, type, st}`, or `{:unmapped, st}`. A masked field is a
  `security_exception`.
  """
  def field(name, st) do
    name = to_string(name)

    case Indices.field(st.index, name) do
      :unmapped -> {:unmapped, st}
      {:ok, f} -> mapped(f, st)
    end
  end

  defp mapped(%{name: name, sql: {kind, col, key}}, st) do
    if st.masked && MapSet.member?(st.masked, key), do: denied(name)
    d = Ket.Analytics.dialect()

    case kind do
      :json ->
        {d.json_scalar(col, key), :keyword, st}

      :map ->
        {p, st} = param(st, "String", key)
        {"coalesce(mapValues(#{col})[indexOf(mapKeys(#{col}), #{p})], '')", :keyword, st}
    end
  end

  defp mapped(%{name: name, sql: sql, type: type}, st) do
    if st.masked && name in Indices.pii_fields(st.index), do: denied(name)
    {sql, type, st}
  end

  defp denied(name),
    do: throw({:es, :security_exception, "reading [#{name}] needs the pii:read permission"})

  defp value_for(%{index: "ket-requests"}, "request.id", v), do: request_uuid(text(v))
  defp value_for(_st, _f, v), do: v

  defp request_uuid("req_" <> _ = id) do
    with {:ok, bin} <- Ket.ID.decode(id, "req"), {:ok, uuid} <- Ecto.UUID.load(bin) do
      uuid
    else
      _ -> id
    end
  end

  defp request_uuid(id), do: id

  # ---- values ----

  @doc false
  def text(v) when is_binary(v), do: v
  def text(v) when is_integer(v), do: Integer.to_string(v)

  def text(v) when is_float(v),
    do: if(v == trunc(v), do: Integer.to_string(trunc(v)), else: Float.to_string(v))

  def text(v) when is_boolean(v), do: to_string(v)
  def text(v), do: fail("invalid value #{inspect(v)}")

  defp number(v) when is_number(v), do: v * 1.0

  defp number(v) when is_binary(v) do
    case Float.parse(v) do
      {f, ""} -> f
      _ -> nil
    end
  end

  defp number(_v), do: nil

  @doc """
  A date bound in epoch milliseconds: a number (milliseconds, or seconds with `format` `epoch_second`), digits as
  a string, an ISO date or date time, or date math (`now`, `now-15m`, `now-1d/d`). `round` is `:floor` or
  `:ceil` for a `/unit` rounding (ES rounds `gt` and `lte` up).
  """
  @spec date_ms(term(), String.t() | nil, integer(), :floor | :ceil) :: integer()
  def date_ms(v, format, now, round) do
    seconds? = is_binary(format) and String.contains?(format, "epoch_second")

    cond do
      is_number(v) ->
        if(seconds?, do: trunc(v * 1000), else: trunc(v))

      not is_binary(v) ->
        fail("failed to parse date field [#{inspect(v)}]")

      Regex.match?(~r/\A-?\d+\z/, v) ->
        date_ms(String.to_integer(v), format, now, round)

      String.starts_with?(v, "now") ->
        math(String.trim_leading(v, "now"), DateTime.from_unix!(now, :millisecond), round)

      true ->
        iso(v, round)
    end
  end

  defp iso(v, round) do
    {base, rest} =
      case String.split(v, "||", parts: 2) do
        [b, r] -> {b, r}
        [b] -> {b, ""}
      end

    at =
      case {DateTime.from_iso8601(base), Date.from_iso8601(base)} do
        {{:ok, at, _}, _} -> at
        {_, {:ok, d}} -> DateTime.new!(d, ~T[00:00:00], "Etc/UTC")
        _ -> fail("failed to parse date field [#{v}]")
      end

    math(rest, at, round)
  end

  defp math("", at, _round), do: DateTime.to_unix(at, :millisecond)

  defp math(expr, at, round) do
    case Regex.run(~r/\A([+-])(\d+)([yMwdhHms])(.*)\z/, expr) do
      [_, sign, n, unit, rest] ->
        n = String.to_integer(n) * if(sign == "-", do: -1, else: 1)
        math(rest, shift(at, unit, n), round)

      nil ->
        rounding(expr, at, round)
    end
  end

  defp rounding("/" <> unit, at, round) when unit in ~w(y M w d h H m s) do
    start = floor_to(at, unit)

    case round do
      :floor -> DateTime.to_unix(start, :millisecond)
      :ceil -> DateTime.to_unix(shift(start, unit, 1), :millisecond) - 1
    end
  end

  defp rounding(expr, _at, _round), do: fail("invalid date math [#{expr}]")

  defp shift(at, "y", n), do: DateTime.shift(at, year: n)
  defp shift(at, "M", n), do: DateTime.shift(at, month: n)
  defp shift(at, "w", n), do: DateTime.add(at, n * 7 * 86_400, :second)
  defp shift(at, "d", n), do: DateTime.add(at, n * 86_400, :second)
  defp shift(at, u, n) when u in ["h", "H"], do: DateTime.add(at, n * 3600, :second)
  defp shift(at, "m", n), do: DateTime.add(at, n * 60, :second)
  defp shift(at, "s", n), do: DateTime.add(at, n, :second)

  defp floor_to(at, unit) do
    d = DateTime.to_date(at)

    case unit do
      "y" -> DateTime.new!(%{d | month: 1, day: 1}, ~T[00:00:00], "Etc/UTC")
      "M" -> DateTime.new!(%{d | day: 1}, ~T[00:00:00], "Etc/UTC")
      "w" -> DateTime.new!(Date.beginning_of_week(d), ~T[00:00:00], "Etc/UTC")
      "d" -> DateTime.new!(d, ~T[00:00:00], "Etc/UTC")
      u when u in ["h", "H"] -> %{at | minute: 0, second: 0, microsecond: {0, 3}}
      "m" -> %{at | second: 0, microsecond: {0, 3}}
      "s" -> %{at | microsecond: {0, 3}}
    end
  end

  @doc false
  def param(st, type, v) do
    name = "q#{st.n}"
    {"{#{name}:#{type}}", %{st | params: Map.put(st.params, name, v), n: st.n + 1}}
  end

  @doc false
  def fail(reason), do: throw({:es, :parsing_exception, reason})
end
