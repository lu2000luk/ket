defmodule Ket.Insights.StickinessLifecycleTest do
  # Executes compiled stickiness and lifecycle on ClickHouse (own migrated database, `readonly = 2` read pool)
  # and checks hand-computed results. Europe/Rome is UTC+1, UTC+2 from 2026-03-29 02:00 (a 23 h day).
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  # lifecycle's last window (03-31) is still running
  @now ~U[2026-03-31 12:00:00Z]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    F.events(fx, [
      # ---- stickiness (event st), Rome days 03-27..03-30 ----
      # user 1: every day
      {"a1", 1, "st", "2026-03-27 10:00:00", []},
      {"a2", 1, "st", "2026-03-28 10:00:00", []},
      {"a3", 1, "st", "2026-03-29 10:00:00", []},
      {"a4", 1, "st", "2026-03-30 21:30:00", []},
      # user 2: 23:30 Rome on the 28th, then 00:30 and 23:30 (CEST) on the 29th: two days
      {"b1", 2, "st", "2026-03-28 22:30:00", []},
      {"b2", 2, "st", "2026-03-28 23:30:00", []},
      {"b3", 2, "st", "2026-03-29 21:30:00", []},
      # user 3: 23:30 Rome on the 26th is before the range, 00:30 on the 27th inside: one day
      {"c1", 3, "st", "2026-03-26 22:30:00", []},
      {"c2", 3, "st", "2026-03-26 23:30:00", []},
      # users 4 and 5 merged: days 27 and 30
      {"d1", 4, "st", "2026-03-27 10:00:00", []},
      {"d2", 5, "st", "2026-03-27 11:00:00", []},
      {"d3", 5, "st", "2026-03-30 10:00:00", []},
      {"sb", 6, "st", "2026-03-27 10:00:00", bot: 1},
      {"se", 7, "st", "2026-03-28 10:00:00", env: F.other_env()},
      # ---- lifecycle (event lc), Rome days 03-27..03-31, 03-26 is the window before ----
      # user 11: first seen 03-20, then active every day
      {"l00", 11, "other", "2026-03-20 10:00:00", []},
      {"l01", 11, "lc", "2026-03-26 10:00:00", []},
      {"l02", 11, "lc", "2026-03-27 10:00:00", []},
      {"l03", 11, "lc", "2026-03-28 10:00:00", []},
      {"l04", 11, "lc", "2026-03-29 10:00:00", []},
      {"l05", 11, "lc", "2026-03-30 10:00:00", []},
      {"l06", 11, "lc", "2026-03-31 08:00:00", []},
      # user 12: new on 28, gone 29, back 30 (00:30 CEST), gone 31
      {"l11", 12, "lc", "2026-03-28 10:00:00", []},
      {"l12", 12, "lc", "2026-03-29 22:30:00", []},
      # user 13: first seen 03-01 (not read as events), resurrecting on 29 after a gap
      {"l21", 13, "lc", "2026-03-01 10:00:00", []},
      {"l22", 13, "lc", "2026-03-29 10:00:00", []},
      # user 14: 23:30 Rome on 28 (resurrecting), 00:30 on 29 (returning)
      {"l31", 14, "x", "2026-03-10 10:00:00", []},
      {"l32", 14, "lc", "2026-03-28 22:30:00", []},
      {"l33", 14, "lc", "2026-03-28 23:30:00", []},
      # users 15 and 16 merged: first seen 03-05 through 16, so 27 is resurrecting, not new
      {"l41", 15, "lc", "2026-03-27 10:00:00", []},
      {"l42", 16, "x", "2026-03-05 10:00:00", []},
      {"l43", 16, "lc", "2026-03-28 10:00:00", []},
      # user 19: active only in the window before the range: dormant on 27
      {"l51", 19, "lc", "2026-03-26 10:00:00", []},
      {"lb", 17, "lc", "2026-03-27 10:00:00", bot: 1},
      {"le", 18, "lc", "2026-03-27 10:00:00", env: F.other_env()}
    ])

    F.merge(fx, 5, 4)
    F.merge(fx, 16, 15)
    fx
  end

  defp run(fx, ast, opts \\ []) do
    ast
    |> Insights.run(
      [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now] ++ opts
    )
    |> parity(ast)
  end

  defp sticky(over \\ %{}) do
    Map.merge(
      %{
        "kind" => "stickiness",
        "date_range" => %{
          "from" => "2026-03-27",
          "to" => "2026-03-30",
          "timezone" => "Europe/Rome"
        },
        "series" => [%{"event" => "st"}, %{"event" => "nothing"}]
      },
      over
    )
  end

  defp lifecycle(over \\ %{}) do
    Map.merge(
      %{
        "kind" => "lifecycle",
        "date_range" => %{
          "from" => "2026-03-27",
          "to" => "2026-03-31",
          "timezone" => "Europe/Rome"
        },
        "series" => [%{"event" => "lc"}]
      },
      over
    )
  end

  defp hist(series), do: Enum.map(series.data, & &1.users)

  # {bucket, new, returning, resurrecting, dormant, incomplete}
  defp rows(r) do
    for p <- hd(r.series).data,
        do: {p.bucket, p.new, p.returning, p.resurrecting, p.dormant, p.incomplete}
  end

  test "stickiness: users by active local days; merged users are one; bots excluded", fx do
    {:ok, r} = run(fx, sticky())
    assert r.kind == "stickiness" and r.intervals == 4
    [a, b] = r.series
    assert {a.event, a.total, hist(a)} == {"st", 4, [1, 2, 0, 1]}
    # a series nobody did still has the full histogram
    assert {b.event, b.total, hist(b)} == {"nothing", 0, [0, 0, 0, 0]}
    assert Enum.map(a.data, & &1.intervals) == [1, 2, 3, 4]

    {:ok, r} = run(fx, sticky(%{"exclude_bots" => false}))
    assert hist(hd(r.series)) == [2, 2, 0, 1]
  end

  test "stickiness: week windows start Monday in the timezone", fx do
    {:ok, r} =
      run(
        fx,
        sticky(%{
          "interval" => "week",
          "date_range" => %{
            "from" => "2026-03-16",
            "to" => "2026-04-05",
            "timezone" => "Europe/Rome"
          }
        })
      )

    assert r.intervals == 3
    assert hist(hd(r.series)) == [2, 2, 0]
  end

  test "stickiness: env isolation", fx do
    {:ok, r} = run(fx, sticky(), env_id: F.other_env())
    assert hist(hd(r.series)) == [1, 0, 0, 0]
  end

  test "lifecycle: local days across DST, first_seen history, merged users, the running window",
       fx do
    {:ok, r} = run(fx, lifecycle())
    assert r.kind == "lifecycle" and r.interval == "day"

    assert rows(r) == [
             {"2026-03-27T00:00:00+01:00", 0, 1, 1, -1, false},
             {"2026-03-28T00:00:00+01:00", 1, 2, 1, 0, false},
             {"2026-03-29T00:00:00+01:00", 0, 2, 1, -2, false},
             {"2026-03-30T00:00:00+02:00", 0, 1, 1, -2, false},
             {"2026-03-31T00:00:00+02:00", 0, 1, 0, -1, true}
           ]

    assert hd(r.series).data
           |> Enum.map(& &1.ts)
           |> Enum.chunk_every(2, 1, :discard)
           |> Enum.map(fn [a, b] -> b - a end) == [86_400, 86_400, 82_800, 86_400]
  end

  test "lifecycle: env isolation and bots", fx do
    {:ok, r} = run(fx, lifecycle(), env_id: F.other_env())

    assert rows(r) |> Enum.take(2) ==
             [
               {"2026-03-27T00:00:00+01:00", 1, 0, 0, 0, false},
               {"2026-03-28T00:00:00+01:00", 0, 0, 0, -1, false}
             ]

    # the bot has no users row: its first event read is its first activity
    {:ok, r} = run(fx, lifecycle(%{"exclude_bots" => false}))
    assert rows(r) |> hd() == {"2026-03-27T00:00:00+01:00", 1, 1, 1, -1, false}
  end

  test "execution limits are carried by the statement", fx do
    # DuckDB has no rows-to-read limit (11 §4.4: max_range_days and the timeout cover it)
    if fx.backend == :clickhouse do
      assert {:error, %Ket.Error{code: :query_limit}} =
               run(fx, lifecycle(), limits: %{max_rows_to_read: 1})

      assert {:error, %Ket.Error{code: :query_limit}} =
               run(fx, sticky(), limits: %{max_rows_to_read: 1})
    end
  end
end
