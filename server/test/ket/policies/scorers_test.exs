defmodule Ket.Policies.ScorersTest do
  # Policy scoring (05 §8.6.2) global and per cluster (#154): the linear scorers equal the direct gain, the greedy
  # multi-flag search, the margin test, cluster fallback to the global deltas, cosine, and a heterogeneous
  # population where per-cluster deltas assign better than the global-Δ baseline. Also Cochran's Q.
  use ExUnit.Case, async: true

  alias Ket.Experiments.Stats.Dist
  alias Ket.Policies.{Deltas, Scorers}

  @tol 1.0e-9

  defp est(delta, se, extra \\ %{}),
    do: Map.merge(%{"exploitable" => true, "delta" => delta, "se" => se}, extra)

  defp cl(delta, se, w, ok \\ true),
    do: %{"exploitable" => ok, "delta" => delta, "se" => se, "w" => w}

  defp model(deltas, k \\ 0, controls \\ %{"f" => "off", "g" => "off"}),
    do: %{
      deltas: deltas,
      diagnostics: %{
        "controls" => controls,
        "space" => %{"dims" => ["evt:buy", "evt:visit"], "clusters" => k}
      }
    }

  defp definition(extra \\ %{}),
    do:
      Map.merge(
        %{
          "candidates" => [%{"flag" => "f", "variants" => ["off", "on"], "control" => "off"}],
          "targets" => [
            %{
              "key" => "buyer",
              "weight" => 1.0,
              "kind" => "manual",
              "dims" => %{"evt:buy" => 2.0}
            }
          ],
          "dim_weights" => %{},
          "distance" => "sq_euclidean",
          "min_margin_z" => 1.0,
          "use_clusters" => true
        },
        extra
      )

  defp close?(a, b), do: abs(a - b) <= @tol * max(1.0, abs(b))

  test "the linear scorers equal the direct gain; costs and dim weights enter both" do
    d =
      definition(%{
        "candidates" => [
          %{
            "flag" => "f",
            "variants" => ["off", "on"],
            "control" => "off",
            "cost" => %{"on" => 0.05}
          }
        ],
        "targets" => [
          %{
            "key" => "buyer",
            "weight" => 1.0,
            "kind" => "manual",
            "dims" => %{"evt:buy" => 2.0, "evt:visit" => 1.0}
          },
          %{"key" => "calm", "weight" => 0.5, "kind" => "script"}
        ],
        "dim_weights" => %{"evt:buy" => 3.0}
      })

    m = model(%{"f" => %{"on" => est([0.3, -0.2], [0.05, 0.05])}})
    {:ok, b} = Scorers.build(m, d, targets: %{"calm" => %{"evt:visit" => -1.0}})
    {:ok, [s]} = Scorers.linear(b)
    assert %{cluster: 0, flag: "f", variant: "on"} = s

    for v <- [[0.0, 0.0], [1.2, -0.4], [-0.5, 2.0]] do
      {g, _} = Scorers.gain(b, v, [0.3, -0.2], [0.0025, 0.0025], 0.05)
      lin = -Enum.sum(Enum.zip_with(s.beta, v, &(&1 * &2))) - s.c
      assert close?(g, lin)
      # and it is the drop of the target distance minus the cost
      assert close?(
               g,
               Scorers.distance(b, v) -
                 Scorers.distance(b, [Enum.at(v, 0) + 0.3, Enum.at(v, 1) - 0.2]) - 0.05
             )
    end
  end

  test "targets must resolve to the model's dims" do
    m = model(%{"f" => %{"on" => est([0.3, 0.0], [0.05, 0.05])}})

    assert {:error, %{code: :invalid_input, details: %{target: "x"}}} =
             Scorers.build(
               m,
               definition(%{"targets" => [%{"key" => "x", "weight" => 1, "kind" => "cohort"}]})
             )

    assert {:error, %{message: msg}} =
             Scorers.build(
               m,
               definition(%{
                 "targets" => [
                   %{"key" => "x", "weight" => 1, "kind" => "manual", "dims" => %{"pc1" => 1}}
                 ]
               })
             )

    assert msg =~ "pc1"
    assert {:error, _} = Scorers.build(m, definition(%{"dim_weights" => %{"nope" => 2}}))
    assert {:error, _} = Scorers.build(%{m | deltas: %{"$storage" => "k"}}, definition())
  end

  test "the margin test: a noisy delta is not served; non-exploitable variants never are" do
    {:ok, b} =
      Scorers.build(model(%{"f" => %{"on" => est([0.3, 0.0], [0.5, 0.5])}}), definition())

    assert %{assignment: %{"f" => "off"}, changed: [], margin: +0.0} =
             Scorers.decide(b, [0.0, 0.0], 0)

    {:ok, b} =
      Scorers.build(model(%{"f" => %{"on" => est([0.3, 0.0], [0.01, 0.01])}}), definition())

    assert %{assignment: %{"f" => "on"}, changed: ["f"], margin: g, sigma: s} =
             Scorers.decide(b, [0.0, 0.0], 0)

    assert g > s and close?(g, 4.0 - (2.0 - 0.3) ** 2)

    {:ok, b} =
      Scorers.build(
        model(%{"f" => %{"on" => est([0.3, 0.0], [0.01, 0.01], %{"exploitable" => false})}}),
        definition()
      )

    assert %{assignment: %{"f" => "off"}} = Scorers.decide(b, [0.0, 0.0], 0)
  end

  test "greedy over flags adds a second flag only while the gain grows" do
    d =
      definition(%{
        "candidates" => [
          %{"flag" => "f", "variants" => ["off", "on", "big"], "control" => "off"},
          %{"flag" => "g", "variants" => ["off", "on"], "control" => "off"}
        ]
      })

    deltas = %{
      "f" => %{"on" => est([0.5, 0.0], [0.01, 0.01]), "big" => est([1.5, 0.0], [0.01, 0.01])},
      "g" => %{"on" => est([0.4, 0.0], [0.01, 0.01])}
    }

    {:ok, b} = Scorers.build(model(deltas), d)
    # far from the target (buy 2): big (+1.5), then g (+0.4) gets closer still (1.9)
    assert %{assignment: %{"f" => "big", "g" => "on"}, changed: ["f", "g"]} =
             Scorers.decide(b, [0.0, 0.0], 0)

    # from 0.4: big lands at 1.9; adding g would overshoot to 2.3 (worse than 1.9) and stops
    assert %{assignment: %{"f" => "big", "g" => "off"}} = Scorers.decide(b, [0.4, 0.0], 0)
    # already at the target: nothing helps
    assert %{assignment: %{"f" => "off", "g" => "off"}} = Scorers.decide(b, [2.0, 0.0], 0)
  end

  test "a user's cluster delta is used when exploitable, else the global one" do
    on =
      est([0.1, 0.0], [0.01, 0.01], %{
        "clusters" => %{
          "1" => cl([0.6, 0.0], [0.02, 0.02], 0.8),
          "2" => cl([-0.4, 0.0], [0.02, 0.02], 0.8),
          "3" => cl([-0.4, 0.0], [0.02, 0.02], 0.8, false)
        }
      })

    {:ok, b} = Scorers.build(model(%{"f" => %{"on" => on}}, 3), definition())

    assert %{assignment: %{"f" => "on"}, sources: %{"f" => "cluster"}} =
             Scorers.decide(b, [0.0, 0.0], 1)

    assert %{assignment: %{"f" => "off"}, sources: %{}} = Scorers.decide(b, [0.0, 0.0], 2)
    # cluster 3 is not exploitable: the global delta serves it
    assert %{assignment: %{"f" => "on"}, sources: %{"f" => "global"}} =
             Scorers.decide(b, [0.0, 0.0], 3)

    # the baseline ignores clusters
    assert %{assignment: %{"f" => "on"}, sources: %{"f" => "global"}} =
             Scorers.decide(b, [0.0, 0.0], 2, clusters: false)

    # the cluster se combines both: √(w² se_c² + (1 − w)² se_g²)
    [%{options: [opt]}] = b.flags
    assert close?(hd(opt.clusters[1].se2), 0.8 ** 2 * 0.02 ** 2 + 0.2 ** 2 * 0.01 ** 2)

    # linear scorers: global plus one per exploitable cluster
    assert {:ok, ls} = Scorers.linear(b)
    assert Enum.map(ls, & &1.cluster) == [0, 1, 2]

    # use_clusters false scores everyone globally
    {:ok, b} =
      Scorers.build(model(%{"f" => %{"on" => on}}, 3), definition(%{"use_clusters" => false}))

    assert %{assignment: %{"f" => "on"}, sources: %{"f" => "global"}} =
             Scorers.decide(b, [0.0, 0.0], 2)
  end

  test "cosine scores the direction directly with an analytic gradient" do
    d =
      definition(%{
        "distance" => "cosine",
        "targets" => [
          %{
            "key" => "t",
            "weight" => 1.0,
            "kind" => "manual",
            "dims" => %{"evt:buy" => 1.0, "evt:visit" => 1.0}
          }
        ]
      })

    {:ok, b} = Scorers.build(model(%{"f" => %{"on" => est([0.5, 0.0], [0.01, 0.01])}}), d)
    assert {:error, _} = Scorers.linear(b)

    # (0, 1) rotates toward (1, 1) with +buy
    assert %{assignment: %{"f" => "on"}, margin: g} = Scorers.decide(b, [0.0, 1.0], 0)
    assert close?(g, 1 - :math.sqrt(0.5) - (1 - 1.5 / (:math.sqrt(2) * :math.sqrt(1.25))))
    # (1, 0) rotates away
    assert %{assignment: %{"f" => "off"}} = Scorers.decide(b, [1.0, 0.0], 0)

    # the gradient matches finite differences
    v = [0.3, 0.8]
    {_, s} = Scorers.gain(b, v, [0.2, 0.1], [1.0, 0.0], 0.0)
    h = 1.0e-6
    {g1, _} = Scorers.gain(b, v, [0.2 + h, 0.1], [0.0, 0.0], 0.0)
    {g0, _} = Scorers.gain(b, v, [0.2 - h, 0.1], [0.0, 0.0], 0.0)
    assert abs(s - abs((g1 - g0) / (2 * h))) < 1.0e-5
  end

  # Two clusters respond in opposite directions: cluster 1 (60 %) buys more with "on", cluster 2 buys less. The
  # global delta (the mix) is positive, so the global policy serves "on" to everyone and hurts cluster 2; the
  # per-cluster policy serves each cluster its better variant.
  test "heterogeneous effects: per-cluster deltas assign better than the global-Δ baseline" do
    :rand.seed(:exsss, {1, 5, 4})
    truth = %{1 => [0.6, 0.1], 2 => [-0.5, 0.0]}

    users =
      for i <- 1..1000,
          do: {if(i <= 600, do: 1, else: 2), [:rand.normal() * 0.3 + 0.2, :rand.normal() * 0.3]}

    n = %{1 => 600, 2 => 400}
    se = 0.03
    raw = fn j -> Enum.map(truth[j], &(&1 + se * :rand.normal())) end
    global = Enum.zip_with(raw.(1), raw.(2), &((3 * &1 + 2 * &2) / 5))

    clusters =
      for j <- [1, 2], into: %{} do
        {delta, w} = Deltas.toward(raw.(j), global, n[j])
        {Integer.to_string(j), cl(delta, [se, se], w)}
      end

    {:ok, b} =
      Scorers.build(
        model(%{"f" => %{"on" => est(global, [se / 2, se / 2], %{"clusters" => clusters})}}, 2),
        definition()
      )

    expected = fn opts ->
      for({j, v} <- users, do: {j, v, Scorers.decide(b, v, j, opts)})
      |> Enum.map(fn {j, v, a} ->
        moved = if a.assignment["f"] == "on", do: Enum.zip_with(v, truth[j], &(&1 + &2)), else: v
        {j, a.assignment["f"], Scorers.distance(b, moved)}
      end)
    end

    per = expected.([])
    base = expected.(clusters: false)
    mean = fn rows -> Enum.sum(Enum.map(rows, &elem(&1, 2))) / length(rows) end

    assert Enum.all?(base, &(elem(&1, 1) == "on"))
    assert Enum.all?(per, fn {j, x, _} -> x == if(j == 1, do: "on", else: "off") end)
    assert mean.(per) < mean.(base)
  end

  test "Cochran's Q across clusters" do
    assert Deltas.heterogeneity([%{delta: [1.0], se: [1.0]}]) == nil

    h =
      Deltas.heterogeneity([
        %{delta: [1.0, 0.0], se: [1.0, 0.0]},
        %{delta: [3.0, 5.0], se: [1.0, 0.0]}
      ])

    # dim 0: mean 2, Q = 1 + 1; dim 1 has no se > 0
    assert h["q"] == [2.0, 0.0] and h["df"] == 1 and h["clusters"] == 2
    assert close?(h["p"], Dist.chi2_sf(2.0, 1))

    same = Deltas.heterogeneity([%{delta: [1.0], se: [0.1]}, %{delta: [1.0], se: [0.2]}])
    assert same["q"] == [0.0] and same["p"] == 1.0
  end
end
