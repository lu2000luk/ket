defmodule Ket.Policies.DeltasTest do
  # The policy delta estimators (05 §8.6.3) against reference computations from per-unit data, the definition
  # check (§8.6.1) and a confounded population where the propensity-adjusted DiD beats the naive comparison.
  use ExUnit.Case, async: true

  alias Ket.Behavior.Kernels
  alias Ket.Policies.{Definition, Deltas}

  @tol 1.0e-9

  # ---- references over per-unit rows {x :: [float], y :: [float]} ----

  defp sums(units) do
    d = length(elem(hd(units), 0))

    Enum.reduce(units, Deltas.empty(d), fn {x, y}, acc ->
      Deltas.add(acc, %{
        n: 1,
        sy: y,
        syy: Enum.map(y, &(&1 * &1)),
        sx: x,
        sxx: Enum.map(x, &(&1 * &1)),
        sxy: Enum.zip_with(x, y, &(&1 * &2))
      })
    end)
  end

  defp mean(l), do: Enum.sum(l) / length(l)

  defp var(l) do
    m = mean(l)
    Enum.sum(Enum.map(l, &((&1 - m) ** 2))) / (length(l) - 1)
  end

  defp cov(a, b) do
    {ma, mb} = {mean(a), mean(b)}
    Enum.sum(Enum.zip_with(a, b, &((&1 - ma) * (&2 - mb)))) / (length(a) - 1)
  end

  # CUPED for dim k from the textbook formulas: θ = cov(y, x)/var(x) over both arms, adjusted per-arm variances
  defp cuped_ref(c, t, k) do
    col = fn units, i -> Enum.map(units, &Enum.at(elem(&1, i), k)) end
    {xc, yc, xt, yt} = {col.(c, 0), col.(c, 1), col.(t, 0), col.(t, 1)}
    theta = cov(yc ++ yt, xc ++ xt) / var(xc ++ xt)
    delta = mean(yt) - theta * mean(xt) - (mean(yc) - theta * mean(xc))
    adj = fn x, y -> var(y) + theta * theta * var(x) - 2 * theta * cov(x, y) end
    se = :math.sqrt(adj.(xt, yt) / length(t) + adj.(xc, yc) / length(c))
    {delta, se, theta}
  end

  defp close?(a, b, tol \\ @tol), do: abs(a - b) <= tol * max(1.0, abs(b))

  describe "cuped/2" do
    test "matches the per-dimension reference" do
      :rand.seed(:exsss, {7, 7, 7})

      unit = fn shift ->
        x1 = :rand.normal()
        x2 = :rand.normal() * 2
        {[x1, x2], [0.8 * x1 + shift + :rand.normal() * 0.3, 0.2 * x2 - shift + :rand.normal()]}
      end

      c = for _ <- 1..400, do: unit.(0.0)
      t = for _ <- 1..350, do: unit.(0.25)
      e = Deltas.cuped(sums(c), sums(t))

      for k <- 0..1 do
        {delta, se, theta} = cuped_ref(c, t, k)
        assert close?(Enum.at(e.delta, k), delta)
        assert close?(Enum.at(e.se, k), se)
        assert close?(Enum.at(e.theta, k), theta)
      end

      # CUPED shrinks the standard error below the plain difference of means
      plain =
        :math.sqrt(
          var(Enum.map(t, &hd(elem(&1, 1)))) / 350 + var(Enum.map(c, &hd(elem(&1, 1)))) / 400
        )

      assert hd(e.se) < plain
    end

    test "is nil below two units per arm and θ = 0 without pre variance" do
      assert Deltas.cuped(sums([{[1.0], [1.0]}]), sums([{[1.0], [2.0]}, {[1.0], [3.0]}])) == nil

      e =
        Deltas.cuped(
          sums([{[1.0], [1.0]}, {[1.0], [3.0]}]),
          sums([{[1.0], [4.0]}, {[1.0], [6.0]}])
        )

      assert e.theta == [0.0] and close?(hd(e.delta), 3.0)
    end
  end

  # ---- IPW ----

  # per-arm weighted sums of d = y − x for units {x, y, p, treated?}, trimmed to p in [0.05, 0.95]
  defp ipw_sums(units, treated) do
    rows = for {x, y, p, t} <- units, t == treated, do: {Enum.zip_with(y, x, &(&1 - &2)), p}

    kept =
      for {d, p} <- rows,
          p >= 0.05 and p <= 0.95,
          do: {d, if(treated, do: 1 / p, else: 1 / (1 - p))}

    dim = length(elem(hd(rows), 0))
    z = List.duplicate(0.0, dim)

    Enum.reduce(
      kept,
      %{n: length(rows), kept: length(kept), sw: 0.0, sw2: 0.0, swd: z, sw2d: z, sw2dd: z, sy: z},
      fn {d, w}, a ->
        %{
          a
          | sw: a.sw + w,
            sw2: a.sw2 + w * w,
            swd: Enum.zip_with(a.swd, d, &(&1 + w * &2)),
            sw2d: Enum.zip_with(a.sw2d, d, &(&1 + w * w * &2)),
            sw2dd: Enum.zip_with(a.sw2dd, d, &(&1 + w * w * &2 * &2))
        }
      end
    )
  end

  defp ipw_ref(units, k) do
    arm = fn treated ->
      ws =
        for {x, y, p, t} <- units, t == treated, p >= 0.05 and p <= 0.95 do
          {Enum.at(y, k) - Enum.at(x, k), if(treated, do: 1 / p, else: 1 / (1 - p))}
        end

      sw = Enum.sum(Enum.map(ws, &elem(&1, 1)))
      mu = Enum.sum(Enum.map(ws, fn {d, w} -> w * d end)) / sw
      v = Enum.sum(Enum.map(ws, fn {d, w} -> w * w * (d - mu) ** 2 end)) / (sw * sw)
      {mu, v}
    end

    {m1, v1} = arm.(true)
    {m0, v0} = arm.(false)
    {m1 - m0, 1.5 * :math.sqrt(v1 + v0)}
  end

  describe "ipw/3" do
    test "matches the Hájek DiD and sandwich reference, trimming outside [0.05, 0.95]" do
      :rand.seed(:exsss, {1, 2, 3})

      units =
        for i <- 1..500 do
          x = [:rand.normal(), :rand.uniform()]
          p = if rem(i, 50) == 0, do: 0.01, else: 0.1 + 0.8 * :rand.uniform()
          t = :rand.uniform() < p
          y = [hd(x) + if(t, do: 0.4, else: 0.0) + :rand.normal() * 0.2, Enum.at(x, 1) * 2]
          {x, y, p, t}
        end

      c = ipw_sums(units, false)
      t = ipw_sums(units, true)
      assert c.kept + t.kept == 490
      e = Deltas.ipw(c, t)

      for k <- 0..1 do
        {delta, se} = ipw_ref(units, k)
        assert close?(Enum.at(e.delta, k), delta, 1.0e-9)
        assert close?(Enum.at(e.se, k), se, 1.0e-9)
      end

      # add_ipw sums arms (clusters into the global one)
      assert Deltas.add_ipw(c, c).sw == 2 * c.sw
    end
  end

  # ---- the confounded population ----

  test "on a confounded population the propensity-adjusted DiD beats the naive comparison" do
    :rand.seed(:exsss, {11, 12, 13})
    tau = 0.5

    # heavier users (pre x) are both likelier to get the variant and grow more: naive post means are biased
    units =
      for _ <- 1..4000 do
        x = :rand.normal()
        t = :rand.uniform() < 1 / (1 + :math.exp(-(1.5 * x - 0.2)))
        y0 = 1.6 * x + :rand.normal() * 0.5
        {[x], [y0 + if(t, do: tau, else: 0.0)], t}
      end

    xs = Kernels.pack(Enum.map(units, fn {[x], _, _} -> x end))
    ys = Kernels.pack(Enum.map(units, fn {_, _, t} -> if(t, do: 1.0, else: 0.0) end))
    {:ok, m} = Kernels.logistic(xs, 1, ys, l2: 1.0)
    [w, b] = Kernels.unpack(m.weights)
    assert m.converged and close?(w, 1.5, 0.15)

    scored = for {[x], y, t} <- units, do: {[x], y, 1 / (1 + :math.exp(-(w * x + b))), t}
    adjusted = hd(Deltas.ipw(ipw_sums(scored, false), ipw_sums(scored, true)).delta)

    post = fn treated -> sums(for {x, y, t} <- units, t == treated, do: {x, y}) end
    naive = hd(Deltas.naive(post.(false), post.(true)))

    assert abs(naive - tau) > 1.0
    assert abs(adjusted - tau) < 0.15
    assert abs(adjusted - tau) < abs(naive - tau) / 5
  end

  # ---- shrinkage, clusters, SRM, learning helpers ----

  test "empirical-Bayes shrinkage and cluster pooling" do
    ests = [%{delta: [1.0, 0.1], se: [0.5, 0.5]}, %{delta: [2.0, -0.1], se: [0.5, 0.5]}]
    tau2 = Deltas.tau2(ests, 2)
    # dim 1: mean(1 − 0.25, 4 − 0.25) = 2.25; dim 2: mean(0.01 − 0.25) < 0 → 0
    assert close?(Enum.at(tau2, 0), 2.25) and Enum.at(tau2, 1) == 0.0

    s = Deltas.shrink(hd(ests), tau2)
    assert close?(hd(s.factor), 2.25 / 2.5) and close?(hd(s.delta), 0.9)
    assert Enum.at(s.delta, 1) == 0.0
    assert Deltas.shrink(%{delta: [1.0], se: [0.0]}, [0.0]).factor == [1.0]
    assert Deltas.tau2([], 3) == [0.0, 0.0, 0.0]

    {d, w} = Deltas.toward([2.0], [1.0], 500)
    assert w == 0.5 and close?(hd(d), 1.5)
  end

  test "SRM on explore units, days spanned, MDE" do
    assert Deltas.srm([500, 510]) > 0.5
    assert Deltas.srm([800, 200]) < 0.001
    assert Deltas.srm([0, 0]) == 1.0

    assert Deltas.days([
             %{dmin: ~D[2026-01-01], dmax: ~D[2026-01-03]},
             %{dmin: ~D[2025-12-30], dmax: nil}
           ]) == 5

    assert Deltas.days([Deltas.empty(1)]) == 0
    assert [m] = Deltas.mde([0.1])
    assert close?(m, 0.2801585218)
  end

  # ---- the definition ----

  describe "Definition.check/1" do
    @base %{
      space: "core",
      candidates: [%{flag: "banner", variants: ["off", "ten"]}],
      targets: [%{key: "buyer", weight: 1, kind: "conditioned", event: "purchase"}]
    }

    test "fills defaults (Balanced) and normalizes" do
      assert {:ok, d} = Definition.check(@base)

      assert %{
               "delta_source" => "randomized",
               "explore_bp" => 1000,
               "holdout_bp" => 500,
               "min_margin_z" => 1.0,
               "distance" => "sq_euclidean",
               "use_clusters" => true,
               "refit" => "daily",
               "targets" => [%{"lookback_days" => 7, "weight" => 1.0}]
             } = d

      assert Definition.preset(d) == "balanced"
    end

    test "presets fill shares unless given; explicit values win" do
      assert {:ok, d} = Definition.check(Map.put(@base, :preset, "conservative"))
      assert {d["explore_bp"], d["holdout_bp"], d["min_margin_z"]} == {500, 1000, 2.0}

      assert {:ok, d} = Definition.check(Map.merge(@base, %{preset: "aggressive", holdout_bp: 0}))
      assert {d["explore_bp"], d["holdout_bp"]} == {2000, 0}
      assert Definition.preset(d) == nil
    end

    test "shares are validated: 0..5000, sum <= 5000, a comparison arm" do
      assert {:error, %{code: :invalid_input, details: %{reason: "no_comparison_arm"}}} =
               Definition.check(Map.merge(@base, %{explore_bp: 0, holdout_bp: 0}))

      assert {:error, %{details: %{path: "explore_bp"}}} =
               Definition.check(Map.merge(@base, %{explore_bp: 3000, holdout_bp: 2500}))

      assert {:error, %{details: %{path: "holdout_bp"}}} =
               Definition.check(Map.put(@base, :holdout_bp, 6000))

      assert {:ok, _} = Definition.check(Map.merge(@base, %{explore_bp: 0, holdout_bp: 5000}))
    end

    test "rejects bad candidates, targets, caps, KEX and unknown fields" do
      bad = fn patch -> elem(Definition.check(Map.merge(@base, patch)), 1).details.path end

      assert bad.(%{candidates: []}) == "candidates"
      assert bad.(%{candidates: [%{flag: "a", variants: ["off"]}]}) == "candidates/0/variants"

      assert bad.(%{candidates: [%{flag: "a", variants: ["x", "y"], control: "z"}]}) ==
               "candidates/0/control"

      assert bad.(%{
               candidates: [
                 %{flag: "a", variants: ["x", "y"]},
                 %{flag: "a", variants: ["x", "y"]}
               ]
             }) ==
               "candidates"

      assert bad.(%{targets: [%{key: "m", weight: 1, kind: "manual", dims: %{}}]}) ==
               "targets/0/dims"

      assert bad.(%{targets: [%{key: "m", weight: 0, kind: "script"}]}) == "targets/0/weight"
      assert bad.(%{targets: [%{key: "m", kind: "nope"}]}) == "targets/0/kind"
      assert bad.(%{caps: %{"banner.nope" => 0.1}}) == "caps"
      assert bad.(%{caps: %{"banner.ten" => 2}}) == "caps/banner.ten"
      assert bad.(%{exclude: "user.props.plan =="}) == "exclude"
      assert bad.(%{delta_source: "magic"}) == "delta_source"
      assert bad.(%{surprise: 1}) == "surprise"

      assert {:ok, %{"exclude" => "user.props.plan == 'enterprise'"}} =
               Definition.check(Map.put(@base, :exclude, "user.props.plan == 'enterprise'"))
    end
  end
end
