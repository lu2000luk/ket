defmodule Ket.Insights.TrendsMoreTest do
  # Trends maths and display options beyond 02 §10.2 (count per actor, first time, p75, cumulative, smoothing,
  # compare_to, DAU/MAU) and automatic sampling, on real ClickHouse with hand-computed expectations.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @now ~U[2026-04-10 12:00:00Z]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    buy = fn id, u, ts, opts -> {id, u, "buy", "2026-" <> ts, opts} end

    F.events(fx, [
      # buy: per day and user, 03-01 u1 x2 (10, 20) u2 x1 (30); 03-02 u1 x1 (5) u3 x3 (-, 1, 1); 03-03 u4 (2)
      buy.("b1", 1, "03-01 10:00:00", props: %{amount: 10}),
      buy.("b2", 1, "03-01 11:00:00", props: %{amount: 20}),
      buy.("b3", 2, "03-01 12:00:00", props: %{amount: 30}),
      buy.("b4", 1, "03-02 10:00:00", props: %{amount: 5}),
      buy.("b5", 3, "03-02 09:00:00", []),
      buy.("b6", 3, "03-02 10:00:00", props: %{amount: 1}),
      buy.("b7", 3, "03-02 11:00:00", props: %{amount: 1}),
      buy.("b8", 4, "02-20 10:00:00", props: %{amount: 7}),
      buy.("b9", 4, "03-03 10:00:00", props: %{amount: 2}),
      buy.("bb", 9, "03-01 10:00:00", props: %{amount: 100}, bot: 1),
      buy.("bo", 1, "03-01 10:00:00", props: %{amount: 100}, env: F.other_env()),
      # first time: u11 before the range; u12 first on 03-01 (pro); u13 on 03-03 (free); u15 (merged into
      # u16) before the range, so u16's 03-02 is not a first time
      {"f1", 11, "ft", "2026-02-20 10:00:00", []},
      {"f2", 11, "ft", "2026-03-02 10:00:00", []},
      {"f3", 12, "ft", "2026-03-01 10:00:00", props: %{plan: "pro"}},
      {"f4", 12, "ft", "2026-03-01 11:00:00", props: %{plan: "free"}},
      {"f5", 12, "ft", "2026-03-03 10:00:00", []},
      {"f6", 13, "ft", "2026-03-03 10:00:00", props: %{plan: "free"}},
      {"f7", 15, "ft", "2026-02-25 10:00:00", []},
      {"f8", 16, "ft", "2026-03-02 10:00:00", []},
      {"f9", 17, "ft", "2026-03-02 10:00:00", env: F.other_env()},
      # compare_to -1M: two in the shifted range, one in the current
      {"c1", 21, "cmp", "2026-02-02 10:00:00", []},
      {"c2", 22, "cmp", "2026-02-02 11:00:00", []},
      {"c3", 21, "cmp", "2026-03-02 10:00:00", []}
    ])

    F.merge(fx, 15, 16)
    fx
  end

  defp run(fx, over, opts \\ []) do
    ast =
      Map.merge(
        %{
          "kind" => "trends",
          "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-03", "timezone" => "UTC"},
          "interval" => "day",
          "series" => [%{"event" => "buy"}]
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

  defp values(%{data: data}), do: Enum.map(data, & &1.value)
  defp values(r, i), do: r.series |> Enum.at(i) |> values()

  defp math(m, prop \\ nil), do: %{"series" => [%{"event" => "buy", "math" => m, "prop" => prop}]}

  describe "count per actor" do
    test "per bucket, each user's event count, then avg / min / max / median / p90", fx do
      assert values(run!(fx, math("per_user_avg")), 0) == [1.5, 2.0, 1.0]
      assert values(run!(fx, math("per_user_min")), 0) == [1.0, 1.0, 1.0]
      assert values(run!(fx, math("per_user_max")), 0) == [2.0, 3.0, 1.0]
      assert values(run!(fx, math("per_user_median")), 0) == [1.5, 2.0, 1.0]
      # [1, 2]: 1 + 0.9 = 1.9; [1, 3]: 1 + 0.9 * 2 = 2.8
      [a, b, c] = values(run!(fx, math("per_user_p90")), 0)
      assert_in_delta a, 1.9, 1.0e-9
      assert_in_delta b, 2.8, 1.0e-9
      assert c == 1.0
    end

    test "with prop: each user's sum of the property (missing as 0)", fx do
      # 03-01 u1 30, u2 30; 03-02 u1 5, u3 2; 03-03 u4 2
      assert values(run!(fx, math("per_user_avg", "amount")), 0) == [30.0, 3.5, 2.0]
      assert values(run!(fx, math("per_user_min", "amount")), 0) == [30.0, 2.0, 2.0]
    end

    test "empty buckets are nil, like other non-counting maths", fx do
      r = run!(fx, %{"series" => [%{"event" => "cmp", "math" => "per_user_max"}]})
      assert values(r, 0) == [nil, 1.0, nil]
      assert hd(r.series).total == nil
    end
  end

  test "p75 of a numeric property", fx do
    # 03-01: 10 20 30 -> 25; 03-02: 5 1 1 -> 3 (u3's missing amount is not a value); 03-03: 2
    assert values(run!(fx, math("p75", "amount")), 0) == [25.0, 3.0, 2.0]
  end

  describe "first time" do
    test "users whose first-ever matching event is in the bucket; merged history counts", fx do
      r = run!(fx, %{"series" => [%{"event" => "ft", "math" => "first_time"}]})
      assert values(r, 0) == [1, 0, 1]
      assert hd(r.series).total == nil

      {:ok, other} =
        run(fx, %{"series" => [%{"event" => "ft", "math" => "first_time"}]},
          env_id: F.other_env()
        )

      assert values(other, 0) == [0, 1, 0]
    end

    test "breakdown by the value of the first event; series filters apply", fx do
      r =
        run!(fx, %{
          "series" => [%{"event" => "ft", "math" => "first_time"}],
          "breakdown" => %{"scope" => "event", "prop" => "plan"}
        })

      # only users first seen in the range have a value: no $none
      assert Enum.map(r.series, &{&1.breakdown, values(&1)}) |> Enum.sort() == [
               {"free", [0, 0, 1]},
               {"pro", [1, 0, 0]}
             ]

      # only free events: u12's first free is 03-01, u13's 03-03
      free = [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => "free"}]
      q = %{"series" => [%{"event" => "ft", "math" => "first_time", "filters" => free}]}
      assert values(run!(fx, q), 0) == [1, 0, 1]
    end
  end

  describe "display" do
    test "cumulative running totals; for unique users the distinct users so far", fx do
      assert values(run!(fx, %{"trends" => %{"display" => "cumulative"}}), 0) == [3, 7, 8]

      # first active day: u1 u2 03-01, u3 03-02, u4 03-03
      for m <- ~w(unique_users dau) do
        r = run!(fx, Map.merge(math(m), %{"trends" => %{"display" => "cumulative"}}))
        assert values(r, 0) == [2, 3, 4]
        assert r.meta.plans == [:raw]
      end

      first = %{"series" => [%{"event" => "ft", "math" => "first_time"}]}

      assert values(run!(fx, Map.put(first, "trends", %{"display" => "cumulative"})), 0) == [
               1,
               1,
               2
             ]

      assert {:error, %Ket.Error{message: m}} =
               run(
                 fx,
                 Map.merge(math("avg", "amount"), %{"trends" => %{"display" => "cumulative"}})
               )

      assert m =~ "cumulative display takes math"
    end

    test "smoothing: trailing moving average over k buckets", fx do
      # raw 3 4 1
      assert values(run!(fx, %{"trends" => %{"smoothing" => 2}}), 0) == [3.0, 3.5, 2.5]
      assert values(run!(fx, %{"trends" => %{"smoothing" => 3}}), 0) == [3.0, 3.5, 8 / 3]
      r = run!(fx, %{"trends" => %{"smoothing" => 2}})
      assert hd(r.series).total == 8
    end

    test "DAU/MAU stickiness ratio is a formula over dau and mau", fx do
      r =
        run!(fx, %{
          "series" => [%{"event" => "buy", "math" => "dau"}, %{"event" => "buy", "math" => "mau"}],
          "formula" => "A / B"
        })

      # dau 2 2 1; mau (trailing 30 days, u4 on 02-20) 3 4 4
      assert values(hd(r.formula)) == [2 / 3, 0.5, 0.25]
    end
  end

  test "compare_to: the range shifted back by a relative amount", fx do
    r = run!(fx, %{"series" => [%{"event" => "cmp"}], "compare_to" => "-1M"})
    assert values(r, 0) == [0, 1, 0]
    [prev] = r.compare
    assert values(prev) == [0, 2, 0]
    assert Enum.map(prev.data, & &1.bucket) == ~w(2026-02-01T00:00:00+00:00
             2026-02-02T00:00:00+00:00 2026-02-03T00:00:00+00:00)

    assert values(
             hd(run!(fx, %{"series" => [%{"event" => "cmp"}], "compare_to" => "-1y"}).compare)
           ) ==
             [0, 0, 0]

    assert {:error, %Ket.Error{}} = run(fx, %{"compare_to" => "2026-01-01"})
    assert {:error, %Ket.Error{}} = run(fx, %{"compare_to" => "-0d"})
  end

  describe "automatic sampling (02 §10.4)" do
    @filtered %{
      "series" => [
        %{
          "event" => "buy",
          "filters" => [%{"scope" => "event", "prop" => "amount", "op" => "is_set"}]
        }
      ]
    }

    test "above the threshold a raw query reads SAMPLE 0.1 and says so", fx do
      # buy in the range: 8 non-bot rows in event_hourly (filters are not applied to the estimate)
      r = run!(fx, @filtered, auto_sample: true, limits: %{sampling_threshold: 7})
      assert {r.meta.sampled, r.meta.auto_sampled} == {0.1, true}

      r = run!(fx, @filtered, auto_sample: true, limits: %{sampling_threshold: 8})
      assert {r.meta.sampled, r.meta.auto_sampled} == {nil, false}
    end

    test "opted out, off by default, explicit sampling and rollup-served queries are left alone",
         fx do
      low = [auto_sample: true, limits: %{sampling_threshold: 1}]

      r = run!(fx, Map.put(@filtered, "auto_sampling", false), low)
      assert {r.meta.sampled, r.meta.auto_sampled} == {nil, false}

      r = run!(fx, @filtered, limits: %{sampling_threshold: 1})
      assert {r.meta.sampled, r.meta.auto_sampled} == {nil, false}

      r = run!(fx, Map.put(@filtered, "sampling", 0.5), low)
      assert {r.meta.sampled, r.meta.auto_sampled} == {0.5, false}

      # total with no filters is served by event_hourly
      r = run!(fx, %{}, low)
      assert r.meta.plans == [:rollup] and r.meta.auto_sampled == false
      assert values(r, 0) == [3, 4, 1]

      # a math that cannot be sampled
      r = run!(fx, math("dau"), low)
      assert r.meta.auto_sampled == false
    end
  end
end
