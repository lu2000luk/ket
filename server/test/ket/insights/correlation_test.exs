defmodule Ket.Insights.CorrelationTest do
  # Funnel correlation on real ClickHouse against a reference: the expected odds ratios and p-values are
  # computed here from the fixture's contingency tables, in plain Elixir.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @now ~U[2026-04-10 12:00:00Z]

  # funnel c_a -> c_b, 1 day window. Converters: 101 102 103 104 and the merged 111 + 112 (S = 5);
  # dropped off: 105..110 (F = 6).
  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    a = fn u, plan -> {"a#{u}", u, "c_a", "2026-03-02 10:00:00", props: %{plan: plan}} end
    b = fn u -> {"b#{u}", u, "c_b", "2026-03-02 11:00:00", []} end
    ev = fn u, e, ts -> {"#{e}#{u}#{ts}", u, e, "2026-03-#{ts}", []} end

    F.events(
      fx,
      # merged: anonymous 111 starts, identified 112 converts
      [a.(101, "pro"), a.(102, "pro"), a.(103, "pro"), a.(104, "free"), a.(105, "pro")] ++
        for(u <- 106..110, do: a.(u, "free")) ++
        [b.(101), b.(102), b.(103), b.(104)] ++
        [a.(111, "pro"), ev.(111, "only_conv", "02 10:30:00"), b.(112)] ++
        for(u <- [101, 102, 103], do: ev.(u, "only_conv", "02 10:30:00")) ++
        for(u <- 105..108, do: ev.(u, "only_drop", "02 10:30:00")) ++
        for(u <- [101, 102, 105, 106, 107], do: ev.(u, "neutral", "02 10:30:00")) ++
        for(u <- 101..104, do: ev.(u, "noisy", "02 10:30:00")) ++
        [
          ev.(105, "rare", "02 10:30:00"),
          # outside the user's span: after converting, after the window
          ev.(104, "only_drop", "02 12:00:00"),
          ev.(108, "only_conv", "04 10:00:00"),
          # another env, same names
          {"o1", 101, "c_a", "2026-03-02 10:00:00", env: F.other_env()},
          {"o2", 101, "c_b", "2026-03-02 11:00:00", env: F.other_env()},
          {"o3", 101, "only_drop", "2026-03-02 10:30:00", env: F.other_env()},
          {"o4", 120, "c_a", "2026-03-02 10:00:00", env: F.other_env()}
        ]
    )

    F.user_props(fx, [
      {101, "country", ~s("IT"), "string", 1},
      {102, "country", ~s("IT"), "string", 1},
      {111, "country", ~s("IT"), "string", 1},
      {105, "country", ~s("DE"), "string", 1},
      {106, "country", ~s("DE"), "string", 1}
    ])

    F.merge(fx, 111, 112)
    fx
  end

  defp run(fx, corr, opts \\ []) do
    ast = %{
      "kind" => "funnel_correlation",
      "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-07", "timezone" => "UTC"},
      "series" => [%{"event" => "c_a"}, %{"event" => "c_b"}],
      "funnel" => %{"window" => %{"value" => 1, "unit" => "day"}},
      "correlation" => Map.merge(%{"min_users" => 1}, corr)
    }

    opts = [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now] ++ opts
    ast |> Insights.run(opts) |> parity(ast)
  end

  # reference: odds ratio with a prior count of 1 per cell, two-sided p of the log odds (normal approx.)
  defp ref(s, f, cs \\ 5, fs \\ 6) do
    odds = (s + 1) / (cs - s + 1) / ((f + 1) / (fs - f + 1))
    se = :math.sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1))
    {odds, :math.erfc(abs(:math.log(odds)) / se / :math.sqrt(2))}
  end

  defp check(result, s, f) do
    {odds, p} = ref(s, f)
    assert {result.converted, result.dropped} == {s, f}
    assert_in_delta result.odds_ratio, odds, 1.0e-9
    assert_in_delta result.p_value, p, 1.0e-9
  end

  defp by(results, key), do: Map.new(results, &{Map.fetch!(&1, key), &1})

  test "events: converter-only, drop-off-only and neutral events match the reference", fx do
    {:ok, r} = run(fx, %{})

    assert {r.kind, r.correlation_type, r.converted, r.dropped} ==
             {"funnel_correlation", "events", 5, 6}

    res = by(r.results, :event)

    # step events never appear; spans: 104's only_drop is after converting, 108's only_conv after the window
    assert res |> Map.keys() |> Enum.sort() == ~w(neutral noisy only_conv only_drop rare)
    check(res["only_conv"], 4, 0)
    check(res["only_drop"], 0, 4)
    check(res["neutral"], 2, 3)
    check(res["noisy"], 4, 0)
    check(res["rare"], 0, 1)
    assert res["only_conv"].correlation == "success" and res["only_drop"].correlation == "failure"

    # ordered by |log odds|
    logs = Enum.map(r.results, &abs(:math.log(&1.odds_ratio)))
    assert logs == Enum.sort(logs, :desc)
  end

  test "exclude_events, min_users and limit", fx do
    {:ok, r} = run(fx, %{"exclude_events" => ["noisy"], "min_users" => 2})
    assert r.results |> Enum.map(& &1.event) |> Enum.sort() == ~w(neutral only_conv only_drop)

    {:ok, r} = run(fx, %{"limit" => 1, "exclude_events" => ["noisy"]})
    # only_conv (17.5) and only_drop (0.1): |ln| 2.86 vs 2.30
    assert [%{event: "only_conv"}] = r.results
  end

  test "property values: event and user scope", fx do
    props = [%{"scope" => "event", "prop" => "plan"}, %{"scope" => "user", "prop" => "country"}]
    {:ok, r} = run(fx, %{"type" => "properties", "props" => props})

    res = Map.new(r.results, &{{&1.scope, &1.prop, &1.value}, &1})
    assert map_size(res) == 4
    check(res[{"event", "plan", "pro"}], 4, 1)
    check(res[{"event", "plan", "free"}], 1, 5)
    # 111's country belongs to the merged user 112
    check(res[{"user", "country", "IT"}], 3, 0)
    check(res[{"user", "country", "DE"}], 0, 2)
  end

  test "env isolation and an empty funnel", fx do
    {:ok, r} = run(fx, %{}, env_id: F.other_env())
    assert {r.converted, r.dropped} == {1, 1}
    assert [%{event: "only_drop"} = o] = r.results
    assert {o.converted, o.dropped} == {1, 0}

    {:ok, r} = run(fx, %{}, env_id: "00000000-0000-0000-0000-0000000000e9")
    assert {r.converted, r.dropped, r.results} == {0, 0, []}
  end

  describe "cutoffs, exclusions, target step, top properties, breakdown, sampling" do
    test "max_p_value drops results above the cutoff", fx do
      {:ok, all} = run(fx, %{})
      {:ok, r} = run(fx, %{"max_p_value" => 0.05})
      kept = for x <- all.results, elem(ref(x.converted, x.dropped), 1) <= 0.05, do: x.event
      assert kept != [] and length(kept) < length(all.results)
      assert Enum.map(r.results, & &1.event) == kept
      assert {r.converted, r.dropped} == {5, 6}
    end

    test "exclude drops single values and whole properties", fx do
      props = [%{"scope" => "event", "prop" => "plan"}, %{"scope" => "user", "prop" => "country"}]

      {:ok, r} =
        run(fx, %{
          "type" => "properties",
          "props" => props,
          "exclude" => [
            %{"scope" => "event", "prop" => "plan", "value" => "free"},
            %{"scope" => "user", "prop" => "country"}
          ]
        })

      assert Enum.map(r.results, &{&1.prop, &1.value}) == [{"plan", "pro"}]
      check(hd(r.results), 4, 1)
    end

    test "target_step: reaching an intermediate step counts as converting", fx do
      ast = fn corr ->
        %{
          "kind" => "funnel_correlation",
          "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-07", "timezone" => "UTC"},
          "series" => [%{"event" => "c_a"}, %{"event" => "c_b"}, %{"event" => "never"}],
          "funnel" => %{"window" => %{"value" => 1, "unit" => "day"}},
          "correlation" => Map.merge(%{"min_users" => 1}, corr)
        }
      end

      opts = [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now]
      {:ok, r} = Insights.run(ast.(%{}), opts)
      assert {r.converted, r.dropped, r.target_step} == {0, 11, 2}

      {:ok, r} = Insights.run(ast.(%{"target_step" => 1}), opts)
      assert {r.converted, r.dropped, r.target_step} == {5, 6, 1}
      check(Map.new(r.results, &{&1.event, &1})["only_conv"], 4, 0)
    end

    test "user_properties: every user property, over the most common keys", fx do
      {:ok, r} = run(fx, %{"type" => "user_properties"})
      assert r.correlation_type == "user_properties"
      res = Map.new(r.results, &{{&1.scope, &1.prop, &1.value}, &1})
      assert map_size(res) == 2
      check(res[{"user", "country", "IT"}], 3, 0)
      check(res[{"user", "country", "DE"}], 0, 2)

      {:ok, r} =
        run(fx, %{
          "type" => "user_properties",
          "exclude" => [%{"scope" => "user", "prop" => "country", "value" => "DE"}]
        })

      assert Enum.map(r.results, & &1.value) == ["IT"]
    end

    test "breakdown: one correlation per value, with its own totals", fx do
      {:ok, r} = run(fx, %{}, [])
      assert r.breakdowns == nil

      ast = %{
        "kind" => "funnel_correlation",
        "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-07", "timezone" => "UTC"},
        "series" => [%{"event" => "c_a"}, %{"event" => "c_b"}],
        "funnel" => %{"window" => %{"value" => 1, "unit" => "day"}},
        "breakdown" => %{"scope" => "event", "prop" => "plan"},
        "correlation" => %{"min_users" => 1}
      }

      {:ok, r} =
        Insights.run(ast,
          env_id: F.env(),
          database: fx.db,
          canon_fn: fx.canon,
          conn: fx.r,
          now: @now
        )

      # pro: 101 102 103 112 converted, 105 dropped; free: 104 converted, 106..110 dropped
      assert r.breakdowns == [
               %{breakdown: "free", converted: 1, dropped: 5},
               %{breakdown: "pro", converted: 4, dropped: 1}
             ]

      assert {r.converted, r.dropped} == {5, 6}
      drop = Enum.find(r.results, &(&1.event == "only_drop" and &1.breakdown == "free"))
      {odds, p} = ref(0, 3, 1, 5)
      assert {drop.converted, drop.dropped} == {0, 3}
      assert_in_delta drop.odds_ratio, odds, 1.0e-9
      assert_in_delta drop.p_value, p, 1.0e-9
    end

    test "sampling is allowed and labeled", fx do
      ast = %{
        "kind" => "funnel_correlation",
        "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-07", "timezone" => "UTC"},
        "series" => [%{"event" => "c_a"}, %{"event" => "c_b"}],
        "sampling" => 0.5
      }

      opts = [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now]
      assert {:ok, %{meta: %{sampled: 0.5}}} = Insights.run(ast, opts)

      assert {:ok, %{meta: %{sampled: 0.1, auto_sampled: true}}} =
               Insights.run(
                 Map.delete(ast, "sampling"),
                 opts ++ [auto_sample: true, limits: %{sampling_threshold: 1}]
               )
    end
  end

  test "validation" do
    opts = [env_id: F.env(), now: @now]
    base = %{"kind" => "funnel_correlation", "date_range" => %{"from" => "-7d"}}
    steps = [%{"event" => "a"}, %{"event" => "b"}]

    for {over, msg} <- [
          {%{"correlation" => %{"type" => "properties"}}, "needs props"},
          {%{"compare" => "previous_period"}, "no compare"},
          {%{"correlation" => %{"target_step" => 2}}, "target_step must be 1..1"},
          {%{
             "correlation" => %{
               "type" => "user_properties",
               "props" => [%{"scope" => "user", "prop" => "x"}]
             }
           }, "takes no props"},
          {%{"series" => [%{"event" => "a"}]}, "at least 2 steps"}
        ] do
      ast = Map.merge(%{"series" => steps}, Map.merge(base, over))
      assert {:error, %Ket.Error{code: :invalid_input, message: m}} = Insights.run(ast, opts)
      assert m =~ msg
    end
  end
end
