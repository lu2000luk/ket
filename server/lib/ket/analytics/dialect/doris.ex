defmodule Ket.Analytics.Dialect.Doris do
  @moduledoc """
  Apache Doris SQL (11 §3.4, §4.3). Parameters are inlined as typed literals by `render/2` (the 11 §4.3 fallback
  `Ket.Analytics.Doris.Inline`, chosen over server-side prepared statements so every Doris release and the group
  commit path behave the same): strings only through `lit/1`, numbers, dates and UUIDs formatted from their Elixir
  values, never pasted text.

  As built (#196, #197): the fragments follow the 11 §4.3 mapping. The compilers' remaining ClickHouse text is
  turned into Doris SQL by `rewrite/1` (`Ket.Analytics.Doris.Compat`) when a statement runs, and the Doris goldens
  record that text. Time values are UTC instants (`DATETIME`, the pools run `time_zone = '+00:00'`); a calendar
  bucket in the `tz` param is the UTC instant of its local start, like ClickHouse's `DateTime('tz')`. `fill/6` joins
  a generated bucket grid; `unnest/1` and `limit_by/2` return the ClickHouse forms that `rewrite/1` turns into a
  `LATERAL VIEW` and a `row_number()` window. Ordered and strict funnels fold through the `ket_funnel` UDAF
  (`Ket.Query.Funnels`, capability `fold: :udaf`, 11 §7.6). Canonical ids (`ket_canon(…)`) stay for the canon join
  rewrite of #198.
  """
  @behaviour Ket.Analytics.Dialect

  alias Ket.Analytics.Doris.Compat
  alias Ket.Analytics.DuckDB.Layout

  @placeholder ~r/'(?:[^'\\]|\\.)*'|\{(\w+):([^{}]+)\}/s

  @impl true
  def param(name, type), do: "{#{name}:#{type}}"

  @doc """
  Replaces every `{name:Type}` placeholder outside string literals with the literal of `params[name]`; the result
  has no parameters left. A placeholder without a value raises `ArgumentError`, like a missing ClickHouse param.
  """
  @impl true
  def render(sql, params) do
    params = Map.new(params, fn {k, v} -> {to_string(k), v} end)

    sql =
      Regex.replace(@placeholder, IO.iodata_to_binary(sql), fn
        whole, "", "" ->
          whole

        _, name, type ->
          case Map.fetch(params, name) do
            {:ok, v} -> value(v, String.trim(type))
            :error -> raise ArgumentError, "no value for query parameter #{name}"
          end
      end)

    {sql, []}
  end

  @doc "The SQL literal of `v` as a value of the logical (ClickHouse-named) type `type`."
  @spec value(term, String.t()) :: String.t()
  def value(nil, _type), do: "NULL"

  def value(v, "Nullable(" <> rest), do: value(v, String.trim_trailing(rest, ")"))
  def value(v, "LowCardinality(" <> rest), do: value(v, String.trim_trailing(rest, ")"))

  def value(list, "Array(" <> rest) when is_list(list) do
    inner = String.trim_trailing(rest, ")")
    "[" <> Enum.map_join(list, ", ", &value(&1, inner)) <> "]"
  end

  def value(<<_::128>> = bin, "UUID"), do: lit(uuid(bin))
  def value(v, "UUID") when is_binary(v), do: lit(String.downcase(v))
  def value(true, _), do: "1"
  def value(false, _), do: "0"
  def value(v, _) when is_integer(v), do: Integer.to_string(v)
  def value(v, _) when is_float(v), do: float(v)
  def value(%Decimal{} = d, _), do: Decimal.to_string(d, :normal)

  def value(%DateTime{} = t, type),
    do: value(DateTime.to_naive(DateTime.shift_zone!(t, "Etc/UTC")), type)

  def value(%NaiveDateTime{} = t, "Date" <> _ = type) when type in ["Date", "Date32"],
    do: lit(Date.to_iso8601(NaiveDateTime.to_date(t)))

  def value(%NaiveDateTime{} = t, _), do: lit(NaiveDateTime.to_string(t))
  def value(%Date{} = d, _), do: lit(Date.to_iso8601(d))
  def value(v, _) when is_binary(v), do: lit(v)
  def value(v, _) when is_atom(v), do: lit(Atom.to_string(v))

  defp float(f) do
    if f == Float.round(f) and abs(f) < 1.0e15,
      do: :erlang.float_to_binary(f, decimals: 1),
      else: :erlang.float_to_binary(f, [:short])
  end

  @doc "The canonical lowercase text of a 16-byte UUID."
  @spec uuid(<<_::128>>) :: String.t()
  def uuid(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>),
    do: Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))

  @impl true
  def quote_ident(name), do: "`" <> String.replace(name, "`", "``") <> "`"

  # MySQL-style escapes (Doris does not set NO_BACKSLASH_ESCAPES): backslash, quote and the control bytes that a
  # client library would escape, so a literal can never end early or carry a NUL into the parser
  @impl true
  def lit(s) do
    escaped =
      for <<c <- s>>, into: "" do
        case c do
          ?\\ -> "\\\\"
          ?' -> "\\'"
          0 -> "\\0"
          ?\n -> "\\n"
          ?\r -> "\\r"
          26 -> "\\Z"
          c -> <<c>>
        end
      end

    "'" <> escaped <> "'"
  end

  @soft_deleted ~w(user_id_overrides user_properties group_properties cohort_members)

  # merge-on-write Unique tables are merged at read time already; the tables CH reads through
  # ReplacingMergeTree(version, is_deleted) FINAL keep soft-deleted rows here, so FINAL drops them (11 §4.1)
  @impl true
  def final(table) do
    if base(table) in @soft_deleted,
      do: "(SELECT * FROM #{table} WHERE is_deleted = 0) AS #{base(table)}",
      else: table
  end

  # 11 §4.1: per-user deterministic sampling, like ClickHouse's SAMPLE BY cityHash64(distinct_id). A subquery,
  # since callers append their own WHERE or JOIN (CH's SAMPLE is a FROM modifier); `pmod` because
  # murmur_hash3_64 is signed and `%` keeps the dividend's sign
  @impl true
  def sample(table, fraction),
    do:
      "(SELECT * FROM #{table} WHERE pmod(murmur_hash3_64(distinct_id), 10000) < " <>
        "#{round(fraction * 10_000)}) AS #{base(table)}"

  defp base(table), do: table |> String.split(".") |> List.last()

  @impl true
  def canon(expr, _canon_fn), do: "coalesce(m.to_user_id, #{expr})"

  # minutes and hours are absolute (ClickHouse buckets them in UTC too); days and longer are local calendar units
  @impl true
  def time_bucket(unit, x) when unit in ["minute", "hour"], do: "date_trunc(#{x}, '#{unit}')"
  def time_bucket(unit, x), do: Compat.bucket_start(x, unit, "{tz:String}")

  @impl true
  def period_index("minute", x), do: "cast(floor(unix_timestamp(#{x}) / 60) AS BIGINT)"
  def period_index("hour", x), do: "cast(floor(unix_timestamp(#{x}) / 3600) AS BIGINT)"

  def period_index("day", x),
    do: "datediff(date(convert_tz(#{x}, 'UTC', {tz:String})), '1970-01-01')"

  def period_index("week", x),
    do:
      "cast(floor(datediff(date_trunc(convert_tz(#{x}, 'UTC', {tz:String}), 'week'), '1970-01-05') / 7) AS BIGINT)"

  def period_index("month", x),
    do:
      "(year(convert_tz(#{x}, 'UTC', {tz:String})) * 12 + month(convert_tz(#{x}, 'UTC', {tz:String})) - 1)"

  def period_index("year", x), do: "year(convert_tz(#{x}, 'UTC', {tz:String}))"

  @impl true
  def floor_hour(x), do: "date_trunc(#{x}, 'hour')"

  @impl true
  def start_of_day(x), do: Compat.bucket_start(x, "day", "{tz:String}")

  # an instant is the same instant in every zone; functions that take a tz apply it themselves
  @impl true
  def to_tz(x, _tz), do: x

  @impl true
  def date_diff(unit, a, b), do: "timestampdiff(#{String.upcase(unit)}, #{a}, #{b})"

  @impl true
  def from_unix_ms(x), do: "from_millisecond(#{x})"

  @impl true
  def arg_max(v, k, nil), do: "max_by(#{v}, #{k})"
  def arg_max(v, k, c), do: "max_by(if(#{c}, #{v}, NULL), if(#{c}, #{k}, NULL))"

  @impl true
  def arg_min(v, k, nil), do: "min_by(#{v}, #{k})"
  def arg_min(v, k, c), do: "min_by(if(#{c}, #{v}, NULL), if(#{c}, #{k}, NULL))"

  @impl true
  def uniq(x, :approx, nil), do: "approx_count_distinct(#{x})"
  def uniq(x, :exact, nil), do: "count(DISTINCT #{x})"
  def uniq(x, :approx, c), do: "approx_count_distinct(if(#{c}, #{x}, NULL))"
  def uniq(x, :exact, c), do: "count(DISTINCT if(#{c}, #{x}, NULL))"

  @impl true
  def merge(:uniq, col), do: "hll_union_agg(#{col})"
  def merge(:arg_min, col), do: "min_by_merge(#{col})"
  def merge(:arg_max, col), do: "max_by_merge(#{col})"
  def merge(:arg_max_if, col), do: "max_by_merge(#{col})"
  def merge(:sum, col), do: "sum(#{col})"
  def merge(:count, col), do: "sum(#{col})"

  @impl true
  # percentile_array is exact; Doris has no approximate variant over a list of levels
  def quantiles(x, qs, cond, _mode) do
    x = if cond, do: "if(#{cond}, #{x}, NULL)", else: x
    "percentile_array(#{x}, [#{Enum.join(qs, ", ")}])"
  end

  @impl true
  # coalesce: ClickHouse gives 0 on an empty set
  def count_if(c), do: "coalesce(sum(CASE WHEN #{c} THEN 1 ELSE 0 END), 0)"

  @impl true
  def sum_if(x, c), do: "coalesce(sum(CASE WHEN #{c} THEN #{x} END), 0)"

  @impl true
  def group_list(x), do: "collect_list(#{x})"

  @impl true
  def array_join(list, as), do: "LATERAL VIEW explode(#{list}) t_#{as} AS #{as}"

  # a select-list arrayJoin, which `rewrite/1` moves into a LATERAL VIEW of the scope's source
  @impl true
  def unnest(list), do: "arrayJoin(#{list})"

  @impl true
  def list_map(lambda, list), do: "array_map(#{lambda}, #{list})"

  @impl true
  def list_filter(lambda, list), do: "array_filter(#{lambda}, #{list})"

  @impl true
  def list_sort(list), do: "array_sort(#{list})"

  @impl true
  def list_slice(list, offset, len), do: "array_slice(#{list}, #{offset}, #{len})"

  @impl true
  def list_has(list, v), do: "array_contains(#{list}, #{v})"

  # Doris has no fold: funnels go through the `ket_funnel` UDAF (`fold` capability `:udaf`, 11 §7.6, #197)
  @impl true
  def fold(_lambda, list, _init), do: "ket_funnel(#{list})"

  @impl true
  def window_funnel(window, ts, conds),
    do: "window_funnel(#{window}, 'default', #{ts}, #{Enum.join(conds, ", ")})"

  @impl true
  def retention(conds), do: "retention(#{Enum.join(conds, ", ")})"

  @impl true
  def lag(x, n, default), do: "lag(#{x}, #{n}, #{default})"

  # `rewrite/1` turns it into a row_number() window over the scope (Doris has no LIMIT BY or QUALIFY)
  @impl true
  def limit_by(n, keys), do: "LIMIT #{n} BY #{keys}"

  # `sep` is the newline plus indent the ClickHouse form puts before its ORDER BY. shortcut: a `{key, default}`
  # key adds no default-key row to an empty result (DuckDB and ClickHouse do); add one if an empty chart needs it.
  @impl true
  def fill(body, keys, col, unit, defaults, sep) do
    keys = Enum.map(keys, &key_name/1)
    indent = String.trim_leading(sep, "\n")
    Compat.fill(body, keys, col, unit, defaults, {"from_fill", "to_fill", indent})
  end

  defp key_name({k, _default}), do: k
  defp key_name(k), do: k

  # the ClickHouse text, which `rewrite/1` (`Compat`) translates: zone-aware interval steps, `toDate`, `addDays`,
  # `sumMap`, `timeZoneOffset`. The fold's start and aliases are unused, `fold/3` is the `ket_funnel` UDAF.
  @impl true
  defdelegate funnel_states(n), to: Ket.Analytics.Dialect.CH

  @impl true
  defdelegate inline_alias(expr, name), to: Ket.Analytics.Dialect.CH

  @impl true
  defdelegate tz_offset(x, tz), to: Ket.Analytics.Dialect.CH

  @impl true
  defdelegate shift_local(x, op, n, unit), to: Ket.Analytics.Dialect.CH

  @impl true
  defdelegate histogram(x), to: Ket.Analytics.Dialect.CH

  @impl true
  defdelegate date_add_days(x, n), to: Ket.Analytics.Dialect.CH

  @impl true
  defdelegate local_date(x), to: Ket.Analytics.Dialect.CH

  @impl true
  def regex_match(x, re), do: "regexp(#{x}, #{re})"

  @impl true
  def regex_extract(x, re), do: "regexp_extract(#{x}, #{re}, 0)"

  @impl true
  def regex_replace_all(x, re, by), do: "regexp_replace(#{x}, #{re}, #{by})"

  @impl true
  def hash64(x), do: "murmur_hash3_64(#{x})"

  @impl true
  def uuid_v7_time(x),
    do: "from_millisecond(cast(conv(substr(replace(#{x}, '-', ''), 1, 12), 16, 10) AS BIGINT))"

  @impl true
  def json_string(x), do: "json_unquote(#{x})"

  @impl true
  def json_text(col, path),
    do: "json_extract_string(#{col}, #{lit("$." <> Enum.map_join(path, ".", &~s("#{&1}")))})"

  # json_extract_string already gives numbers and booleans as text
  @impl true
  def json_scalar(col, key), do: json_text(col, [key])

  @impl true
  def json_keys(col), do: "json_keys(#{col})"

  @impl true
  def if_(c, a, b), do: "if(#{c}, #{a}, #{b})"

  @impl true
  def multi_if(args) do
    {pairs, [default]} = Enum.split(args, -1)

    whens =
      pairs |> Enum.chunk_every(2) |> Enum.map_join(" ", fn [c, v] -> "WHEN #{c} THEN #{v}" end)

    "CASE #{whens} ELSE #{default} END"
  end

  @impl true
  def if_null(a, b), do: "ifnull(#{a}, #{b})"

  @impl true
  def explain_estimate(sql), do: "EXPLAIN #{sql}"

  @impl true
  def rewrite(sql), do: Compat.rewrite(sql)

  @doc """
  The rows a ClickHouse TTL expression has expired by the `{now:DateTime64(3)}` parameter (`Ket.Analytics.Janitor`),
  in Doris SQL: the same rewrite as DuckDB's (`Ket.Analytics.DuckDB.Layout.ttl_sql/2`) with Doris functions.
  """
  @impl true
  def ttl_expired(ttl),
    do: "#{ttl_sql(ttl)} <= cast({now:DateTime64(3)} AS DATETIME(3))"

  defp ttl_sql(expr), do: Layout.ttl_sql(expr, &ttl_call/2)

  defp ttl_call("toDateTime64", ["4294967295" | _]),
    do: "cast('2106-02-07 06:28:15' AS DATETIME(3))"

  defp ttl_call("toDate32", ["65535"]), do: "cast('2149-06-06' AS DATE)"
  defp ttl_call("toDateTime", [x]), do: "cast(#{ttl_sql(x)} AS DATETIME(3))"
  defp ttl_call(f, [x]) when f in ["toDate", "toDate32"], do: "cast(#{ttl_sql(x)} AS DATE)"
  defp ttl_call("toIntervalDay", [x]), do: "INTERVAL (#{ttl_sql(x)}) DAY"
  defp ttl_call("toIntervalHour", [x]), do: "INTERVAL (#{ttl_sql(x)}) HOUR"
  defp ttl_call(f, args), do: f <> "(" <> Enum.map_join(args, ", ", &ttl_sql/1) <> ")"

  # ---- stores (#198: DSR, retention, squash, exports) ----

  @impl true
  def str(x), do: "cast(#{x} AS STRING)"

  @impl true
  def md5_hex(x), do: "md5(#{x})"

  @impl true
  def sha256_hex(x), do: "sha2(#{x}, 256)"

  # pool sessions run in UTC (`SET time_zone = '+00:00'`), so now(3) is UTC wall time like the stored DATETIMEs
  @impl true
  def now64, do: "now(3)"

  @impl true
  def from_unix_s(x), do: "from_second(#{x})"

  @impl true
  def to_datetime(x), do: "cast(#{x} AS DATETIME(3))"

  @impl true
  def to_unix_ms(x), do: "milliseconds_diff(#{x}, '1970-01-01 00:00:00')"

  @impl true
  def time_ms(x), do: to_unix_ms(to_datetime(x))

  @impl true
  def add_days(x, days), do: "days_add(#{x}, #{days})"

  @impl true
  def lower(x), do: "lower(#{x})"

  @impl true
  def to_float(x), do: "cast(#{x} AS DOUBLE)"

  @impl true
  def position(haystack, needle), do: "locate(#{needle}, #{haystack})"

  # a bound list renders as an array literal, which cannot follow IN; `Ket.Analytics.Doris.Delete` turns it back
  # into `IN (…)` where a DELETE needs a plain predicate
  @impl true
  def in_list(x, list), do: "array_contains(#{list}, #{x})"

  @impl true
  def lookup(x, from, to) do
    at = "array_position(#{from}, #{x})"
    "if(#{at} > 0, element_at(#{to}, #{at}), #{x})"
  end

  @impl true
  def list_concat(a, b), do: "array_concat(#{a}, #{b})"

  # `[]` for text without the array (or no JSON at all), as ClickHouse's JSONExtract* answers a default
  @impl true
  def json_array_field(col, key, field) do
    path = lit("$.#{key}[*].#{field}")

    "ifnull(cast(json_extract(#{col}, #{path}) AS ARRAY<STRING>), cast([] AS ARRAY<STRING>))"
  end

  # `json_remove` (4.x) leaves a document without the path as it is; VARIANT goes through JSON
  @impl true
  def json_drop(col, keys, text?) do
    paths = Enum.map_join(keys, ", ", &lit("$." <> Jason.encode!(&1)))

    if text?,
      do:
        "if(json_valid(#{col}) = 1, cast(json_remove(cast(#{col} AS JSON), #{paths}) AS STRING), #{col})",
      else: "cast(json_remove(cast(#{col} AS JSON), #{paths}) AS VARIANT)"
  end

  @impl true
  def json_row(cols) do
    pairs = Enum.map_join(cols, ", ", &"#{lit(&1)}, #{quote_ident(&1)}")
    "cast(json_object(#{pairs}) AS STRING)"
  end

  @impl true
  def star_except(cols), do: "* EXCEPT (#{Enum.join(cols, ", ")})"

  # expanded column by column, like DuckDB's (Doris compares no row values)
  @impl true
  def tuple_gt([a], [x]), do: "#{a} > #{x}"
  def tuple_gt([a | as], [x | xs]), do: "(#{a} > #{x} OR (#{a} = #{x} AND #{tuple_gt(as, xs)}))"
end
