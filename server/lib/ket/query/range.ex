defmodule Ket.Query.Range do
  @moduledoc """
  Date ranges and window units (01 §4.9). Calendar arithmetic runs in ClickHouse, which owns the timezone
  database: `from_ts`/`to_ts` are scalar SQL expressions of type `DateTime64(3, 'UTC')` (the range is
  `from_ts <= ts < to_ts`), built from the bound `now` and `tz` params. Elixir only parses the spec and
  estimates the span (to enforce limits and pick the plan); the estimate is within a day of the real range.

  Windows: `minute` and `hour` are epoch-aligned; `day`, `week` (ISO, Monday), `month` and `year` start at
  local midnight in the timezone, so a DST day is 23 or 25 h.
  """
  alias Ket.Query.Params

  @unit_secs %{
    "minute" => 60,
    "hour" => 3600,
    "day" => 86_400,
    "week" => 604_800,
    "month" => 2_592_000,
    "year" => 31_536_000
  }
  @rel_units %{
    "m" => "minute",
    "h" => "hour",
    "d" => "day",
    "w" => "week",
    "M" => "month",
    "y" => "year"
  }
  @interval_sql %{
    "minute" => "MINUTE",
    "hour" => "HOUR",
    "day" => "DAY",
    "week" => "WEEK",
    "month" => "MONTH",
    "year" => "YEAR"
  }
  @subtract %{
    "minute" => "subtractMinutes",
    "hour" => "subtractHours",
    "day" => "subtractDays",
    "week" => "subtractWeeks",
    "month" => "subtractMonths",
    "year" => "subtractYears"
  }

  @type spec ::
          :now
          | {:rel, non_neg_integer, String.t()}
          | {:date, Date.t()}
          | {:local, NaiveDateTime.t()}
          | {:instant, DateTime.t()}

  # bounds on untrusted input: `-N<unit>` reaches back at most 50 years; absolute years stay well inside
  # what DateTime64(3) and Elixir's calendar hold
  @max_rel_secs 50 * 31_536_000
  @years 1970..2200

  def unit_secs(unit), do: Map.fetch!(@unit_secs, unit)
  def interval_sql(unit), do: Map.fetch!(@interval_sql, unit)

  @doc "Parses one side of `date_range`. `nil` is `:now` (only meaningful for `to`)."
  @spec parse(String.t() | nil) :: {:ok, spec} | :error
  def parse(nil), do: {:ok, :now}

  def parse("-" <> rest) do
    with {n, <<u>>} when n >= 0 <- Integer.parse(rest),
         unit when unit != nil <- @rel_units[<<u>>],
         true <- n * @unit_secs[unit] <= @max_rel_secs do
      {:ok, {:rel, n, unit}}
    else
      _ -> :error
    end
  end

  def parse(s) when is_binary(s) do
    with :error <- date(s),
         :error <- instant(s),
         :error <- local(s) do
      :error
    else
      {:ok, spec} -> if year(spec) in @years, do: {:ok, spec}, else: :error
    end
  end

  defp year({_, %{year: y}}), do: y

  defp date(s) do
    case Date.from_iso8601(s) do
      {:ok, d} -> {:ok, {:date, d}}
      _ -> :error
    end
  end

  defp instant(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _offset} -> {:ok, {:instant, dt}}
      _ -> :error
    end
  end

  defp local(s) do
    case NaiveDateTime.from_iso8601(s) do
      {:ok, n} -> {:ok, {:local, n}}
      _ -> :error
    end
  end

  @doc "Approximate UTC instant of a parsed side, for limit checks and planning."
  @spec approx(spec, :from | :to, DateTime.t()) :: DateTime.t()
  def approx(:now, _, now), do: now
  def approx({:rel, n, unit}, side, now), do: rel_approx(now, n, unit, side)
  def approx({:date, d}, :from, _), do: DateTime.new!(d, ~T[00:00:00])
  def approx({:date, d}, :to, _), do: DateTime.new!(Date.add(d, 1), ~T[00:00:00])
  def approx({:local, n}, _, _), do: DateTime.from_naive!(n, "Etc/UTC")
  def approx({:instant, dt}, _, _), do: dt

  defp rel_approx(now, n, unit, side) do
    shifted = DateTime.add(now, -n * @unit_secs[unit], :second)

    if side == :to do
      end_of = DateTime.add(shifted, @unit_secs[unit], :second)
      if DateTime.compare(end_of, now) == :gt, do: now, else: end_of
    else
      shifted
    end
  end

  @doc """
  True when the side lands on an hour boundary in every timezone with whole-hour offsets, so an hourly rollup
  can answer a query that starts or ends there.
  """
  @spec hour_aligned?(spec) :: boolean
  def hour_aligned?({:shift, spec, _n, unit}), do: unit != "minute" and hour_aligned?(spec)
  def hour_aligned?(:now), do: true
  def hour_aligned?({:rel, _, unit}), do: unit != "minute"
  def hour_aligned?({:date, _}), do: true
  def hour_aligned?(_), do: false

  @doc "Number of buckets a span covers, rounded up (+2 for the partial edge buckets)."
  @spec bucket_count(DateTime.t(), DateTime.t(), String.t()) :: non_neg_integer
  def bucket_count(from, to, interval) do
    div(DateTime.diff(to, from, :second), @unit_secs[interval]) + 2
  end

  # ---- SQL ----

  @doc "Local window start of `x` (a `DateTime`/`DateTime64` expression) as `DateTime('<tz>')`; needs the `tz` param."
  @spec bucket_sql(String.t(), String.t()) :: String.t()
  def bucket_sql("minute", x),
    do: "toTimeZone(toDateTime(toStartOfInterval(#{x}, INTERVAL 1 MINUTE, 'UTC')), {tz:String})"

  def bucket_sql("hour", x),
    do: "toTimeZone(toDateTime(toStartOfInterval(#{x}, INTERVAL 1 HOUR, 'UTC')), {tz:String})"

  def bucket_sql("day", x), do: "toStartOfDay(#{x}, {tz:String})"
  def bucket_sql("week", x), do: "toDateTime(toStartOfWeek(#{x}, 1, {tz:String}), {tz:String})"

  def bucket_sql("month", x),
    do: "toDateTime(toStartOfInterval(#{x}, INTERVAL 1 MONTH, {tz:String}), {tz:String})"

  def bucket_sql("year", x),
    do: "toDateTime(toStartOfInterval(#{x}, INTERVAL 1 YEAR, {tz:String}), {tz:String})"

  @doc """
  The `WITH` scalars every statement starts with: `now_ts`, `from_ts`, `to_ts` (a half-open range) and
  `from_fill`, `to_fill` (the `WITH FILL` bounds as `DateTime('<tz>')`). `period` is `:current` or `:previous`
  (the span of the same length directly before, aligned to a bucket start).
  """
  @spec with_sql({term, term}, String.t(), :current | :previous, Params.t()) ::
          {String.t(), Params.t()}
  def with_sql({from, to}, interval, period, params) do
    {f, params} = side_sql(from, :from, params)
    {t, params} = side_sql(to, :to, params)
    capped_to = "least(#{t}, now_ts + toIntervalMillisecond(1))"

    {ctes, from_ts, to_ts} =
      case period do
        :current ->
          {[], f, capped_to}

        :previous ->
          span = "(toUnixTimestamp64Milli(to_cur) - toUnixTimestamp64Milli(from_cur))"
          prev = "fromUnixTimestamp64Milli(toUnixTimestamp64Milli(from_cur) - #{span}, 'UTC')"

          {["#{f} AS from_cur", "#{capped_to} AS to_cur"],
           "toDateTime64(#{bucket_sql(interval, prev)}, 3, 'UTC')", "from_cur"}
      end

    sql =
      Enum.join(
        ["fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts"] ++
          ctes ++
          [
            "#{from_ts} AS from_ts",
            "#{to_ts} AS to_ts",
            "#{bucket_sql(interval, "from_ts")} AS from_fill",
            "toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill"
          ],
        ",\n     "
      )

    {sql, params}
  end

  @doc """
  The range shifted back by `n` units (calendar arithmetic in the timezone), for `compare_to`: both sides
  become `{:shift, spec, n, unit}`, compiled as the side's instant minus the interval.
  """
  @spec shift({term, term}, pos_integer, String.t()) :: {term, term}
  def shift({from, to}, n, unit), do: {{:shift, from, n, unit}, {:shift, to, n, unit}}

  defp side_sql({:shift, spec, n, unit}, side, params) do
    {inner, params} = side_sql(spec, side, params)

    {"toDateTime64(#{@subtract[unit]}(toTimeZone(#{inner}, {tz:String}), #{n}), 3, 'UTC')",
     params}
  end

  # +1 ms: the upper bound is exclusive and an event stamped exactly `now` belongs to the range
  defp side_sql(:now, _side, params), do: {"now_ts + toIntervalMillisecond(1)", params}

  defp side_sql({:rel, n, unit}, side, params) do
    shifted = "#{@subtract[unit]}(toTimeZone(now_ts, {tz:String}), #{n})"
    floored = bucket_sql(unit, shifted)

    expr =
      if side == :from,
        do: floored,
        else: "#{floored} + INTERVAL 1 #{@interval_sql[unit]}"

    {"toDateTime64(#{expr}, 3, 'UTC')", params}
  end

  defp side_sql({:date, d}, side, params) do
    {ph, params} = Params.bind(params, Date.to_iso8601(d), "String")
    base = "toDateTime64(toDate(#{ph}), 3, {tz:String})"
    expr = if side == :from, do: base, else: "addDays(#{base}, 1)"
    {"toTimeZone(#{expr}, 'UTC')", params}
  end

  defp side_sql({:local, n}, _side, params) do
    {ph, params} =
      Params.bind(params, n |> NaiveDateTime.to_iso8601() |> String.replace("T", " "), "String")

    {"toTimeZone(toDateTime64(#{ph}, 3, {tz:String}), 'UTC')", params}
  end

  defp side_sql({:instant, dt}, _side, params) do
    {ph, params} = Params.bind(params, DateTime.to_unix(dt, :millisecond), "Int64")
    {"fromUnixTimestamp64Milli(#{ph}, 'UTC')", params}
  end
end
