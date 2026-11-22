defmodule Ket.Experiments.StatsTest do
  # The experiment-level layer of the stats engine (05 §8.4) over GB (golden-tested separately): the result shape,
  # fixed-horizon vs sequential, Holm across arms, BH across secondaries, guardrail harm, Bayesian outcomes, CUPED
  # skipping, settings, power input checks.
  use ExUnit.Case, async: true

  alias Ket.Experiments.Stats

  defp binom(v, n, k), do: %{variant: v, n: n, sum_y: k * 1.0, sum_y2: k * 1.0}

  defp input(metrics, variants \\ [{"off", 10_000}, {"on", 10_000}]) do
    %{
      control: "off",
      variants: for({v, n} <- variants, do: %{variant: v, n: n}),
      weights: Map.new(variants, fn {v, _} -> {v, 1 / length(variants)} end),
      multi_exposed: 7,
      metrics: metrics
    }
  end

  defp conv(role, rows, extra \\ %{}),
    do: Map.merge(%{metric: "met_#{role}", role: role, type: "binomial", variants: rows}, extra)

  defp variant(res, i, v), do: Enum.find(Enum.at(res.metrics, i).variants, &(&1.variant == v))

  test "shape: SRM, units, control first, fixed and sequential intervals" do
    res =
      Stats.analyze(
        input([conv("primary", [binom("on", 10_000, 600), binom("off", 10_000, 500)])])
      )

    assert %{engine: "frequentist", sequential: true, control: "off", multi_exposed: 7} = res
    assert res.srm.ok and res.srm.p == 1.0 and res.srm.units == %{"off" => 10_000, "on" => 10_000}
    assert res.trustworthy
    [m] = res.metrics
    assert %{role: "primary", exploratory: false, cuped: false} = m
    assert [%{variant: "off", n: 10_000, mean: 0.05}, on] = m.variants
    assert_in_delta on.effect, 0.2, 1.0e-12
    assert on.lift == on.effect
    [lo, hi] = on.ci
    [slo, shi] = on.cs
    # the confidence sequence is wider than the fixed-horizon interval
    assert slo < lo and shi > hi
    assert on.p < 0.05 and on.p_sequential > on.p
    assert on.p_adjusted == on.p_sequential
    assert on.significant == on.p_sequential < 0.05
  end

  test "without sequential the fixed test decides" do
    res =
      Stats.analyze(
        input([conv("primary", [binom("off", 10_000, 500), binom("on", 10_000, 600)])]),
        %{sequential: false}
      )

    on = variant(res, 0, "on")
    refute Map.has_key?(on, :cs)
    assert on.p < 0.05 and on.significant and on.outcome == "win"
  end

  test "a decrease metric that went down wins; one that went up loses" do
    m = fn k ->
      conv("primary", [binom("off", 10_000, 500), binom("on", 10_000, k)], %{
        direction: "decrease"
      })
    end

    a = %{sequential: false}
    assert variant(Stats.analyze(input([m.(420)]), a), 0, "on").outcome == "win"
    assert variant(Stats.analyze(input([m.(590)]), a), 0, "on").outcome == "loss"
  end

  test "Holm across arms of the primary, BH across secondaries (exploratory)" do
    arms = [{"off", 10_000}, {"a", 10_000}, {"b", 10_000}]
    rows = [binom("off", 10_000, 500), binom("a", 10_000, 560), binom("b", 10_000, 505)]

    res =
      Stats.analyze(
        input(
          [
            conv("primary", rows),
            conv("secondary", rows, %{metric: "s1"}),
            conv("secondary", rows, %{metric: "s2"})
          ],
          arms
        ),
        %{sequential: false}
      )

    [pa, pb] = for v <- ["a", "b"], do: variant(res, 0, v).p

    assert [variant(res, 0, "a").p_adjusted, variant(res, 0, "b").p_adjusted] ==
             Stats.holm([pa, pb])

    sec = for i <- [1, 2], v <- ["a", "b"], do: variant(res, i, v).p
    assert for(i <- [1, 2], v <- ["a", "b"], do: variant(res, i, v).p_adjusted) == Stats.bh(sec)
    assert Enum.at(res.metrics, 1).exploratory

    res =
      Stats.analyze(input([conv("primary", rows)], arms), %{sequential: false, correction: "none"})

    assert variant(res, 0, "b").p_adjusted == variant(res, 0, "b").p
  end

  test "Holm and BH on known values" do
    assert Enum.map(Stats.holm([0.01, 0.04, 0.03]), &Float.round(&1, 12)) == [0.03, 0.06, 0.06]
    assert Enum.map(Stats.bh([0.01, 0.04, 0.03]), &Float.round(&1, 12)) == [0.03, 0.04, 0.04]
    assert Stats.holm([]) == [] and Stats.bh([]) == []
  end

  test "guardrail harm: fixed one-sided and sequential, both directions" do
    harmed = [binom("off", 20_000, 2000), binom("on", 20_000, 1700)]
    fine = [binom("off", 20_000, 2000), binom("on", 20_000, 2010)]

    for seq <- [true, false] do
      res =
        Stats.analyze(
          input(
            [
              conv("primary", fine),
              conv("guardrail", harmed, %{metric: "g1"}),
              conv("guardrail", fine, %{metric: "g2"})
            ],
            [
              {"off", 20_000},
              {"on", 20_000}
            ]
          ),
          %{sequential: seq}
        )

      assert variant(res, 1, "on").harm.breached
      refute variant(res, 2, "on").harm.breached
      assert [%{metric: "g1", variant: "on"}] = res.guardrails.breached

      if seq,
        do: assert(variant(res, 1, "on").harm.bound < 0),
        else: assert(variant(res, 1, "on").harm.p < 0.05)
    end

    # a decrease guardrail is harmed by going up
    up = [binom("off", 20_000, 1700), binom("on", 20_000, 2000)]

    res =
      Stats.analyze(
        input([conv("guardrail", up, %{direction: "decrease"})], [{"off", 20_000}, {"on", 20_000}])
      )

    assert variant(res, 0, "on").harm.breached
  end

  test "guardrail the harm test cannot compute while moving toward harm is untested, not passed" do
    # crashes: none in control, many in treatment (zero baseline: no relative lift, no variance)
    crashes = [binom("off", 20_000, 0), binom("on", 20_000, 400)]
    calm = [binom("off", 20_000, 0), binom("on", 20_000, 0)]

    res =
      Stats.analyze(
        input(
          [
            conv("guardrail", crashes, %{metric: "g1", key: "crash", direction: "decrease"}),
            conv("guardrail", calm, %{metric: "g2", direction: "decrease"})
          ],
          [{"off", 20_000}, {"on", 20_000}]
        )
      )

    assert res.guardrails.breached == []
    assert [%{metric: "g1", key: "crash", variant: "on", error: err}] = res.guardrails.untested
    assert is_binary(err)

    assert [%{level: "warning", metric: "g1"}] =
             Enum.filter(res.banners, &(&1.code == "guardrail_untested"))
  end

  test "Bayesian: chance to win, risk, credible interval, outcome; inverse for decrease metrics" do
    rows = [binom("off", 10_000, 500), binom("on", 10_000, 600)]
    res = Stats.analyze(input([conv("primary", rows)]), %{engine: "bayesian"})
    on = variant(res, 0, "on")
    assert on.chance_to_win > 0.99 and on.outcome == "win" and on.significant
    assert on.risk < on.risk_control
    assert [lo, hi] = on.ci
    assert lo < on.effect and on.effect < hi
    refute Map.has_key?(on, :p)

    res =
      Stats.analyze(input([conv("primary", rows, %{direction: "decrease"})]), %{
        engine: "bayesian"
      })

    assert variant(res, 0, "on").chance_to_win < 0.01 and variant(res, 0, "on").outcome == "loss"

    # flat prior: the posterior mean is the observed lift
    flat = Stats.analyze(input([conv("primary", rows)]), %{engine: "bayesian", prior_sd: nil})
    assert_in_delta variant(flat, 0, "on").effect, 0.2, 1.0e-12
    assert variant(res, 0, "on").effect < 0.2
  end

  test "CUPED: applied with covariate data, skipped below 100 pre-period units with x > 0" do
    v = fn name, n, sy, sx, sxy, xp ->
      %{
        variant: name,
        n: n,
        sum_y: sy,
        sum_y2: sy * 3,
        sum_x: sx,
        sum_x2: sx * 3,
        sum_xy: sxy,
        x_pos: xp
      }
    end

    rows = [
      v.("off", 1000, 1000.0, 900.0, 2500.0, 400),
      v.("on", 1000, 1100.0, 910.0, 2700.0, 410)
    ]

    m = %{metric: "m", role: "primary", type: "mean", variants: rows}
    res = Stats.analyze(input([m], [{"off", 1000}, {"on", 1000}]))
    assert hd(res.metrics).cuped
    on = variant(res, 0, "on")
    assert is_float(on.mean_cuped) and is_float(on.theta)
    assert is_float(variant(res, 0, "off").mean_cuped)

    few = Enum.map(rows, &%{&1 | x_pos: 40})
    res = Stats.analyze(input([%{m | variants: few}], [{"off", 1000}, {"on", 1000}]))
    refute hd(res.metrics).cuped
    refute Map.has_key?(variant(res, 0, "on"), :mean_cuped)

    res = Stats.analyze(input([m], [{"off", 1000}, {"on", 1000}]), %{cuped: false})
    refute hd(res.metrics).cuped
  end

  test "SRM: a skewed split is flagged untrustworthy" do
    res =
      Stats.analyze(
        input([conv("primary", [binom("off", 10_000, 500), binom("on", 9_000, 450)])], [
          {"off", 10_000},
          {"on", 9_000}
        ])
      )

    refute res.srm.ok
    refute res.trustworthy
  end

  test "missing variant rows count as empty arms; errors are reported, not raised" do
    res = Stats.analyze(input([conv("primary", [binom("off", 10_000, 500)])]))
    on = variant(res, 0, "on")
    assert on.n == 0 and on.error == "ZERO_NEGATIVE_VARIANCE"
    assert on.outcome == "inconclusive"
  end

  test "settings: defaults, string keys, explicit null prior, unknown keys dropped" do
    s = Stats.settings(nil)

    assert %{engine: "frequentist", sequential: true, cuped: true, prior_sd: 0.3, n_star: 5000} =
             s

    s = Stats.settings(%{"engine" => "bayesian", "prior_sd" => nil, "nonsense_key_xyz" => 1})
    assert s.engine == "bayesian" and s.prior_sd == nil
    refute Map.has_key?(s, :nonsense_key_xyz)
  end

  test "power: input checks and the sample size / MDE round trip" do
    assert {:error, _} = Stats.power(%{mean: 0, sd: 1, mde: 0.1})
    assert {:error, _} = Stats.power(%{mean: 1, sd: 0, mde: 0.1})
    assert {:error, _} = Stats.power(%{mean: 1, sd: 1, alpha: 1.5})
    assert {:ok, r} = Stats.power(%{mean: 0.05, sd: :math.sqrt(0.05 * 0.95), mde: 0.1})

    assert {:ok, back} =
             Stats.power(%{
               mean: 0.05,
               sd: :math.sqrt(0.05 * 0.95),
               mde: 0.1,
               n_per_arm: r.n_per_arm
             })

    assert_in_delta back.mde_given, 0.1, 1.0e-9
    assert_in_delta back.power_given, 0.8, 1.0e-3
    assert r.n_total == 2 * r.n_per_arm
  end
end
