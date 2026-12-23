defmodule Ket.Peering.FilterSQL do
  @moduledoc """
  A share's row filter as SQL of the active analytics backend (21 §9.1): KIR in, one boolean expression out, for the
  row policies of ClickHouse and Doris, the filtered views of DuckDB and the `WHERE` of `peering.export`.

  A row passes only when the expression is true: a missing value, a division by zero or a value of the wrong type
  gives NULL, which the outer `coalesce` turns into false (as the KIR evaluator's errors do). Values are literals of
  the filter's own text (`Ket.Analytics.Dialect.lit/1`), column names come from `Ket.Analytics.Schema`.

  JSON and map values compare as text, or as numbers next to a number: a stored `"5"` equals `5`. A stored null is a missing value. `time()` and
  timestamp columns are epoch milliseconds. What needs this instance's own data or the KIR interpreter (cohorts,
  CIDR ranges, semver, `exists`/`all`, buckets) has no SQL form and is refused when the share is saved.
  """
  alias Ket.Analytics.{Dialect, Schema}
  alias Ket.Peering.Filters

  # what `Ket.Query.Prop` accepts as a JSON key
  @json_key ~r/\A[\p{L}\p{N}_$@:\/+\- .]{1,128}\z/u
  @cmp ~w(< <= > >=)
  @arith ~w(+ - * / %)

  @doc "The filter `src` of `kind` as SQL of the active backend: `{:ok, sql}` or a message."
  @spec compile(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def compile(kind, src) do
    with {:ok, %{kir: kir, regex: regex}} <- Filters.compile(kind, src) do
      st = %{kind: kind, d: Ket.Analytics.dialect(), regex: regex, columns: columns(kind)}
      {:ok, "coalesce(#{bool(kir, st)}, false)"}
    end
  catch
    {:unsupported, msg} -> {:error, msg}
  end

  @doc "The event property `key` as text in SQL of the active backend; NULL when it is missing."
  @spec property(String.t()) :: String.t()
  def property(key) do
    st = %{d: Ket.Analytics.dialect(), columns: columns("events")}
    {:dyn, sql} = json("properties", [key], st)
    sql
  end

  defp columns(kind),
    do: Map.new(Schema.table(Filters.tables()[kind]).columns, &{&1.name, base(&1.type)})

  defp base("LowCardinality(" <> t), do: t |> String.replace_suffix(")", "") |> base()
  defp base("Nullable(" <> t), do: t |> String.replace_suffix(")", "") |> base()

  # a mutable column: the type of the value after the merge (`Ket.Peering.Scopes` never filters its unmerged rows)
  defp base("SimpleAggregateFunction(" <> t), do: argument(t)
  defp base("AggregateFunction(" <> t), do: argument(t)

  defp base(t), do: t

  defp argument(t) do
    t = String.replace_suffix(t, ")", "")
    t |> String.split(",") |> Enum.at(1) |> String.trim() |> base()
  end

  defp no(what), do: throw({:unsupported, "#{what} cannot be used in a row filter"})

  # ---- typed nodes: {:num | :str | :bool | :dyn | :null, sql} ----

  defp bool(node, st) do
    case expr(node, st) do
      {:bool, sql} -> sql
      {:dyn, sql} -> "(#{sql} = 'true')"
      {_, _} -> no("a #{inspect(node)} condition")
    end
  end

  defp num(node, st), do: as_num(expr(node, st), st)

  defp as_num({:num, sql}, _st), do: sql
  defp as_num({:dyn, sql}, %{d: d}), do: parse_number(d, sql)
  defp as_num({:null, sql}, _st), do: sql
  defp as_num(_, _st), do: no("arithmetic or an order on text")

  defp text(node, st) do
    case expr(node, st) do
      {t, sql} when t in [:str, :dyn, :null] -> sql
      _ -> no("a text function on a number")
    end
  end

  defp expr(nil, _), do: {:null, "NULL"}
  defp expr(true, _), do: {:bool, "true"}
  defp expr(false, _), do: {:bool, "false"}
  defp expr(n, _) when is_integer(n), do: {:num, "(#{n})"}
  defp expr(n, _) when is_float(n), do: {:num, "(#{Float.to_string(n)})"}

  defp expr(s, %{d: d}) when is_binary(s) do
    # `{name:Type}` is a bound parameter in every statement (`Ket.Analytics.Dialect`), also inside a literal
    if s =~ ~r/\{\w+:/, do: no("the text #{inspect(s)}"), else: {:str, d.lit(s)}
  end

  defp expr(["v", path], st), do: column(segments(path), st)

  defp expr(["has", path], st) do
    case column(segments(path), st) do
      # an empty column is a missing value, an empty property is not
      {:str, sql} -> {:bool, "(coalesce(#{sql}, '') <> '')"}
      {_, sql} -> {:bool, "(#{sql} IS NOT NULL)"}
    end
  end

  defp expr(["and" | xs], st), do: {:bool, "(#{Enum.map_join(xs, " AND ", &bool(&1, st))})"}
  defp expr(["or" | xs], st), do: {:bool, "(#{Enum.map_join(xs, " OR ", &bool(&1, st))})"}
  defp expr(["not", a], st), do: {:bool, "(NOT #{bool(a, st)})"}
  defp expr(["==", a, b], st), do: {:bool, equal(expr(a, st), expr(b, st), st)}

  defp expr(["!=", a, b], st),
    do: {:bool, "(NOT #{equal(expr(a, st), expr(b, st), st)})"}

  defp expr(["in", a, list], st), do: {:bool, member(expr(a, st), list, st)}

  defp expr([op, a, b], st) when op in @cmp do
    case {expr(a, st), expr(b, st)} do
      # text against text (both sides known not to be numbers) keeps the text order
      {{ta, x}, {tb, y}}
      when ta in [:str, :dyn] and tb in [:str, :dyn] and {ta, tb} != {:dyn, :dyn} ->
        {:bool, "(#{x} #{op} #{y})"}

      {x, y} ->
        {:bool, "(#{as_num(x, st)} #{op} #{as_num(y, st)})"}
    end
  end

  defp expr([op, a, b], st) when op in ["/", "%"],
    do: {:num, "(#{num(a, st)} #{op} nullif(#{num(b, st)}, 0))"}

  defp expr([op, a, b], st) when op in @arith, do: {:num, "(#{num(a, st)} #{op} #{num(b, st)})"}
  defp expr(["neg", a], st), do: {:num, "(-#{num(a, st)})"}

  # an unknown condition is no branch, not the else branch
  defp expr(["?:", c, a, b], st) do
    {ta, x} = expr(a, st)
    {tb, y} = expr(b, st)
    type = if ta == :null, do: tb, else: ta
    unless tb in [type, :null], do: no("a condition with two different types")
    c = bool(c, st)
    {type, "(CASE WHEN #{c} THEN #{x} WHEN NOT #{c} THEN #{y} END)"}
  end

  defp expr(["fn", "now"], %{d: d}), do: {:num, d.to_unix_ms(d.now64())}
  defp expr(["fn", "lower", a], %{d: d} = st), do: {:str, d.lower(text(a, st))}
  defp expr(["fn", "upper", a], st), do: {:str, call(st, :upper, [text(a, st)])}
  defp expr(["fn", "size", a], st), do: {:num, call(st, :size, [text(a, st)])}

  defp expr(["fn", "contains", a, b], %{d: d} = st),
    do: {:bool, "(#{d.position(text(a, st), text(b, st))} > 0)"}

  defp expr(["fn", "startsWith", a, b], st),
    do: {:bool, call(st, :starts, [text(a, st), text(b, st)])}

  defp expr(["fn", "endsWith", a, b], st),
    do: {:bool, call(st, :ends, [text(a, st), text(b, st)])}

  defp expr(["re", a, id], %{d: d} = st),
    do: {:bool, d.regex_match(text(a, st), d.lit(Map.fetch!(st.regex, id)))}

  defp expr(["srv", "cohort" | _], _), do: no("inCohort()")
  defp expr(["srv", "cidr" | _], _), do: no("inCidr()")
  defp expr([op | _], _) when op in ["exists", "all"], do: no("#{op}()")
  defp expr(["v" <> _ | _], _), do: no("semver()")
  defp expr([op | _], _), do: no("#{op}")

  # ---- equality: false, never NULL, when one side is missing ----

  defp equal({:null, _}, {:null, _}, _), do: "true"
  defp equal({:null, _}, {_, x}, _), do: "(#{x} IS NULL)"
  defp equal({_, x}, {:null, _}, _), do: "(#{x} IS NULL)"
  defp equal({:dyn, x}, {:bool, b}, _) when b in ["true", "false"], do: same(x, "'#{b}'")
  defp equal({:bool, b}, {:dyn, x}, _) when b in ["true", "false"], do: same(x, "'#{b}'")

  defp equal({ta, x}, {tb, y}, st) do
    cond do
      :num in [ta, tb] and ta in [:num, :dyn] and tb in [:num, :dyn] ->
        same(as_num({ta, x}, st), as_num({tb, y}, st))

      ta in [:str, :dyn] and tb in [:str, :dyn] ->
        same(x, y)

      ta == tb ->
        same(x, y)

      # two types are never equal
      true ->
        "false"
    end
  end

  defp same(a, b), do: "coalesce(#{a} = #{b}, false)"

  defp member(_a, ["list"], _st), do: "false"

  defp member(a, ["list" | items], st),
    do: "(#{Enum.map_join(items, " OR ", &equal(a, expr(&1, st), st))})"

  defp member(_a, _list, _st), do: no("in on a stored list or map")

  # ---- columns ----

  defp segments(path) when is_binary(path), do: String.split(path, ".")
  defp segments(path), do: path

  defp column(["event", "name"], %{d: d}), do: {:str, d.str(d.quote_ident("event"))}
  defp column(["props" | key], st), do: json("properties", key, st)

  defp column([root | key], %{kind: kind} = st)
       when kind in ~w(traces logs metrics) and root in ~w(attrs resource),
       do: json(if(root == "attrs", do: "attrs", else: "resource_attrs"), key, st)

  defp column(["row", name], %{d: d} = st) do
    q = d.quote_ident(name)

    case Map.fetch!(st.columns, name) do
      "Bool" <> _ -> {:bool, q}
      "Date" <> _ -> {:num, d.time_ms(q)}
      t when t in ["String", "UUID"] -> {:str, d.str(q)}
      "Enum" <> _ -> {:str, d.str(q)}
      "FixedString" <> _ -> {:str, d.str(q)}
      t -> if t =~ ~r/\A(?:U?Int|Float|Decimal)/, do: {:num, q}, else: no("the column #{name}")
    end
  end

  defp column(["row", name | key], st), do: json(name, key, st)
  defp column(path, _), do: no(Enum.join(path, "."))

  # `a.b` is the literal key `a.b`, else `b` inside `a`
  defp json(col, key, st) do
    flat = Enum.join(key, ".")

    unless flat =~ @json_key,
      do: no("the key #{inspect(flat)} (letters, digits, _ $ @ : / + - . and spaces)")

    paths = Enum.uniq([[flat], key])
    type = Map.fetch!(st.columns, col)

    case Enum.map(paths, &json_at(st.d, type, st.d.quote_ident(col), &1)) do
      [one] -> {:dyn, one}
      many -> {:dyn, "coalesce(#{Enum.join(many, ", ")})"}
    end
  end

  defp json_at(Dialect.CH, "JSON" <> _, col, path) do
    sub = Enum.map_join(path, ".", &"`#{String.replace(&1, ".", "%2E")}`")
    "if(#{col}.#{sub} IS NULL, NULL, toString(#{col}.#{sub}))"
  end

  defp json_at(Dialect.CH = d, "Map" <> _, col, path) do
    k = d.lit(Enum.join(path, "."))
    "if(mapContains(#{col}, #{k}), #{col}[#{k}], NULL)"
  end

  defp json_at(Dialect.CH = d, _string, col, path) do
    k = Enum.map_join(path, ", ", &d.lit/1)

    "if(JSONHas(#{col}, #{k}), if(JSONType(#{col}, #{k}) = 'String', JSONExtractString(#{col}, #{k}), " <>
      "JSONExtractRaw(#{col}, #{k})), NULL)"
  end

  defp json_at(Dialect.DuckDB = d, "Map" <> _, col, path),
    do: "map_extract(#{col}, #{d.lit(Enum.join(path, "."))})[1]"

  defp json_at(Dialect.Doris = d, "Map" <> _, col, path),
    do: "element_at(#{col}, #{d.lit(Enum.join(path, "."))})"

  defp json_at(Dialect.Doris = d, "JSON" <> _, col, path),
    do: "cast(#{col}#{Enum.map_join(path, &"[#{d.lit(&1)}]")} AS STRING)"

  defp json_at(d, _json_text, col, path), do: d.json_text(col, path)

  # ---- functions named differently per backend ----

  defp parse_number(Dialect.CH, x), do: "toFloat64OrNull(#{x})"
  defp parse_number(Dialect.DuckDB, x), do: "TRY_CAST(#{x} AS DOUBLE)"
  defp parse_number(Dialect.Doris, x), do: "cast(#{x} AS DOUBLE)"

  @functions %{
    Dialect.CH => %{
      upper: "upperUTF8",
      size: "lengthUTF8",
      starts: "startsWith",
      ends: "endsWith"
    },
    Dialect.DuckDB => %{upper: "upper", size: "length", starts: "starts_with", ends: "ends_with"},
    Dialect.Doris => %{
      upper: "upper",
      size: "char_length",
      starts: "starts_with",
      ends: "ends_with"
    }
  }

  defp call(%{d: d}, f, args), do: "#{@functions[d][f]}(#{Enum.join(args, ", ")})"
end
