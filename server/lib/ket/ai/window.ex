defmodule Ket.AI.Window do
  @moduledoc """
  Calendar-aligned time windows (01 §4.9, R-12) as unix seconds. `minute` and `hour` are epoch-aligned and ignore
  the timezone; `day`, `week` (ISO, Monday), `month` and `year` start at local midnight in `tz` (a DST day is 23 or
  25 h; a midnight that falls in a DST gap starts at the first instant after it, an ambiguous one at the first).
  An unknown `tz` is UTC.
  """

  @units [:minute, :hour, :day, :week, :month, :year]

  @type unit :: :minute | :hour | :day | :week | :month | :year

  @doc "The window units, shortest first."
  @spec units() :: [unit()]
  def units, do: @units

  @doc "The unit named `name` (`\"day\"`), or nil."
  @spec unit(String.t() | atom()) :: unit() | nil
  def unit(name) when is_atom(name), do: if(name in @units, do: name)
  def unit(name) when is_binary(name), do: Enum.find(@units, &(Atom.to_string(&1) == name))
  def unit(_), do: nil

  @doc "The start of the `unit` window holding instant `s`."
  @spec start(unit(), integer(), String.t()) :: integer()
  def start(:minute, s, _tz), do: s - Integer.mod(s, 60)
  def start(:hour, s, _tz), do: s - Integer.mod(s, 3600)

  def start(unit, s, tz) do
    d = local_date(s, tz)

    d =
      case unit do
        :day -> d
        :week -> Date.add(d, 1 - Date.day_of_week(d))
        :month -> Date.beginning_of_month(d)
        :year -> Date.new!(d.year, 1, 1)
      end

    midnight(d, tz)
  end

  @doc "The start of the window after the one starting at `start` (a value of `start/3`)."
  @spec next(unit(), integer(), String.t()) :: integer()
  def next(:minute, start, _tz), do: start + 60
  def next(:hour, start, _tz), do: start + 3600

  def next(unit, start, tz) do
    d = local_date(start, tz)

    d =
      case unit do
        :day -> Date.add(d, 1)
        :week -> Date.add(d, 7)
        :month -> Date.add(d, Date.days_in_month(d))
        :year -> Date.new!(d.year + 1, 1, 1)
      end

    midnight(d, tz)
  end

  @doc "The start of the window before the one starting at `start`."
  @spec prev(unit(), integer(), String.t()) :: integer()
  def prev(unit, start, tz), do: start(unit, start - 1, tz)

  @doc "`[{unit, start}]` of every unit for instant `s`."
  @spec starts(integer(), String.t()) :: [{unit(), integer()}]
  def starts(s, tz), do: Enum.map(@units, &{&1, start(&1, s, tz)})

  @doc "Whether `tz` is a timezone the database knows."
  @spec valid_tz?(term()) :: boolean()
  def valid_tz?(tz) when is_binary(tz), do: match?({:ok, _}, DateTime.now(tz))
  def valid_tz?(_), do: false

  defp local_date(s, "UTC"), do: s |> DateTime.from_unix!() |> DateTime.to_date()

  defp local_date(s, tz) do
    case s |> DateTime.from_unix!() |> DateTime.shift_zone(tz) do
      {:ok, dt} -> DateTime.to_date(dt)
      {:error, _} -> local_date(s, "UTC")
    end
  end

  defp midnight(d, "UTC"), do: d |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix()

  defp midnight(d, tz) do
    case DateTime.new(d, ~T[00:00:00], tz) do
      {:ok, dt} -> DateTime.to_unix(dt)
      {:ambiguous, first, _} -> DateTime.to_unix(first)
      {:gap, _, after_gap} -> DateTime.to_unix(after_gap)
      {:error, _} -> midnight(d, "UTC")
    end
  end
end
