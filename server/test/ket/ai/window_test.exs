defmodule Ket.AI.WindowTest do
  # R-12 / 01 §4.9 windows: epoch-aligned minute and hour, local-midnight day/week/month/year in the project
  # timezone, DST days of 23 and 25 hours, ISO weeks, non-whole-hour offsets.
  use ExUnit.Case, async: true

  alias Ket.AI.Window

  defp u(iso), do: iso |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix()
  defp iso(s), do: s |> DateTime.from_unix!() |> DateTime.to_iso8601()

  test "minute and hour are epoch-aligned whatever the timezone" do
    s = u("2026-11-22T10:47:31Z")

    for tz <- ["UTC", "Asia/Kathmandu", "America/New_York"] do
      assert iso(Window.start(:minute, s, tz)) == "2026-11-22T10:47:00Z"
      assert iso(Window.start(:hour, s, tz)) == "2026-11-22T10:00:00Z"
      assert Window.next(:hour, Window.start(:hour, s, tz), tz) == u("2026-11-22T11:00:00Z")
    end
  end

  test "day, week, month and year start at local midnight" do
    s = u("2026-11-22T10:47:31Z")

    assert Window.starts(s, "UTC") == [
             minute: u("2026-11-22T10:47:00Z"),
             hour: u("2026-11-22T10:00:00Z"),
             day: u("2026-11-22T00:00:00Z"),
             # 2026-11-22 is a Sunday: the ISO week started Monday the 16th
             week: u("2026-11-16T00:00:00Z"),
             month: u("2026-11-01T00:00:00Z"),
             year: u("2026-01-01T00:00:00Z")
           ]

    # Rome is UTC+1 in November
    assert Window.start(:day, s, "Europe/Rome") == u("2026-11-21T23:00:00Z")
    assert Window.start(:week, s, "Europe/Rome") == u("2026-11-15T23:00:00Z")
    assert Window.start(:month, s, "Europe/Rome") == u("2026-10-31T23:00:00Z")
    assert Window.start(:year, s, "Europe/Rome") == u("2025-12-31T23:00:00Z")
    # +05:45: local midnight is not on a whole UTC hour
    assert Window.start(:day, s, "Asia/Kathmandu") == u("2026-11-21T18:15:00Z")
  end

  test "a DST day is 23 or 25 hours long" do
    tz = "Europe/Rome"
    spring = Window.start(:day, u("2026-03-29T12:00:00Z"), tz)
    assert spring == u("2026-03-28T23:00:00Z")
    assert Window.next(:day, spring, tz) - spring == 23 * 3600

    autumn = Window.start(:day, u("2026-10-25T12:00:00Z"), tz)
    assert autumn == u("2026-10-24T22:00:00Z")
    assert Window.next(:day, autumn, tz) - autumn == 25 * 3600
  end

  test "next and prev walk whole windows: start(s) <= s < next(start(s))" do
    for tz <- ["UTC", "Europe/Rome", "America/Havana", "Australia/Lord_Howe", "Asia/Kathmandu"],
        unit <- Window.units(),
        s <- Enum.map(0..40, &(u("2026-01-01T00:00:00Z") + &1 * 9 * 86_400 + &1 * 3_777)) do
      start = Window.start(unit, s, tz)
      nxt = Window.next(unit, start, tz)
      assert start <= s and s < nxt, "#{unit} #{tz} #{iso(s)}"
      assert Window.start(unit, nxt, tz) == nxt
      assert Window.next(unit, Window.prev(unit, start, tz), tz) == start
    end
  end

  test "an unknown timezone is UTC; unit names parse" do
    s = u("2026-11-22T10:47:31Z")
    assert Window.start(:day, s, "Mars/Olympus") == Window.start(:day, s, "UTC")
    refute Window.valid_tz?("Mars/Olympus")
    assert Window.valid_tz?("Europe/Rome")
    assert Window.unit("week") == :week
    assert Window.unit("fortnight") == nil
  end
end
