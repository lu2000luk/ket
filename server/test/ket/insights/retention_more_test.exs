defmodule Ket.Insights.RetentionMoreTest do
  # Retention options beyond 02 §10.3 (cumulative, brackets, breakdown, average row) on real ClickHouse, with
  # hand-computed triangles.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @now ~U[2026-04-10 12:00:00Z]

  # r_s (start = return), range 03-01..03-03 by day (UTC):
  #   u1 03-01 (pro), 03-03, 03-06    u2 03-01 (free), 03-02    u3 03-02 (pro), 03-05
  #   u4 03-03 (free)                 u6 03-01 (as anonymous u5, merged), 03-04
  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    e = fn id, u, day, opts -> {id, u, "r_s", "2026-03-#{day} 10:00:00", opts} end

    F.events(fx, [
      e.("a1", 1, "01", props: %{plan: "pro"}),
      e.("a2", 1, "03", []),
      e.("a3", 1, "06", []),
      e.("b1", 2, "01", props: %{plan: "free"}),
      e.("b2", 2, "02", []),
      e.("c1", 3, "02", props: %{plan: "pro"}),
      e.("c2", 3, "05", []),
      e.("d1", 4, "03", props: %{plan: "free"}),
      e.("g1", 5, "01", []),
      e.("g2", 6, "04", []),
      e.("o1", 1, "01", env: F.other_env())
    ])

    F.user_props(fx, [
      {1, "tier", ~s("gold"), "string", 1},
      {5, "tier", ~s("silver"), "string", 1}
    ])

    F.merge(fx, 5, 6)
    fx
  end

  defp run(fx, over, opts) do
    ast =
      Map.merge(
        %{
          "kind" => "retention",
          "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-03", "timezone" => "UTC"},
          "interval" => "day",
          "series" => [%{"event" => "r_s"}],
          "retention" => %{"periods" => 5}
        },
        over
      )

    ast
    |> Insights.run(
      [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now] ++ opts
    )
    |> parity(ast)
  end

  defp run!(fx, over, opts \\ []) do
    {:ok, r} = run(fx, over, opts)
    r
  end

  defp tri(cohorts), do: for(c <- cohorts, do: Enum.map(c.data, & &1.users))

  test "plain triangle and the average row", fx do
    r = run!(fx, %{})
    assert tri(r.cohorts) == [[3, 1, 1, 1, 0], [1, 0, 0, 1, 0], [1, 0, 0, 0, 0]]
    assert r.cumulative == false and r.brackets == nil and r.breakdowns == nil

    avg = r.average.data
    assert Enum.map(avg, & &1.users) == [5, 1, 1, 2, 0]
    assert Enum.map(avg, & &1.weighted_pct) == [100.0, 20.0, 20.0, 40.0, 0.0]
    # mean of the cohorts' percentages: (33.33 + 0 + 0) / 3, (33.33 + 100 + 0) / 3
    assert Enum.map(avg, & &1.pct) == [100.0, 11.11, 11.11, 44.44, 0.0]
  end

  test "cumulative: a return in period k or later counts for k", fx do
    r = run!(fx, %{"retention" => %{"periods" => 5, "cumulative" => true}})
    assert tri(r.cohorts) == [[3, 3, 2, 2, 1], [1, 1, 1, 1, 0], [1, 0, 0, 0, 0]]
    assert r.cumulative == true
  end

  test "brackets: columns over several periods", fx do
    r = run!(fx, %{"retention" => %{"brackets" => [1, 3]}})
    assert r.periods == 3 and r.brackets == [1, 3]
    assert tri(r.cohorts) == [[3, 1, 2], [1, 0, 1], [1, 0, 0]]
    assert Enum.map(hd(r.cohorts).data, &{&1.from, &1.to}) == [{0, 0}, {1, 1}, {2, 4}]

    r = run!(fx, %{"retention" => %{"brackets" => [1, 3], "cumulative" => true}})
    assert tri(r.cohorts) == [[3, 3, 2], [1, 1, 1], [1, 0, 0]]
  end

  test "brackets: a bracket holding now is incomplete; periods past now are not read", fx do
    r = run!(fx, %{"retention" => %{"brackets" => [1, 3]}}, now: ~U[2026-03-05 12:00:00Z])

    assert Enum.map(r.cohorts, fn c -> Enum.map(c.data, & &1.incomplete) end) == [
             [false, false, true],
             [false, false, true],
             [false, false, true]
           ]

    # u6's 03-04 and u3's 03-05 10:00 are before now and read; u1's 03-06 is not (it counted for nothing)
    assert tri(r.cohorts) == [[3, 1, 2], [1, 0, 1], [1, 0, 0]]
  end

  describe "breakdown" do
    test "by the first start event's value; per value cohorts and averages", fx do
      r = run!(fx, %{"breakdown" => %{"scope" => "event", "prop" => "plan"}})
      by = Map.new(r.breakdowns, &{&1.breakdown, tri(&1.cohorts)})

      assert by == %{
               "pro" => [[1, 0, 1, 0, 0], [1, 0, 0, 1, 0], [0, 0, 0, 0, 0]],
               "free" => [[1, 1, 0, 0, 0], [0, 0, 0, 0, 0], [1, 0, 0, 0, 0]],
               "$none" => [[1, 0, 0, 1, 0], [0, 0, 0, 0, 0], [0, 0, 0, 0, 0]]
             }

      assert Enum.map(r.breakdowns, & &1.breakdown) == ["free", "pro", "$none"]
      assert length(r.cohorts) == 9 and Enum.all?(r.cohorts, &(&1.breakdown != nil))
      # the overall average equals the unbroken-down one's weighted users
      assert Enum.map(r.average.data, & &1.users) == [5, 1, 1, 2, 0]
    end

    test "the top values by users, the rest in $other", fx do
      r =
        run!(fx, %{"breakdown" => %{"scope" => "event", "prop" => "plan", "limit" => 1}})

      # $none is the value most users have (u1, u2 and u6 have a start without plan)
      assert Enum.map(r.breakdowns, & &1.breakdown) == ["$none", "$other"]
      sizes = Map.new(r.breakdowns, &{&1.breakdown, Enum.map(&1.cohorts, fn c -> c.size end)})
      assert sizes == %{"$none" => [1, 0, 0], "$other" => [2, 1, 1]}
    end

    test "by user property; merged users share it; other envs never leak", fx do
      r = run!(fx, %{"breakdown" => %{"scope" => "user", "prop" => "tier"}})
      by = Map.new(r.breakdowns, &{&1.breakdown, tri(&1.cohorts)})
      assert by["gold"] == [[1, 0, 1, 0, 0], [0, 0, 0, 0, 0], [0, 0, 0, 0, 0]]
      assert by["silver"] == [[1, 0, 0, 1, 0], [0, 0, 0, 0, 0], [0, 0, 0, 0, 0]]
      assert by["$none"] == [[1, 1, 0, 0, 0], [1, 0, 0, 1, 0], [1, 0, 0, 0, 0]]

      {:ok, other} =
        run(fx, %{"breakdown" => %{"scope" => "user", "prop" => "tier"}}, env_id: F.other_env())

      assert Enum.map(other.breakdowns, & &1.breakdown) == ["$none"]
    end
  end
end
