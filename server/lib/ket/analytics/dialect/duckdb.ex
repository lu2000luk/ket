defmodule Ket.Analytics.Dialect.DuckDB do
  @moduledoc """
  DuckDB SQL (11 §4.3) for the constructs of `Ket.Analytics.Dialect`. Placeholders `{name:Type}` render to
  `CAST($name AS <DuckDB type>)` with the parameter values converted for duckdbex (`render/2`). Timestamps are
  stored as UTC `TIMESTAMP`; the project time zone is applied with `timezone({tz:String}, ...)`.

  As built (#193): the writer-side constructs (`render/2`, `merge/2` over exploded rollups, `ttl_expired/1`,
  `canon/2` as the `ket_canon` macro, identifiers and literals) are exercised by the DuckDB backend tests; the
  insight constructs are first drafts that #194 proves on the shared analytics suite (`window_funnel/3` and
  `fill/3` raise until then: DuckDB needs a fold and a range join, not a clause).
  """
  @behaviour Ket.Analytics.Dialect

  alias Ket.Analytics.DuckDB.{Layout, Values}

  # a string literal (skipped: `lit/1` output may hold `{x:T}` text) or a placeholder
  @placeholder ~r/'(?:[^']|'')*'|\{(\w+):([^{}]+)\}/

  @impl true
  def param(name, type), do: "{#{name}:#{type}}"

  @impl true
  def render(sql, params) do
    sql = IO.iodata_to_binary(sql)
    params = Map.new(params || %{}, fn {k, v} -> {to_string(k), v} end)

    types =
      for [_, name, type] <- Regex.scan(@placeholder, sql), name != "", reduce: %{} do
        acc ->
          if Map.get(acc, name, type) != type,
            do: raise(ArgumentError, "parameter #{name} has two types: #{acc[name]}, #{type}")

          Map.put(acc, name, type)
      end

    sql =
      Regex.replace(@placeholder, sql, fn
        whole, "", "" -> whole
        _, name, type -> "CAST($#{name} AS #{Layout.type(type)})"
      end)

    {sql, Map.new(types, fn {name, type} -> {name, value(type, Map.get(params, name))} end)}
  end

  @doc """
  `render/2` with every parameter as a literal, for statements DuckDB does not prepare (`COPY`, `DESCRIBE`). The
  values are the ones `render/2` binds (text, numbers, booleans, lists), quoted with `lit/1`.
  """
  @spec inline(iodata, map) :: String.t()
  def inline(sql, params) do
    {sql, values} = render(sql, params)

    Regex.replace(~r/'(?:[^']|'')*'|\$(\w+)/, IO.iodata_to_binary(sql), fn
      whole, "" -> whole
      _, name -> literal(Map.fetch!(values, name))
    end)
  end

  defp literal(nil), do: "NULL"
  defp literal(b) when is_boolean(b), do: to_string(b)
  defp literal(n) when is_integer(n), do: Integer.to_string(n)
  defp literal(f) when is_float(f), do: :erlang.float_to_binary(f, [:short])
  defp literal(s) when is_binary(s), do: lit(s)
  defp literal(l) when is_list(l), do: "[" <> Enum.map_join(l, ", ", &literal/1) <> "]"

  # a parameter value as duckdbex binds it: text for UUIDs and times, lists element-wise
  defp value(type, v) do
    case Values.ast(type) do
      {:array, t} when is_list(v) -> Enum.map(v, &scalar(t, &1))
      t -> scalar(t, v)
    end
  end

  defp scalar(t, v) when t in [:int, :float, :bool] and (is_number(v) or is_boolean(v)), do: v
  defp scalar({:nullable, _}, nil), do: nil
  defp scalar({:nullable, t}, v), do: scalar(t, v)
  defp scalar(t, v), do: Values.text(t, v)

  @impl true
  def quote_ident(name), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")

  @impl true
  def lit(s), do: "'" <> String.replace(s, "'", "''") <> "'"

  # one row per key already (keyed tables upsert); the compilers add `is_deleted = 0` where the table has it
  @impl true
  def final(table), do: table

  # per user and deterministic, like ClickHouse's SAMPLE BY cityHash64(distinct_id)
  @impl true
  def sample(table, fraction),
    do: "(SELECT * FROM #{table} WHERE hash(distinct_id) % 10000 < #{round(fraction * 10_000)})"

  @impl true
  def canon(expr, canon_fn), do: "#{canon_fn}(#{expr})"

  @impl true
  def time_bucket(unit, x) when unit in ["minute", "hour"], do: "date_trunc('#{unit}', #{x})"
  def time_bucket(unit, x), do: local_trunc(unit, x)

  defp local(x), do: "timezone({tz:String}, CAST(#{x} AS TIMESTAMP) AT TIME ZONE 'UTC')"

  # the bucket start in the project time zone, as a UTC instant
  defp local_trunc(unit, x),
    do: "CAST(timezone({tz:String}, date_trunc('#{unit}', #{local(x)})) AS TIMESTAMP)"

  @impl true
  def period_index("minute", x), do: "CAST(epoch(#{x}) // 60 AS BIGINT)"
  def period_index("hour", x), do: "CAST(epoch(#{x}) // 3600 AS BIGINT)"

  def period_index("day", x),
    do: "CAST(date_diff('day', DATE '1970-01-01', CAST(#{local(x)} AS DATE)) AS BIGINT)"

  def period_index("week", x),
    do:
      "CAST(date_diff('day', DATE '1970-01-01', CAST(date_trunc('week', #{local(x)}) AS DATE)) // 7 AS BIGINT)"

  def period_index("month", x),
    do: "CAST(year(#{local(x)}) * 12 + month(#{local(x)}) AS BIGINT)"

  def period_index("year", x), do: "CAST(year(#{local(x)}) AS BIGINT)"

  @impl true
  def floor_hour(x), do: "date_trunc('hour', #{x})"

  @impl true
  def start_of_day(x), do: local_trunc("day", x)

  @impl true
  def to_tz(x, tz), do: "timezone(#{tz}, CAST(#{x} AS TIMESTAMP) AT TIME ZONE 'UTC')"

  @impl true
  def date_diff(unit, a, b), do: "date_diff('#{unit}', #{a}, #{b})"

  @impl true
  def from_unix_ms(x), do: "epoch_ms(CAST(#{x} AS BIGINT))"

  @impl true
  def arg_max(v, k, nil), do: "arg_max(#{v}, #{k})"
  def arg_max(v, k, c), do: "arg_max(#{v}, #{k}) FILTER (WHERE #{c})"

  @impl true
  def arg_min(v, k, nil), do: "arg_min(#{v}, #{k})"
  def arg_min(v, k, c), do: "arg_min(#{v}, #{k}) FILTER (WHERE #{c})"

  # exact: ClickHouse's uniq is exact below 65 536 values, so DuckDB is never less exact (11 §4.3)
  @impl true
  def uniq(x, _mode, nil), do: "count(DISTINCT #{x})"
  def uniq(x, _mode, c), do: "count(DISTINCT #{x}) FILTER (WHERE #{c})"

  # exploded rollups (11 §7.3): the distinct stored values (no sentinel) plus the seeds of migrated sketches
  @impl true
  def merge(:uniq, col),
    do:
      "(count(DISTINCT #{col}) FILTER (WHERE #{col} <> '#{Layout.sentinel()}') + coalesce(sum(#{col}__seed), 0))"

  def merge(:arg_min, col), do: "arg_min(#{col}, #{col}__k)"
  def merge(:arg_max, col), do: "arg_max(#{col}, #{col}__k)"
  # an argMaxIf state is stored like argMax, its non-matching rows keyed below every matching one
  def merge(:arg_max_if, col), do: merge(:arg_max, col)
  def merge(:sum, col), do: "sum(#{col})"
  def merge(:count, col), do: "sum(#{col})"

  @impl true
  def quantiles(x, qs, cond, _mode) do
    f = "quantile_cont(#{x}, [#{Enum.join(qs, ", ")}])"
    if cond, do: "#{f} FILTER (WHERE #{cond})", else: f
  end

  @impl true
  def count_if(c), do: "count(*) FILTER (WHERE #{c})"

  @impl true
  def sum_if(x, c), do: "sum(#{x}) FILTER (WHERE #{c})"

  @impl true
  def group_list(x), do: "list(#{x})"

  @impl true
  def array_join(list, as), do: "CROSS JOIN unnest(#{list}) AS _aj(#{as})"

  @impl true
  def unnest(list), do: "unnest(#{list})"

  @impl true
  def list_map(lambda, list), do: "list_transform(#{list}, #{lambda(lambda)})"

  @impl true
  def list_filter(lambda, list), do: "list_filter(#{list}, #{lambda(lambda)})"

  @impl true
  def list_sort(list), do: "list_sort(#{list})"

  # ClickHouse arraySlice(a, offset, length) is 1-based with a length; DuckDB's end is inclusive
  @impl true
  def list_slice(list, offset, len),
    do: "list_slice(#{list}, #{offset}, (#{offset}) + (#{len}) - 1)"

  @impl true
  def list_has(list, v), do: "list_contains(#{list}, #{v})"

  @impl true
  def fold(lambda, list, init), do: "list_reduce(#{list}, #{lambda(lambda)}, #{init})"

  # `x -> e` / `(a, b) -> e` (the compilers' ClickHouse form) to DuckDB's `lambda x: e`
  defp lambda(text) do
    case Regex.run(~r/\A\s*\(?\s*([\w\s,]+?)\s*\)?\s*->\s*(.*)\z/s, text) do
      [_, params, body] -> "lambda #{params}: #{body}"
      nil -> text
    end
  end

  @impl true
  def window_funnel(_window, _ts, _conds),
    do: raise(ArgumentError, "windowFunnel on DuckDB is the funnel fold (#194)")

  @impl true
  def retention([c0 | rest]) do
    first = "bool_or(#{c0})"

    "[" <>
      Enum.map_join([first | Enum.map(rest, &"#{first} AND bool_or(#{&1})")], ", ", & &1) <> "]"
  end

  @impl true
  def lag(x, n, default), do: "lag(#{x}, #{n}, #{default})"

  @impl true
  def limit_by(n, keys), do: "QUALIFY row_number() OVER (PARTITION BY #{keys}) <= #{n}"

  @impl true
  def fill(_from, _to, _step),
    do: raise(ArgumentError, "WITH FILL on DuckDB is a range join (#194)")

  @impl true
  def regex_match(x, re), do: "regexp_matches(#{x}, #{re})"

  @impl true
  def regex_extract(x, re), do: "regexp_extract(#{x}, #{re})"

  @impl true
  def regex_replace_all(x, re, by), do: "regexp_replace(#{x}, #{re}, #{by}, 'g')"

  @impl true
  def hash64(x), do: "hash(#{x})"

  # the first 48 bits of a UUIDv7 are its unix milliseconds
  @impl true
  def uuid_v7_time(x),
    do: "epoch_ms(CAST(('0x' || left(replace(CAST(#{x} AS VARCHAR), '-', ''), 12)) AS BIGINT))"

  @impl true
  def json_string(x), do: "json_extract_string(#{x}, '$')"

  @impl true
  def json_text(col, path),
    do:
      "json_extract_string(#{col}, #{lit("$" <> Enum.map_join(path, &(".\"" <> String.replace(&1, "\"", "\\\"") <> "\"")))})"

  @impl true
  def json_keys(col), do: "json_keys(#{col})"

  @impl true
  def if_(c, a, b), do: "CASE WHEN #{c} THEN #{a} ELSE #{b} END"

  @impl true
  def multi_if(args) do
    {pairs, [default]} = Enum.split(args, length(args) - 1)

    whens =
      pairs |> Enum.chunk_every(2) |> Enum.map_join(" ", fn [c, v] -> "WHEN #{c} THEN #{v}" end)

    "CASE #{whens} ELSE #{default} END"
  end

  @impl true
  def if_null(a, b), do: "coalesce(#{a}, #{b})"

  @impl true
  def explain_estimate(sql), do: "EXPLAIN #{sql}"

  @impl true
  def ttl_expired(ttl), do: Layout.ttl_expired(ttl)

  # ---- stores (#195) ----

  @impl true
  def str(x), do: "CAST(#{x} AS VARCHAR)"

  # the session time zone is UTC (`Ket.Analytics.DuckDB.Owner`), so the cast keeps UTC wall time
  @impl true
  def now64, do: "CAST(now() AS TIMESTAMP)"

  @impl true
  def from_unix_s(x), do: "make_timestamp(CAST(#{x} AS BIGINT) * 1000000)"

  @impl true
  def to_datetime(x), do: "CAST(#{x} AS TIMESTAMP)"

  @impl true
  def to_unix_ms(x), do: "epoch_ms(#{x})"

  @impl true
  def time_ms(x), do: "epoch_ms(CAST(#{x} AS TIMESTAMP))"

  @impl true
  def add_days(x, days), do: "#{x} + to_days(CAST(#{days} AS INTEGER))"

  @impl true
  def lower(x), do: "lower(#{x})"

  @impl true
  def to_float(x), do: "CAST(#{x} AS DOUBLE)"

  @impl true
  def position(haystack, needle), do: "strpos(#{haystack}, #{needle})"

  @impl true
  def in_list(x, list), do: "list_contains(#{list}, #{x})"

  @impl true
  def lookup(x, from, to) do
    at = "coalesce(list_position(#{from}, #{x}), 0)"
    "CASE WHEN #{at} > 0 THEN list_extract(#{to}, #{at}) ELSE #{x} END"
  end

  @impl true
  def list_concat(a, b), do: "list_concat(#{a}, #{b})"

  # the `field` of every object of the array at `key` (`[]` when there is none, or the text is no JSON: an
  # empty payload, as ClickHouse's JSONExtract* answers a default)
  @impl true
  def json_array_field(col, key, field) do
    path = lit("$.#{key}[*].#{field}")

    "coalesce(CAST(json_extract_string(CASE WHEN json_valid(#{col}) THEN #{col} END, #{path}) AS VARCHAR[]), [])"
  end

  @impl true
  def json_row(cols) do
    pairs = Enum.map_join(cols, ", ", &"#{lit(&1)}, #{quote_ident(&1)}")
    "CAST(json_object(#{pairs}) AS VARCHAR)"
  end

  @impl true
  def star_except(cols), do: "* EXCLUDE (#{Enum.join(cols, ", ")})"

  # expanded, so each column compares in its own type (a row value is a STRUCT, typed as a whole)
  @impl true
  def tuple_gt([a], [x]), do: "#{a} > #{x}"
  def tuple_gt([a | as], [x | xs]), do: "(#{a} > #{x} OR (#{a} = #{x} AND #{tuple_gt(as, xs)}))"
end
