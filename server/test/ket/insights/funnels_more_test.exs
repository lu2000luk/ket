defmodule Ket.Insights.FunnelsMoreTest do
  # Funnel time-to-convert histograms, conversion trends and breakdown attribution on real ClickHouse, with
  # hand-computed expectations.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @now ~U[2026-04-10 12:00:00Z]

  # steps f_a -> f_b -> f_c, `plan` on every step event:
  #   u1:  a 03-02 10:00 p1, b 10:10 x1, c 11:00 y1
  #   u2:  a 03-02 10:00 p2, b 10:30 x2
  #   u3:  a 03-03 10:00 p1, b 12:00 x1, c 13:00 y2
  #   u4:  a 03-04 10:00 p2
  #   u12: a 03-05 10:00 p1 (as anonymous u11, merged), b 10:20 x1, c 10:40 y1
  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    e = fn id, u, ev, ts, plan -> {id, u, ev, "2026-03-" <> ts, props: %{plan: plan}} end

    F.events(fx, [
      e.("a1", 1, "f_a", "02 10:00:00", "p1"),
      e.("b1", 1, "f_b", "02 10:10:00", "x1"),
      e.("c1", 1, "f_c", "02 11:00:00", "y1"),
      e.("a2", 2, "f_a", "02 10:00:00", "p2"),
      e.("b2", 2, "f_b", "02 10:30:00", "x2"),
      e.("a3", 3, "f_a", "03 10:00:00", "p1"),
      e.("b3", 3, "f_b", "03 12:00:00", "x1"),
      e.("c3", 3, "f_c", "03 13:00:00", "y2"),
      e.("a4", 4, "f_a", "04 10:00:00", "p2"),
      e.("a11", 11, "f_a", "05 10:00:00", "p1"),
      e.("b12", 12, "f_b", "05 10:20:00", "x1"),
      e.("c12", 12, "f_c", "05 10:40:00", "y1"),
      {"o1", 1, "f_a", "2026-03-02 10:00:00", env: F.other_env()},
      {"o2", 1, "f_b", "2026-03-02 10:00:01", env: F.other_env()}
    ])

    F.merge(fx, 11, 12)
    fx
  end

  defp run(fx, over, opts \\ []) do
    ast =
      Map.merge(
        %{
          "kind" => "funnel",
          "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-07", "timezone" => "UTC"},
          "interval" => "day",
          "series" => [%{"event" => "f_a"}, %{"event" => "f_b"}, %{"event" => "f_c"}]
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

  defp funnel(over),
    do: %{"funnel" => Map.merge(%{"window" => %{"value" => 1, "unit" => "day"}}, over)}

  defp by_plan(over),
    do: Map.put(funnel(over), "breakdown", %{"scope" => "event", "prop" => "plan"})

  defp counts(r),
    do: r.results |> Map.new(&{&1.breakdown, Enum.map(&1.steps, fn s -> s.count end)})

  describe "breakdown attribution" do
    test "first touch (default): the user's first first-step event", fx do
      assert counts(run!(fx, by_plan(%{}))) == %{"p1" => [3, 3, 3], "p2" => [2, 1, 0]}

      assert counts(run!(fx, by_plan(%{"breakdown_attribution" => "first_touch"}))) ==
               %{"p1" => [3, 3, 3], "p2" => [2, 1, 0]}
    end

    test "last touch: the event of the last step reached; merged users are one", fx do
      expected = %{"y1" => [2, 2, 2], "x2" => [1, 1, 0], "y2" => [1, 1, 1], "p2" => [1, 0, 0]}
      assert counts(run!(fx, by_plan(%{"breakdown_attribution" => "last_touch"}))) == expected

      unordered = %{"breakdown_attribution" => "last_touch", "order" => "unordered"}
      assert counts(run!(fx, by_plan(unordered))) == expected
    end

    test "a given step's event; $none when the attempt did not reach it", fx do
      expected = %{"x1" => [3, 3, 3], "x2" => [1, 1, 0], "$none" => [1, 0, 0]}
      step = %{"breakdown_attribution" => "step", "attribution_step" => 1}
      assert counts(run!(fx, by_plan(step))) == expected
      assert counts(run!(fx, by_plan(Map.put(step, "order", "unordered")))) == expected
      assert counts(run!(fx, by_plan(Map.put(step, "order", "strict")))) == expected
    end
  end

  describe "time to convert" do
    test "auto bins from the fastest to the slowest, from step 0 to the last", fx do
      r = run!(fx, funnel(%{"viz" => "time_to_convert"}))
      t = r.time_to_convert
      assert r.viz == "time_to_convert" and not Map.has_key?(r, :results)
      # u12 2400 s, u1 3600 s, u3 10800 s: 10 bins of 840 s from 2400
      assert {t.from_step, t.to_step, t.users} == {0, 2, 3}
      assert Enum.map(t.bins, & &1.users) == [1, 1, 0, 0, 0, 0, 0, 0, 0, 1]
      assert hd(t.bins) == %{from: 2400, to: 3240, users: 1}
      assert List.last(t.bins) == %{from: 9960, to: 10_800, users: 1}
      assert t.average == 5600.0 and t.median == 3600.0
    end

    test "bins and bin_seconds; from_step and to_step pick the span", fx do
      # to step 1: u1 600, u12 1200, u2 1800, u3 7200
      t =
        run!(fx, funnel(%{"viz" => "time_to_convert", "to_step" => 1, "bins" => 2})).time_to_convert

      assert t.bins == [%{from: 600, to: 3900, users: 3}, %{from: 3900, to: 7200, users: 1}]
      assert t.average == 2700.0 and t.median == 1500.0

      t =
        run!(fx, funnel(%{"viz" => "time_to_convert", "to_step" => 1, "bin_seconds" => 3600})).time_to_convert

      assert t.bins == [
               %{from: 0, to: 3600, users: 3},
               %{from: 3600, to: 7200, users: 0},
               %{from: 7200, to: 10_800, users: 1}
             ]

      # step 1 -> 2: u1 3000, u12 1200, u3 3600
      t =
        run!(fx, funnel(%{"viz" => "time_to_convert", "from_step" => 1, "bins" => 1})).time_to_convert

      assert t.bins == [%{from: 1200, to: 3600, users: 3}]
    end

    test "nobody converted: no bins", fx do
      q =
        Map.put(funnel(%{"viz" => "time_to_convert"}), "series", [
          %{"event" => "f_a"},
          %{"event" => "nope"}
        ])

      assert %{users: 0, bins: [], average: nil} = run!(fx, q).time_to_convert
    end
  end

  describe "conversion trends" do
    test "per bucket of the first step: entered and converted", fx do
      [t] = run!(fx, funnel(%{"viz" => "trends"})).trends
      assert t.breakdown == nil and {t.from_step, t.to_step} == {0, 2}
      assert Enum.map(t.data, & &1.entered) == [0, 2, 1, 1, 1, 0, 0]
      assert Enum.map(t.data, & &1.converted) == [0, 1, 1, 0, 1, 0, 0]
      assert Enum.map(t.data, & &1.conversion_rate) == [nil, 0.5, 1.0, 0.0, 1.0, nil, nil]
      assert hd(t.data).bucket == "2026-03-01T00:00:00+00:00"

      [t] = run!(fx, funnel(%{"viz" => "trends", "from_step" => 1})).trends
      assert Enum.map(t.data, & &1.entered) == [0, 2, 1, 0, 1, 0, 0]
    end

    test "with a breakdown, one series per value; env isolation", fx do
      r = run!(fx, by_plan(%{"viz" => "trends"}))
      ts = Map.new(r.trends, &{&1.breakdown, &1})
      assert Enum.map(ts["p1"].data, & &1.entered) == [0, 1, 1, 0, 1, 0, 0]
      assert Enum.map(ts["p2"].data, & &1.entered) == [0, 1, 0, 1, 0, 0, 0]
      assert Enum.map(ts["p2"].data, & &1.converted) == [0, 0, 0, 0, 0, 0, 0]

      [t] = run!(fx, funnel(%{"viz" => "trends"}), env_id: F.other_env()).trends
      assert Enum.map(t.data, & &1.entered) == [0, 1, 0, 0, 0, 0, 0]
    end
  end

  test "automatic sampling applies to funnels", fx do
    r = run!(fx, funnel(%{}), auto_sample: true, limits: %{sampling_threshold: 1})
    assert {r.meta.sampled, r.meta.auto_sampled} == {0.1, true}
  end

  test "validation", fx do
    for {over, msg} <- [
          {funnel(%{"from_step" => 2}), "from_step < to_step"},
          {funnel(%{"to_step" => 3}), "to_step < 3"},
          {funnel(%{"breakdown_attribution" => "step"}), "needs attribution_step"},
          {funnel(%{"attribution_step" => 1}), "needs breakdown_attribution step"},
          {by_plan(%{"viz" => "time_to_convert"}), "takes no breakdown"},
          {Map.put(funnel(%{"viz" => "trends"}), "interval", "minute"), "24 hours"}
        ] do
      assert {:error, %Ket.Error{code: :invalid_input, message: m}} = run(fx, over)
      assert m =~ msg
    end
  end
end
