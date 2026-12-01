defmodule Ket.Insights.StickinessLifecycleMoreTest do
  # Stickiness and lifecycle with compare, compare_to and breakdowns, on real ClickHouse with hand-computed
  # results (UTC days).
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @now ~U[2026-04-10 12:00:00Z]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    sk = fn id, u, day, opts -> {id, u, "sk", "2026-" <> day <> " 10:00:00", opts} end
    lc = fn id, u, day -> {id, u, "lc", "2026-" <> day <> " 10:00:00", []} end

    F.events(fx, [
      # stickiness, 03-01..03-03: u1 every day (pro, pro, free), u2 once (free), u3 (+ merged u4) twice
      sk.("a1", 1, "03-01", props: %{plan: "pro"}),
      sk.("a2", 1, "03-02", props: %{plan: "pro"}),
      sk.("a3", 1, "03-03", props: %{plan: "free"}),
      sk.("b1", 2, "03-01", props: %{plan: "free"}),
      sk.("c1", 4, "03-02", []),
      sk.("c2", 3, "03-03", []),
      # the previous period 02-26..02-28: u1 twice, u2 once
      sk.("p1", 1, "02-26", []),
      sk.("p2", 1, "02-27", []),
      sk.("p3", 2, "02-28", []),
      sk.("o1", 1, "03-01", env: F.other_env()),
      # lifecycle, 03-02..03-04: u21 first seen 02-20, active 03-01 03-02 03-04; u22 03-03; u23 03-02 03-03
      {"l0", 21, "other", "2026-02-20 10:00:00", []},
      lc.("l1", 21, "03-01"),
      lc.("l2", 21, "03-02"),
      lc.("l3", 21, "03-04"),
      lc.("l4", 22, "03-03"),
      lc.("l5", 23, "03-02"),
      lc.("l6", 23, "03-03")
    ])

    F.user_props(fx, [{1, "tier", ~s("gold"), "string", 1}, {21, "tier", ~s("gold"), "string", 1}])

    F.merge(fx, 4, 3)
    fx
  end

  defp run(fx, ast, opts) do
    ast
    |> Insights.run(
      [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now] ++ opts
    )
    |> parity(ast)
  end

  defp run!(fx, ast, opts \\ []) do
    {:ok, r} = run(fx, ast, opts)
    r
  end

  defp sticky(over) do
    Map.merge(
      %{
        "kind" => "stickiness",
        "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-03", "timezone" => "UTC"},
        "interval" => "day",
        "series" => [%{"event" => "sk"}]
      },
      over
    )
  end

  defp life(over) do
    Map.merge(
      %{
        "kind" => "lifecycle",
        "date_range" => %{"from" => "2026-03-02", "to" => "2026-03-04", "timezone" => "UTC"},
        "interval" => "day",
        "series" => [%{"event" => "lc"}]
      },
      over
    )
  end

  defp hist(series), do: Enum.map(series.data, & &1.users)

  defp counts(series),
    do: for(d <- series.data, do: {d.new, d.returning, d.resurrecting, d.dormant})

  describe "stickiness" do
    test "compare: the previous period's histogram", fx do
      r = run!(fx, sticky(%{"compare" => "previous_period"}))
      assert hist(hd(r.series)) == [1, 1, 1]
      assert hist(hd(r.compare)) == [1, 1, 0]

      r = run!(fx, sticky(%{"compare_to" => "-1M"}))
      assert hist(hd(r.compare)) == [0, 0, 0]
    end

    test "breakdown by event property: windows with that value", fx do
      r = run!(fx, sticky(%{"breakdown" => %{"scope" => "event", "prop" => "plan"}}))
      assert r.intervals == 3

      assert Enum.map(r.series, &{&1.breakdown, &1.total, hist(&1)}) == [
               {"free", 2, [2, 0, 0]},
               {"$none", 1, [0, 1, 0]},
               {"pro", 1, [0, 1, 0]}
             ]
    end

    test "breakdown by user property; no actors gives no series but still N", fx do
      r = run!(fx, sticky(%{"breakdown" => %{"scope" => "user", "prop" => "tier"}}))

      assert Enum.map(r.series, &{&1.breakdown, hist(&1)}) == [
               {"$none", [1, 1, 0]},
               {"gold", [0, 0, 1]}
             ]

      r =
        run!(
          fx,
          sticky(%{
            "series" => [%{"event" => "nope"}],
            "breakdown" => %{"scope" => "user", "prop" => "tier"}
          })
        )

      assert r.series == [] and r.intervals == 3
    end
  end

  describe "lifecycle" do
    test "compare and compare_to", fx do
      r = run!(fx, life(%{"compare" => "previous_period"}))
      assert counts(hd(r.series)) == [{1, 1, 0, 0}, {1, 1, 0, -1}, {0, 0, 1, -2}]
      # 02-27..03-01: u21 resurrects on 03-01
      assert counts(hd(r.compare)) == [{0, 0, 0, 0}, {0, 0, 0, 0}, {0, 0, 1, 0}]

      r = run!(fx, life(%{"compare_to" => "-1M"}))
      assert counts(hd(r.compare)) == [{0, 0, 0, 0}, {0, 0, 0, 0}, {0, 0, 0, 0}]
    end

    test "breakdown by user property", fx do
      r = run!(fx, life(%{"breakdown" => %{"scope" => "user", "prop" => "tier"}}))
      by = Map.new(r.series, &{&1.breakdown, counts(&1)})
      assert by["gold"] == [{0, 1, 0, 0}, {0, 0, 0, -1}, {0, 0, 1, 0}]
      assert by["$none"] == [{1, 0, 0, 0}, {1, 1, 0, 0}, {0, 0, 0, -2}]
      assert Enum.map(r.series, & &1.breakdown) == ["$none", "gold"]
    end
  end
end
