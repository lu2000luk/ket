defmodule Ket.Messaging.Broadcasts.Recurrence do
  @moduledoc """
  Broadcast recurrence (05 §11.1 trigger `recurrence`): an RFC 5545 RRULE subset, `rrule:FREQ=DAILY|WEEKLY|MONTHLY`
  with `INTERVAL` (1..365), `BYDAY` (`MO`..`SU`; DAILY and WEEKLY), `BYMONTHDAY` (1..31; MONTHLY; a month without
  that day is skipped), `COUNT` (runs in all) and `UNTIL` (`YYYYMMDDTHHMMSSZ`). Every occurrence falls at the time of
  day (UTC) of the first run, `at`.
  """
  @days ~w(MO TU WE TH FR SA SU)
  @freqs ~w(DAILY WEEKLY MONTHLY)
  @max_days 3_700

  @type t :: %{
          freq: String.t(),
          interval: pos_integer(),
          byday: [1..7],
          bymonthday: [1..31],
          count: pos_integer() | nil,
          until: DateTime.t() | nil
        }

  @doc "Parses `rrule:...` (the prefix is optional, case-insensitive). `{:ok, rule}` or `{:error, message}`."
  @spec parse(String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(src) when is_binary(src) and byte_size(src) <= 500 do
    body = Regex.replace(~r/\Arrule:/i, String.trim(src), "")
    base = %{freq: nil, interval: 1, byday: [], bymonthday: [], count: nil, until: nil}

    body
    |> String.split(";", trim: true)
    |> Enum.reduce_while({:ok, base}, fn part, {:ok, acc} ->
      case String.split(part, "=", parts: 2) do
        [k, v] -> field(String.upcase(k), String.upcase(v), acc)
        _ -> {:halt, {:error, "#{part} is not KEY=VALUE"}}
      end
    end)
    |> case do
      {:ok, %{freq: nil}} -> {:error, "FREQ is required (DAILY, WEEKLY or MONTHLY)"}
      other -> other
    end
  end

  def parse(_), do: {:error, "must be an rrule: string of at most 500 bytes"}

  defp field("FREQ", v, acc) when v in @freqs, do: {:cont, {:ok, %{acc | freq: v}}}

  defp field("INTERVAL", v, acc) do
    case Integer.parse(v) do
      {n, ""} when n in 1..365 -> {:cont, {:ok, %{acc | interval: n}}}
      _ -> {:halt, {:error, "INTERVAL must be 1..365"}}
    end
  end

  defp field("BYDAY", v, acc) do
    days = String.split(v, ",")

    if days != [] and Enum.all?(days, &(&1 in @days)),
      do: {:cont, {:ok, %{acc | byday: Enum.map(days, &dow/1)}}},
      else: {:halt, {:error, "BYDAY must list MO, TU, WE, TH, FR, SA or SU"}}
  end

  defp field("BYMONTHDAY", v, acc) do
    days = Enum.map(String.split(v, ","), &Integer.parse/1)

    if days != [] and Enum.all?(days, &match?({d, ""} when d in 1..31, &1)),
      do: {:cont, {:ok, %{acc | bymonthday: Enum.map(days, &elem(&1, 0))}}},
      else: {:halt, {:error, "BYMONTHDAY must list days 1..31"}}
  end

  defp field("COUNT", v, acc) do
    case Integer.parse(v) do
      {n, ""} when n in 1..10_000 -> {:cont, {:ok, %{acc | count: n}}}
      _ -> {:halt, {:error, "COUNT must be 1..10000"}}
    end
  end

  defp field("UNTIL", v, acc) do
    with <<y::binary-4, mo::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2,
           "Z">> <-
           v,
         {:ok, at, 0} <- DateTime.from_iso8601("#{y}-#{mo}-#{d}T#{h}:#{mi}:#{s}Z") do
      {:cont, {:ok, %{acc | until: at}}}
    else
      _ -> {:halt, {:error, "UNTIL must be YYYYMMDDTHHMMSSZ"}}
    end
  end

  defp field("FREQ", _v, _acc), do: {:halt, {:error, "FREQ must be DAILY, WEEKLY or MONTHLY"}}
  defp field(k, _v, _acc), do: {:halt, {:error, "#{k} is not supported"}}

  defp dow(day), do: Enum.find_index(@days, &(&1 == day)) + 1

  @doc """
  The first occurrence of `rule` (starting at `start`, the first run) strictly after `after`, or nil when the rule
  ends (`COUNT` reached with `runs` runs done, `UNTIL` passed, or none within ten years).
  """
  @spec next(t(), DateTime.t(), DateTime.t(), non_neg_integer()) :: DateTime.t() | nil
  def next(%{count: c}, _start, _after, runs) when is_integer(c) and runs >= c, do: nil

  def next(rule, start, after_at, _runs) do
    time = DateTime.to_time(start)
    from = Enum.max([DateTime.to_date(start), DateTime.to_date(after_at)], Date)

    found =
      Enum.find_value(0..@max_days, fn i ->
        d = Date.add(from, i)
        at = DateTime.new!(d, time, "Etc/UTC")

        cond do
          DateTime.compare(at, after_at) != :gt or DateTime.compare(at, start) == :lt -> nil
          not hit?(rule, DateTime.to_date(start), d) -> nil
          rule.until && DateTime.compare(at, rule.until) == :gt -> :stop
          true -> at
        end
      end)

    if found == :stop, do: nil, else: found
  end

  defp hit?(%{freq: "DAILY"} = r, sd, d),
    do:
      rem(Date.diff(d, sd), r.interval) == 0 and (r.byday == [] or Date.day_of_week(d) in r.byday)

  defp hit?(%{freq: "WEEKLY"} = r, sd, d) do
    weeks = div(Date.diff(monday(d), monday(sd)), 7)
    days = if r.byday == [], do: [Date.day_of_week(sd)], else: r.byday
    rem(weeks, r.interval) == 0 and Date.day_of_week(d) in days
  end

  defp hit?(%{freq: "MONTHLY"} = r, sd, d) do
    months = (d.year - sd.year) * 12 + d.month - sd.month
    days = if r.bymonthday == [], do: [sd.day], else: r.bymonthday
    rem(months, r.interval) == 0 and d.day in days
  end

  defp monday(d), do: Date.add(d, 1 - Date.day_of_week(d))
end
