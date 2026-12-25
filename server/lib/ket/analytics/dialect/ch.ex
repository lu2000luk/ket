defmodule Ket.Analytics.Dialect.CH do
  @moduledoc """
  ClickHouse SQL (11 §3.4): every fragment is the text the compilers wrote before `Ket.Analytics` (#191), so the
  ClickHouse golden SQL is byte-identical. Time helpers read the bound `tz` parameter (`Ket.Query.Params.new/3`).
  """
  @behaviour Ket.Analytics.Dialect

  @impl true
  def param(name, type), do: "{#{name}:#{type}}"

  # `{name:Type}` is ClickHouse's own placeholder syntax
  @impl true
  def render(sql, params), do: {sql, params}

  @impl true
  def quote_ident(name),
    do: "`" <> (name |> String.replace("\\", "\\\\") |> String.replace("`", "\\`")) <> "`"

  @impl true
  def lit(s), do: "'" <> (s |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")) <> "'"

  @impl true
  def final(table), do: "#{table} FINAL"

  # the fraction is a validated float: SAMPLE needs a literal, not a param
  @impl true
  def sample(table, fraction), do: "#{table} SAMPLE #{fraction}"

  @impl true
  def canon(expr, canon_fn), do: "#{canon_fn}(#{expr})"

  @impl true
  def time_bucket("minute", x),
    do: "toTimeZone(toDateTime(toStartOfInterval(#{x}, INTERVAL 1 MINUTE, 'UTC')), {tz:String})"

  def time_bucket("hour", x),
    do: "toTimeZone(toDateTime(toStartOfInterval(#{x}, INTERVAL 1 HOUR, 'UTC')), {tz:String})"

  def time_bucket("day", x), do: "toStartOfDay(#{x}, {tz:String})"
  def time_bucket("week", x), do: "toDateTime(toStartOfWeek(#{x}, 1, {tz:String}), {tz:String})"

  def time_bucket("month", x),
    do: "toDateTime(toStartOfInterval(#{x}, INTERVAL 1 MONTH, {tz:String}), {tz:String})"

  def time_bucket("year", x),
    do: "toDateTime(toStartOfInterval(#{x}, INTERVAL 1 YEAR, {tz:String}), {tz:String})"

  @impl true
  def period_index("minute", x), do: "toInt64(intDiv(toUnixTimestamp(toDateTime(#{x})), 60))"
  def period_index("hour", x), do: "toInt64(intDiv(toUnixTimestamp(toDateTime(#{x})), 3600))"
  def period_index("day", x), do: "toInt64(toRelativeDayNum(#{x}, {tz:String}))"

  def period_index("week", x),
    do: "toInt64(intDiv(toRelativeDayNum(toStartOfWeek(#{x}, 1, {tz:String})), 7))"

  def period_index("month", x), do: "toInt64(toRelativeMonthNum(#{x}, {tz:String}))"
  def period_index("year", x), do: "toInt64(toYear(#{x}, {tz:String}))"

  @impl true
  def floor_hour(x), do: "toStartOfHour(#{x})"

  @impl true
  def start_of_day(x), do: "toStartOfDay(#{x}, {tz:String})"

  @impl true
  def to_tz(x, tz), do: "toTimeZone(#{x}, #{tz})"

  @impl true
  def date_diff(unit, a, b), do: "dateDiff('#{unit}', #{a}, #{b})"

  @impl true
  def from_unix_ms(x), do: "fromUnixTimestamp64Milli(#{x}, 'UTC')"

  @impl true
  def arg_max(v, k, nil), do: "argMax(#{v}, #{k})"
  def arg_max(v, k, c), do: "argMaxIf(#{v}, #{k}, #{c})"

  @impl true
  def arg_min(v, k, nil), do: "argMin(#{v}, #{k})"
  def arg_min(v, k, c), do: "argMinIf(#{v}, #{k}, #{c})"

  @impl true
  def uniq(x, :approx, nil), do: "uniq(#{x})"
  def uniq(x, :exact, nil), do: "uniqExact(#{x})"
  def uniq(x, :approx, c), do: "uniqIf(#{x}, #{c})"
  def uniq(x, :exact, c), do: "uniqExactIf(#{x}, #{c})"

  @impl true
  def merge(:uniq, col), do: "uniqMerge(#{col})"
  def merge(:arg_min, col), do: "argMinMerge(#{col})"
  def merge(:arg_max, col), do: "argMaxMerge(#{col})"
  def merge(:arg_max_if, col), do: "argMaxIfMerge(#{col})"
  def merge(:sum, col), do: "sumMerge(#{col})"
  def merge(:count, col), do: "countMerge(#{col})"

  @impl true
  def quantiles(x, qs, cond, mode) do
    f = if mode == :exact, do: "quantilesExact", else: "quantiles"
    args = Enum.join(qs, ", ")
    if cond, do: "#{f}If(#{args})(#{x}, #{cond})", else: "#{f}(#{args})(#{x})"
  end

  @impl true
  def count_if(c), do: "countIf(#{c})"

  @impl true
  def sum_if(x, c), do: "sumIf(#{x}, #{c})"

  @impl true
  def group_list(x), do: "groupArray(#{x})"

  @impl true
  def array_join(list, as), do: "ARRAY JOIN #{list} AS #{as}"

  @impl true
  def unnest(list), do: "arrayJoin(#{list})"

  @impl true
  def list_map(lambda, list), do: "arrayMap(#{lambda}, #{list})"

  @impl true
  def list_filter(lambda, list), do: "arrayFilter(#{lambda}, #{list})"

  @impl true
  def list_sort(list), do: "arraySort(#{list})"

  @impl true
  def list_slice(list, offset, len), do: "arraySlice(#{list}, #{offset}, #{len})"

  @impl true
  def list_has(list, v), do: "has(#{list}, #{v})"

  @impl true
  def fold(lambda, list, init), do: "arrayFold(#{lambda}, #{list},\n          #{init})"

  @impl true
  def funnel_states(n),
    do: "arrayResize(CAST([], 'Array(Tuple(Array(UInt64), Array(UInt64)))'), #{n})"

  @impl true
  def inline_alias(expr, name), do: {"#{expr} AS #{name}", name}

  @impl true
  def window_funnel(window, ts, conds),
    do: "windowFunnel(#{window})(#{ts}, #{Enum.join(conds, ", ")})"

  @impl true
  def retention(conds), do: "retention(#{Enum.join(conds, ", ")})"

  @impl true
  def lag(x, n, default), do: "lagInFrame(#{x}, #{n}, #{default})"

  @impl true
  def limit_by(n, keys), do: "LIMIT #{n} BY #{keys}"

  @impl true
  def fill(body, keys, col, unit, _defaults, sep),
    do:
      "#{body}#{sep}ORDER BY #{Enum.map_join(keys ++ [col], ", ", &key_name/1)} WITH FILL FROM from_fill TO to_fill STEP INTERVAL 1 #{unit}"

  defp key_name({k, _default}), do: k
  defp key_name(k), do: k

  @impl true
  def regex_match(x, re), do: "match(#{x}, #{re})"

  @impl true
  def regex_extract(x, re), do: "extract(#{x}, #{re})"

  @impl true
  def regex_replace_all(x, re, by), do: "replaceRegexpAll(#{x}, #{re}, #{by})"

  @impl true
  def hash64(x), do: "cityHash64(#{x})"

  @impl true
  def uuid_v7_time(x), do: "UUIDv7ToDateTime(#{x})"

  @impl true
  def tz_offset(x, tz), do: "timeZoneOffset(toDateTime(#{x}, #{tz}))"

  # a DateTime carries its zone: interval arithmetic and toDate follow it
  @impl true
  def shift_local(x, op, n, unit), do: "#{x} #{op} INTERVAL #{n} #{unit}"

  @impl true
  def histogram(x), do: "sumMap([#{x}], [toUInt64(1)])"

  @impl true
  def date_add_days(x, n), do: "addDays(#{x}, #{n})"

  @impl true
  def local_date(x), do: "toDate(#{x})"

  @impl true
  def json_string(x), do: "JSONExtractString(#{x})"

  @impl true
  def json_text(col, path), do: "JSONExtractString(#{col}, #{Enum.map_join(path, ", ", &lit/1)})"

  @impl true
  def json_scalar(col, key) do
    k = lit(key)

    "if(JSONType(#{col}, #{k}) = 'String', JSONExtractString(#{col}, #{k}), JSONExtractRaw(#{col}, #{k}))"
  end

  @impl true
  def json_keys(col), do: "JSONExtractKeys(#{col})"

  @impl true
  def if_(c, a, b), do: "if(#{c}, #{a}, #{b})"

  @impl true
  def multi_if(args), do: "multiIf(#{Enum.join(args, ", ")})"

  @impl true
  def if_null(a, b), do: "ifNull(#{a}, #{b})"

  @impl true
  def explain_estimate(sql), do: "EXPLAIN ESTIMATE #{sql}"

  # ---- stores (#195): the text the DSR, retention, squash and export SQL had before ----

  @impl true
  def str(x), do: "toString(#{x})"

  @impl true
  def md5_hex(x), do: "lower(hex(MD5(#{x})))"

  @impl true
  def sha256_hex(x), do: "lower(hex(SHA256(#{x})))"

  @impl true
  def now64, do: "now64(3)"

  @impl true
  def from_unix_s(x), do: "toDateTime(#{x}, 'UTC')"

  @impl true
  def to_datetime(x), do: "toDateTime(#{x}, 'UTC')"

  @impl true
  def to_unix_ms(x), do: "toUnixTimestamp64Milli(#{x})"

  @impl true
  def time_ms(x), do: "toUnixTimestamp64Milli(toDateTime64(#{x}, 3, 'UTC'))"

  @impl true
  def add_days(x, days), do: "#{x} + toIntervalDay(#{days})"

  @impl true
  def lower(x), do: "lowerUTF8(#{x})"

  @impl true
  def to_float(x), do: "toFloat64(#{x})"

  @impl true
  def position(haystack, needle), do: "position(#{haystack}, #{needle})"

  @impl true
  def in_list(x, list), do: "#{x} IN #{list}"

  @impl true
  def lookup(x, from, to) do
    at = "indexOf(#{from}, #{x})"
    "if(#{at} > 0, arrayElement(#{to}, #{at}), #{x})"
  end

  @impl true
  def list_concat(a, b), do: "arrayConcat(#{a}, #{b})"

  @impl true
  def json_array_field(col, key, field),
    do:
      "arrayMap(x -> JSONExtractString(x, #{lit(field)}), JSONExtractArrayRaw(#{col}, #{lit(key)}))"

  # a null is no value to the JSON type, so the merged key is gone from it. Ket inserts JSON columns with
  # `json_type_escape_dots_in_keys`: a dotted key is the path `a%2Eb` there (`a.b` would be a nested one)
  @impl true
  def json_drop(col, keys, true),
    do: "if(isValidJSON(#{col}), JSONMergePatch(#{col}, #{null_patch(keys)}), #{col})"

  def json_drop(col, keys, false) do
    keys = Enum.map(keys, &String.replace(&1, ".", "%2E"))
    "JSONMergePatch(toJSONString(#{col}), #{null_patch(keys)})"
  end

  defp null_patch(keys), do: keys |> Map.new(&{&1, nil}) |> Jason.encode!() |> lit()

  @impl true
  def json_row(cols),
    do: "formatRowNoNewline('JSONEachRow', #{Enum.map_join(cols, ", ", &quote_ident/1)})"

  @impl true
  def star_except(cols), do: "* EXCEPT (#{Enum.join(cols, ", ")})"

  @impl true
  def tuple_gt(lhs, rhs), do: "(#{Enum.join(lhs, ", ")}) > (#{Enum.join(rhs, ", ")})"
end
