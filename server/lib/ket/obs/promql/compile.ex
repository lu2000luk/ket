defmodule Ket.Obs.PromQL.Compile do
  @moduledoc """
  PromQL selectors (`Ket.Obs.PromQL.Parser`) to `Ket.Analytics` statements over `otel_metrics` (21 §5.3.4). The SQL
  is ClickHouse-flavoured like every analytics reader and the backends' shims translate it, so ClickHouse, DuckDB
  and Doris answer the same; label values are bound parameters and attribute keys bound too, never pasted text.

  Names follow the OpenTelemetry → Prometheus rules (`families/1`): the name with `.` and other invalid characters
  as `_`, the unit as a suffix (`ms` → `_milliseconds`, `By` → `_bytes`, `1` on a gauge → `_ratio`, `{…}` units
  dropped, `a/b` → `_a_per_b`), `_total` on monotonic sums; histograms (also exponential ones, as classic buckets
  at their stored bounds) are `_bucket` (with `le`), `_sum` and `_count`, summaries the base name (with `quantile`),
  `_sum` and `_count`. Labels: `job` is the service, every point attribute is a label with its key sanitized the same
  way (when two keys sanitize alike, the first in key order that has a value wins).

  A selector is planned against the env's metric catalog (`:catalog`, the names in the window) and attribute keys
  (`:keys`): `plan/4` picks the OTel names and parts its `__name__` matchers select and compiles the `job` and
  attribute matchers to conditions; `:samples` then reads the points of those names in the window, `:series` the
  newest point of each series.
  """

  alias Ket.Error
  alias Ket.Obs.PromQL.Parser

  @unit_words %{
    "d" => "days",
    "h" => "hours",
    "min" => "minutes",
    "s" => "seconds",
    "ms" => "milliseconds",
    "us" => "microseconds",
    "ns" => "nanoseconds",
    "By" => "bytes",
    "KiBy" => "kibibytes",
    "MiBy" => "mebibytes",
    "GiBy" => "gibibytes",
    "TiBy" => "tibibytes",
    "KBy" => "kilobytes",
    "MBy" => "megabytes",
    "GBy" => "gigabytes",
    "TBy" => "terabytes",
    "m" => "meters",
    "V" => "volts",
    "A" => "amperes",
    "J" => "joules",
    "W" => "watts",
    "g" => "grams",
    "Cel" => "celsius",
    "Hz" => "hertz",
    "%" => "percent"
  }
  @per_words %{
    "s" => "second",
    "m" => "minute",
    "h" => "hour",
    "d" => "day",
    "w" => "week",
    "mo" => "month",
    "y" => "year"
  }
  @synthetic ["__name__", "le", "quantile"]
  @max_names 10_000

  @typedoc "One Prometheus metric family part of an OTel metric."
  @type family :: %{
          prom: String.t(),
          otel: String.t(),
          part: :value | :bucket | :sum | :count | :quantile,
          type: String.t(),
          unit: String.t()
        }

  # ---- names ----

  @doc """
  The Prometheus names of catalog rows `[name, kind, unit, monotonic, temporality]`: one family per selectable
  name (`%{prom, otel, part, type, unit}`).
  """
  @spec families([list()]) :: [family()]
  def families(catalog), do: Enum.flat_map(catalog, &family/1)

  defp family([name, kind, unit, monotonic | _]) do
    word = unit_suffix(to_string(unit), kind)
    counter? = kind == "sum" and to_int(monotonic) == 1
    base = with_unit(sanitize(name), word)
    base = if counter?, do: String.replace_suffix(base, "_total", ""), else: base

    for {prom, part, type} <- parts(base, kind, counter?),
        do: %{prom: prom, otel: name, part: part, type: type, unit: word}
  end

  defp with_unit(base, word) do
    if word == "" or base == word or String.ends_with?(base, "_" <> word),
      do: base,
      else: base <> "_" <> word
  end

  defp parts(base, kind, counter?) do
    cond do
      counter? ->
        [{base <> "_total", :value, "counter"}]

      kind in ["histogram", "exp_histogram"] ->
        [
          {base <> "_bucket", :bucket, "histogram"},
          {base <> "_sum", :sum, "histogram"},
          {base <> "_count", :count, "histogram"}
        ]

      kind == "summary" ->
        [
          {base, :quantile, "summary"},
          {base <> "_sum", :sum, "summary"},
          {base <> "_count", :count, "summary"}
        ]

      true ->
        [{base, :value, "gauge"}]
    end
  end

  @doc "The unit word an OTel unit adds to a name (`\"\"` for none)."
  @spec unit_suffix(String.t(), String.t()) :: String.t()
  def unit_suffix(unit, kind) do
    unit = ~r/\{[^}]*\}/ |> Regex.replace(unit, "") |> String.trim()

    case String.split(unit, "/", parts: 2) do
      [""] ->
        ""

      ["1"] ->
        if kind == "gauge", do: "ratio", else: ""

      [u] ->
        word(u)

      [a, b] ->
        join(word(a), if(b == "", do: "", else: "per_" <> Map.get(@per_words, b, word(b))))
    end
  end

  defp word(""), do: ""
  defp word("1"), do: ""
  defp word(u), do: Map.get(@unit_words, u, sanitize(u))

  defp join("", b), do: b
  defp join(a, ""), do: a
  defp join(a, b), do: a <> "_" <> b

  @doc "A metric or label name with every character outside `[A-Za-z0-9_:]` as `_` (runs folded, no leading digit)."
  @spec sanitize(String.t()) :: String.t()
  def sanitize(s) do
    s = ~r/[^A-Za-z0-9_:]+/ |> Regex.replace(s, "_") |> then(&Regex.replace(~r/__+/, &1, "_"))
    if s =~ ~r/\A[0-9]/, do: "_" <> s, else: s
  end

  @doc "The Prometheus label of a point attribute key (`http.route` → `http_route`)."
  @spec label_name(String.t()) :: String.t()
  def label_name(key) do
    l = key |> sanitize() |> String.replace(":", "_")
    if String.starts_with?(l, "__"), do: "key" <> l, else: l
  end

  # ---- selectors ----

  @doc """
  Plans a selector (`%{name, matchers}`) against `families` and the attribute `keys` seen in the window:
  `{:ok, %{names, parts, conds, params, matchers}}` (`parts` `%{otel_name => [{prom_name, part}]}`, `matchers` the
  compiled matchers to re-check on the series) or `forbidden` (a matcher on a masked attribute: `opts[:masked]`).
  `opts[:column]` is the label map column (`attrs`, KRM's `labels`); `opts[:skip]` labels never compiled to SQL
  (only re-checked on the series).
  """
  @spec plan(map(), [family()], [String.t()], keyword()) :: {:ok, map()} | {:error, Error.t()}
  def plan(sel, families, keys, opts \\ []) do
    masked = Keyword.get(opts, :masked, MapSet.new())
    col = Keyword.get(opts, :column, "attrs")
    skip = @synthetic ++ Keyword.get(opts, :skip, [])
    by_label = keys |> Enum.uniq() |> Enum.sort() |> Enum.group_by(&label_name/1)

    with {:ok, matchers} <- compiled(all_matchers(sel)),
         {names, rest} = Enum.split_with(matchers, &(elem(&1, 0) == "__name__")),
         sql_matchers = Enum.reject(rest, &(elem(&1, 0) in skip)),
         :ok <- check_masked(sql_matchers, by_label, masked) do
      selected = Enum.filter(families, fn f -> Enum.all?(names, &holds?(&1, f.prom)) end)

      {conds, st} =
        Enum.map_reduce(sql_matchers, %{params: %{}, n: 0}, &cond_sql(&1, &2, by_label, col))

      {:ok,
       %{
         names: selected |> Enum.map(& &1.otel) |> Enum.uniq() |> Enum.take(@max_names),
         parts: Enum.group_by(selected, & &1.otel, &{&1.prom, &1.part}),
         conds: conds,
         params: st.params,
         matchers: matchers
       }}
    end
  end

  defp all_matchers(%{name: nil, matchers: ms}), do: ms
  defp all_matchers(%{name: name, matchers: ms}), do: [{"__name__", "=", name} | ms]

  @doc """
  Matchers `{label, op, value}` with their regexes compiled: `{:ok, [{label, op, value, regex | nil}]}`, or
  `invalid_input` for a regex outside RE2.
  """
  @spec compiled([tuple()]) :: {:ok, [tuple()]} | {:error, Error.t()}
  def compiled(matchers) do
    {:ok,
     Enum.map(matchers, fn
       {l, op, v} when op in ["=~", "!~"] -> {l, op, v, Parser.regex!(v)}
       {l, op, v} when op in ["=", "!="] -> {l, op, v, nil}
     end)}
  catch
    {:promql, msg} -> {:error, Error.new(:invalid_input, "PromQL: " <> msg)}
  end

  @doc "Whether a series' labels satisfy every compiled matcher (a missing label is `\"\"`)."
  @spec matches?(map(), [tuple()]) :: boolean()
  def matches?(labels, matchers),
    do: Enum.all?(matchers, fn {l, _, _, _} = m -> holds?(m, Map.get(labels, l, "")) end)

  defp holds?({_l, "=", v, _}, x), do: x == v
  defp holds?({_l, "!=", v, _}, x), do: x != v
  defp holds?({_l, "=~", _v, re}, x), do: Regex.match?(re, x)
  defp holds?({_l, "!~", _v, re}, x), do: not Regex.match?(re, x)

  defp check_masked(matchers, by_label, masked) do
    hit =
      Enum.find_value(matchers, fn {l, _, _, _} ->
        by_label |> Map.get(l, []) |> Enum.find(&MapSet.member?(masked, &1))
      end)

    if hit,
      do:
        {:error, Error.new(:forbidden, "PromQL: matching on #{label_name(hit)} needs pii:read")},
      else: :ok
  end

  defp cond_sql({l, op, v, _re}, st, by_label, col) do
    {x, st} = label_sql(l, Map.get(by_label, l, []), st, col)
    {p, st} = param(st, "String", if(op in ["=~", "!~"], do: "^(?s:" <> v <> ")$", else: v))

    sql =
      case op do
        "=" -> "#{x} = #{p}"
        "!=" -> "#{x} != #{p}"
        "=~" -> Ket.Analytics.dialect().regex_match(x, p)
        "!~" -> "NOT #{Ket.Analytics.dialect().regex_match(x, p)}"
      end

    {sql, st}
  end

  defp label_sql("job", _keys, st, "attrs"), do: {"service_name", st}
  defp label_sql(_l, [], st, _col), do: {"''", st}

  defp label_sql(_l, keys, st, col) do
    {exprs, st} =
      Enum.map_reduce(keys, st, fn k, st ->
        {p, st} = param(st, "String", k)
        {"coalesce(mapValues(#{col})[indexOf(mapKeys(#{col}), #{p})], '')", st}
      end)

    d = Ket.Analytics.dialect()

    {exprs
     |> Enum.reverse()
     |> Enum.reduce(fn x, acc -> d.if_("#{x} != ''", x, acc) end), st}
  end

  defp param(st, type, v) do
    name = "m#{st.n}"
    {"{#{name}:#{type}}", %{st | params: Map.put(st.params, name, v), n: st.n + 1}}
  end

  # ---- statements ----

  @doc """
  One statement (`%{sql, params, settings}`) for `{env_uuid, database}`; `window` is `%{from, to}` in unix ms and
  reads `(from, to]`:

    * `:catalog`, `window`: `[name, kind, unit, monotonic, temporality]` per metric name
    * `:keys`, `{names, window}`: `[key]`, the point attribute keys of those names
    * `:samples`, `{plan, window, rows}`: the points, by name, series and time: `[name, series, service, keys,
      values, t_ms, kind, temporality, monotonic, value, count, sum, bounds, counts, scale, zero_count, offset,
      negative_offset, negative_counts, quantiles, quantile_values]`
    * `:series`, `{plan, window, rows}`: the same columns, the newest point of each series
  """
  @spec statement(atom(), {String.t(), String.t()}, term()) :: map()
  def statement(:catalog, {env, db}, window) do
    sql = """
    SELECT name, any(kind), any(unit), max(monotonic), max(temporality)
    FROM #{db}.otel_metrics
    WHERE #{where([])}
    GROUP BY name ORDER BY name LIMIT #{@max_names}
    """

    stmt(sql, %{}, env, window)
  end

  def statement(:keys, {env, db}, {names, window}) do
    sql = """
    SELECT DISTINCT k FROM #{db}.otel_metrics #{Ket.Analytics.dialect().array_join("mapKeys(attrs)", "k")}
    WHERE #{where(["name IN {names:Array(String)}"])}
    ORDER BY k LIMIT #{@max_names}
    """

    stmt(sql, %{"names" => names}, env, window)
  end

  def statement(:samples, {env, db}, {plan, window, rows}) do
    sql = """
    SELECT #{columns()}
    FROM #{db}.otel_metrics
    WHERE #{where(["name IN {names:Array(String)}" | plan.conds])}
    ORDER BY name, sh, t LIMIT {rows:UInt32}
    """

    stmt(sql, Map.merge(plan.params, %{"names" => plan.names, "rows" => rows}), env, window)
  end

  def statement(:series, {env, db}, {plan, window, rows}) do
    sql = """
    SELECT #{columns()}
    FROM #{db}.otel_metrics
    WHERE #{where(["name IN {names:Array(String)}" | plan.conds])}
    ORDER BY name, sh, t DESC LIMIT 1 BY name, sh LIMIT {rows:UInt32}
    """

    stmt(sql, Map.merge(plan.params, %{"names" => plan.names, "rows" => rows}), env, window)
  end

  defp columns do
    """
    name, toString(series_hash) AS sh, service_name, mapKeys(attrs), mapValues(attrs),
           toUnixTimestamp64Milli(ts) AS t, kind, temporality, monotonic, value, count, sum, bucket_bounds,
           bucket_counts, exp_scale, exp_zero_count, exp_offset, exp_negative_offset, exp_negative_counts, quantiles,
           quantile_values\
    """
  end

  defp where(extra) do
    Enum.join(
      [
        "env_id = {env:UUID}",
        "ts > fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
        "ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')" | extra
      ],
      " AND "
    )
  end

  defp stmt(sql, params, env, window) do
    %{
      sql: sql,
      params: Map.merge(params, %{"env" => env, "from" => window.from, "to" => window.to}),
      settings: []
    }
  end

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_binary(n), do: String.to_integer(n)
  defp to_int(n) when is_float(n), do: trunc(n)
  defp to_int(_), do: 0
end
