defmodule Ket.Messaging.SendTimeTest do
  # Send time (#419, 22 §7.3), the pure model: hour-of-week bins in the user's zone across DST changes, the decayed
  # histogram, the best 15-minute slot inside the window (ties: earliest) and recipient-local slots.
  use ExUnit.Case, async: true

  alias Ket.Messaging.Broadcasts.SendTime
  alias Ket.Messaging.Settings

  defp t(s), do: s |> DateTime.from_iso8601() |> elem(1)
  defp ms(s), do: DateTime.to_unix(t(s), :millisecond)

  test "the same local hour lands in one bin on both sides of a DST change" do
    ny = "America/New_York"
    # Monday 14:00 local: EDT before 2026-11-01, EST after
    assert SendTime.bin(t("2026-10-26T18:00:00Z"), ny) == 14
    assert SendTime.bin(t("2026-11-02T19:00:00Z"), ny) == 14
    assert SendTime.bin(t("2026-11-02T18:00:00Z"), ny) == 13

    rows = [{ms("2026-10-26T18:00:00Z"), 1.0, 1}, {ms("2026-11-02T19:00:00Z"), 3.0, 2}]
    {h, n} = SendTime.histogram(rows, ny, t("2026-11-08T12:00:00Z"))
    assert Map.keys(h) == [14] and n == 3
    # 12.75 and 5 17/24 days old, 30-day half-life
    assert_in_delta h[14], 0.5 ** (12.75 / 30) + 3 * 0.5 ** ((5 + 17 / 24) / 30), 1.0e-6
  end

  test "the best slot is the top local hour inside the window, after the DST change" do
    h = %{14 => 2.0, 20 => 1.0}

    # Sunday noon UTC, 48 h: Monday 14:00 EST is 19:00 UTC; Rome (CET since 2026-10-25) is 13:00 UTC
    assert SendTime.best_slot(h, t("2026-11-08T12:00:00Z"), 172_800_000, "America/New_York") ==
             t("2026-11-09T19:00:00.000Z")

    assert SendTime.best_slot(h, t("2026-11-08T12:00:00Z"), 172_800_000, "Europe/Rome") ==
             t("2026-11-09T13:00:00.000Z")

    # a window without a scoring hour: the earliest step, rounded up to 15 minutes
    assert SendTime.best_slot(h, t("2026-11-08T09:07:00Z"), 3_600_000, "Etc/UTC") ==
             t("2026-11-08T09:15:00.000Z")

    # spring forward (2026-03-08 02:00 → 03:00): Sunday 03:00 EDT is 07:00 UTC
    assert SendTime.best_slot(
             %{147 => 1.0},
             t("2026-03-08T05:00:00Z"),
             86_400_000,
             "America/New_York"
           ) ==
             t("2026-03-08T07:00:00.000Z")

    # ties: the earliest
    assert SendTime.best_slot(
             %{0 => 1.0, 1 => 1.0},
             t("2026-11-08T23:00:00Z"),
             86_400_000,
             "Etc/UTC"
           ) ==
             t("2026-11-09T00:00:00.000Z")
  end

  test "recipient_local: the same wall-clock time, tomorrow when it passed, the start outside the window" do
    from = t("2026-12-10T08:00:00Z")
    nine = ~T[09:00:00]

    assert SendTime.local_slot(from, nine, "America/New_York", 86_400_000) ==
             t("2026-12-10T14:00:00Z")

    assert SendTime.local_slot(from, nine, "Asia/Tokyo", 86_400_000) == t("2026-12-11T00:00:00Z")
    assert SendTime.local_slot(from, nine, "Asia/Tokyo", 3_600_000) == from
    assert SendTime.local_slot(from, ~T[08:00:00], "Etc/UTC", 3_600_000) == from

    # 02:30 does not exist on 2026-03-08 in New York: the end of the gap
    assert SendTime.local_slot(
             t("2026-03-08T05:00:00Z"),
             ~T[02:30:00],
             "America/New_York",
             86_400_000
           ) ==
             t("2026-03-08T07:00:00Z")
  end

  test "best_slot matches a per-quarter zone shift across DST and 30/45-minute zones" do
    naive = fn h, from, window, tz ->
      first = div(DateTime.to_unix(from, :millisecond) + 899_999, 900_000) * 900_000
      last = DateTime.to_unix(from, :millisecond) + window

      first
      |> Stream.iterate(&(&1 + 900_000))
      |> Stream.take_while(&(&1 <= last))
      |> Enum.reduce({first, -1.0}, fn q, {bt, bs} ->
        s = Map.get(h, SendTime.bin(DateTime.from_unix!(q, :millisecond), tz), 0.0)
        if s > bs, do: {q, s}, else: {bt, bs}
      end)
      |> elem(0)
      |> DateTime.from_unix!(:millisecond)
    end

    zones =
      ~w(America/New_York Australia/Lord_Howe Asia/Kathmandu Asia/Kolkata Europe/Rome Etc/UTC)

    froms =
      ~w(2026-03-07T12:07:00Z 2026-04-04T10:00:00Z 2026-10-03T13:30:00Z 2026-10-31T23:59:00Z)

    for tz <- zones, from <- froms, b <- [0, 2, 26, 50, 98, 145, 167] do
      h = %{b => 1.0, rem(b + 1, 168) => 1.0}

      assert SendTime.best_slot(h, t(from), 604_800_000, tz) ==
               naive.(h, t(from), 604_800_000, tz),
             "#{tz} #{from} #{b}"
    end
  end

  test "the messaging.sto setting validates" do
    d = Settings.defaults()
    assert length(d["sto"]["events"]) == 3
    assert {:ok, _} = Settings.merge(d, %{sto: %{events: [%{event: "purchase", weight: 2.5}]}})
    assert {:error, _} = Settings.merge(d, %{sto: %{events: []}})
    assert {:error, _} = Settings.merge(d, %{sto: %{events: [%{event: "x", weight: 101}]}})
    assert {:error, _} = Settings.merge(d, %{sto: %{events: [%{event: "", weight: 1}]}})
  end
end
