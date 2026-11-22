defmodule Ket.Experiments.StatsGoldenTest do
  # 05 §8.4 golden tests: the engine against GrowthBook gbstats 0.8.0 on the committed fixtures (generated once by
  # test/fixtures/experiments/gen_gbstats.py): 200 analyses (frequentist fixed and sequential, CUPED, ratio /
  # delta method, quantiles, Bayesian with flat and proper priors, absolute and scaled differences, multi-arm, SRM,
  # edge cases), gbstats one-sided t-tests and SRM, and scipy distribution values. Holm/BH and power are checked
  # against the generator's reference implementations. Every number must match within 1e-6 (absolute, or relative
  # to the reference's magnitude above 1).
  use ExUnit.Case, async: true

  alias Ket.Experiments.Stats
  alias Ket.Experiments.Stats.{Dist, GB}

  @tol 1.0e-6
  @path Path.expand("../../fixtures/experiments/gbstats_golden.json", __DIR__)
  @external_resource @path
  @labels (for fx <- Jason.decode!(File.read!(@path))["analyses"] do
             a = fx["analysis"]
             m = fx["metric"]

             tags =
               [m["type"], a["engine"]] ++
                 if(a["sequential"], do: ["sequential"], else: []) ++
                 if(m["cuped"], do: ["cuped"], else: [])

             {fx["id"], Enum.join(tags, ", ")}
           end)

  # read once per run, not baked into every test module attribute
  defp golden do
    case :persistent_term.get({__MODULE__, :golden}, nil) do
      nil ->
        tap(
          @path |> File.read!() |> Jason.decode!(),
          &:persistent_term.put({__MODULE__, :golden}, &1)
        )

      g ->
        g
    end
  end

  @stat_keys ~w(variant n sum_y sum_y2 sum_x sum_x2 sum_xy q_n q_nstar q q_lower q_upper)

  defp variant(v), do: Map.new(Map.take(v, @stat_keys), fn {k, x} -> {String.to_atom(k), x} end)

  defp metric(m) do
    prior =
      m["prior"] &&
        %{proper: m["prior"]["proper"], mean: m["prior"]["mean"], stddev: m["prior"]["stddev"]}

    %{
      type: m["type"],
      cuped: m["cuped"] == true,
      numerator: m["main_type"],
      denominator: m["denominator_type"],
      quantile: m["quantile"],
      inverse: m["inverse"] == true,
      prior: prior || %{proper: false}
    }
  end

  defp analysis(a),
    do: %{
      engine: a["engine"],
      sequential: a["sequential"],
      n_star: a["n_star"],
      alpha: a["alpha"],
      difference_type: a["difference_type"],
      phase_days: a["phase_length_days"],
      weights: a["weights"]
    }

  defp num("inf"), do: :inf
  defp num("-inf"), do: :neg_inf
  defp num(x), do: x

  defp close?(:inf, :inf), do: true
  defp close?(:neg_inf, :neg_inf), do: true
  defp close?(a, b) when is_number(a) and is_number(b), do: abs(a - b) <= @tol * max(1.0, abs(b))
  defp close?(_, _), do: false

  defp check(id, field, got, want) do
    want = num(want)

    assert close?(got, want),
           "#{id} #{field}: got #{inspect(got)}, gbstats #{inspect(want)} (diff #{diff(got, want)})"
  end

  defp diff(a, b) when is_number(a) and is_number(b), do: abs(a - b)
  defp diff(_, _), do: "n/a"

  test "the fixture file holds 200 gbstats analyses" do
    assert length(golden()["analyses"]) == 200
  end

  for {{id, label}, i} <- Enum.with_index(@labels) do
    @i i
    test "gbstats analysis #{id} (#{label})" do
      fx = Enum.at(golden()["analyses"], @i)

      res =
        GB.analyze(
          Enum.map(fx["variants"], &variant/1),
          metric(fx["metric"]),
          analysis(fx["analysis"])
        )

      want = fx["expected"]
      check(fx["id"], "srm", res.srm, want["srm"])

      for {got, w} <- Enum.zip(res.variants, want["variants"]) do
        id = "#{fx["id"]}/#{w["variant"]}"
        assert got.variant == w["variant"]
        check(id, "mean", got.mean, w["mean"])
        check(id, "stddev", got.stddev, w["stddev"])
        assert got.users == round(w["users"])

        if Map.has_key?(w, "expected") do
          assert got.error == w["error"],
                 "#{id}: error #{inspect(got.error)} vs #{inspect(w["error"])}"

          check(id, "expected", got.expected, w["expected"])
          check(id, "ci.lo", Enum.at(got.ci, 0), Enum.at(w["ci"], 0))
          check(id, "ci.hi", Enum.at(got.ci, 1), Enum.at(w["ci"], 1))
          check(id, "uplift.mean", got.uplift.mean, w["uplift_mean"])
          check(id, "uplift.stddev", got.uplift.stddev, w["uplift_stddev"])

          if Map.has_key?(w, "p_value") do
            check(id, "p", got.p, w["p_value"])
          else
            check(id, "chance_to_win", got.chance_to_win, w["chance_to_win"])
            check(id, "risk.control", Enum.at(got.risk, 0), Enum.at(w["risk"], 0))
            check(id, "risk.treatment", Enum.at(got.risk, 1), Enum.at(w["risk"], 1))
          end
        end
      end
    end
  end

  test "one-sided t-tests match gbstats (lesser: the corrected upper bound)" do
    for fx <- golden()["one_sided"] do
      m = %{type: fx["type"]}

      [a, b] =
        for v <- [fx["control"], fx["treatment"]],
            do: GB.statistic(m, variant(Map.put(v, "variant", "x")))

      cfg = %{
        engine: "frequentist",
        sequential: false,
        alpha: fx["alpha"],
        difference_type: fx["difference_type"],
        side: fx["side"]
      }

      r = GB.compare(a, b, cfg)
      w = fx["expected"]
      check(fx["id"], "expected", r.expected, w["expected"])
      check(fx["id"], "p", r.p, w["p_value"])

      case fx["side"] do
        "greater" ->
          check(fx["id"], "ci.lo", hd(r.ci), hd(w["ci"]))
          assert List.last(r.ci) == :inf

        "lesser" ->
          assert hd(r.ci) == :neg_inf
          # gbstats 0.8.0 prints effect − width; the bound is effect + width
          check(fx["id"], "ci.hi", List.last(r.ci), 2 * w["expected"] - List.last(w["ci"]))
      end
    end
  end

  test "SRM p-values match gbstats check_srm" do
    for fx <- golden()["srm"],
        do: check("srm #{inspect(fx["users"])}", "p", GB.srm(fx["users"], fx["weights"]), fx["p"])
  end

  test "distributions match scipy" do
    for fx <- golden()["dist"] do
      got =
        case fx["fn"] do
          "norm_cdf" -> Dist.norm_cdf(fx["x"] * 1.0)
          "norm_ppf" -> Dist.norm_ppf(fx["p"])
          "t_cdf" -> Dist.t_cdf(fx["x"] * 1.0, fx["df"] * 1.0)
          "t_ppf" -> Dist.t_ppf(fx["p"], fx["df"] * 1.0)
          "chi2_sf" -> Dist.chi2_sf(fx["x"] * 1.0, fx["df"])
        end

      # quantiles are compared relatively, tails absolutely and relatively above 1e-300
      check(inspect(fx), "value", got, fx["v"])
    end
  end

  test "Holm and Benjamini–Hochberg match the reference" do
    for fx <- golden()["adjust"] do
      for {g, w} <- Enum.zip(Stats.holm(fx["p"]), fx["holm"]),
          do: check("holm #{inspect(fx["p"])}", "p", g, w)

      for {g, w} <- Enum.zip(Stats.bh(fx["p"]), fx["bh"]),
          do: check("bh #{inspect(fx["p"])}", "p", g, w)
    end
  end

  test "power and MDE match the reference" do
    for fx <- golden()["power"] do
      {:ok, r} =
        Stats.power(%{
          mean: fx["mean"],
          sd: fx["sd"],
          alpha: fx["alpha"],
          power: fx["power"],
          arms: fx["arms"],
          mde: fx["mde"],
          n_per_arm: fx["n_given"]
        })

      check(inspect(fx), "n_per_arm", r.n_per_arm, fx["n_per_arm"])
      check(inspect(fx), "mde_given", r.mde_given, fx["mde_given"])
      check(inspect(fx), "power_given", r.power_given, fx["power_given"])
    end
  end
end
