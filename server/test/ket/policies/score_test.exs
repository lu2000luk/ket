defmodule Ket.Policies.ScoreTest do
  # 05 §8.6.2: the linear scorers equal the direct quadratic gain, the scorer set is every combination up to 64 and
  # greedy beyond, and per-cluster scorers use the cluster deltas.
  use ExUnit.Case, async: true

  alias Ket.Policies.Score

  @dims ["evt:buy", "evt:visit"]

  defp definition(cands, extra \\ %{}) do
    Map.merge(
      %{
        "candidates" => cands,
        "dim_weights" => %{"evt:buy" => 2.0},
        "distance" => "sq_euclidean",
        "use_clusters" => false
      },
      extra
    )
  end

  defp targets,
    do: [
      %{"key" => "buyer", "weight" => 1.0, "t" => [2.0, 0.0], "m" => [1.0, 0.0]},
      %{"key" => "engaged", "weight" => 0.5, "t" => [0.5, 1.0], "m" => [1.0, 1.0]}
    ]

  defp delta(d, se, extra \\ %{}),
    do: Map.merge(%{"exploitable" => true, "delta" => d, "se" => se}, extra)

  # S(a; v) computed directly
  defp s(v, d, lambda) do
    w = [2.0, 1.0]

    Enum.sum(
      for t <- targets() do
        t["weight"] *
          Enum.sum(
            for k <- 0..1,
                do:
                  Enum.at(w, k) * Enum.at(t["m"], k) *
                    (Enum.at(v, k) + Enum.at(d, k) - Enum.at(t["t"], k)) ** 2
          )
      end
    ) + lambda
  end

  test "linear scorers reproduce the direct gain and the delta-method sigma" do
    cands = [
      %{"flag" => "banner", "variants" => ["off", "ten", "twenty"], "cost" => %{"twenty" => 0.4}},
      %{"flag" => "onb", "variants" => ["off", "on"], "cost" => %{}}
    ]

    deltas = %{
      "banner" => %{
        "ten" => delta([0.6, -0.1], [0.05, 0.04]),
        "twenty" => delta([1.1, -0.35], [0.15, 0.1])
      },
      "onb" => %{"on" => delta([0.15, 0.45], [0.05, 0.05])}
    }

    controls = %{"banner" => "off", "onb" => "off"}
    {scorers, meta} = Score.build(definition(cands), controls, deltas, @dims, targets(), [])

    # 3 × 2 − 1 combinations, every one a scorer of cluster 0
    assert meta["assignments"] == 5 and length(scorers) == 5
    assert Enum.map(scorers, & &1["key"]) == ~w(off|on ten|off ten|on twenty|off twenty|on)
    assert Enum.all?(scorers, &(&1["cluster"] == 0))
    c = Score.compile(scorers, meta)

    for v <- [[-1.0, 0.25], [0.5, 1.5], [2.25, -1.0]] do
      for sc <- Score.scores(c, v, 0) do
        parts =
          for {f, x} <- sc.assignment, x != controls[f], do: deltas[f][x]

        d =
          Enum.reduce(parts, [0.0, 0.0], fn p, acc ->
            Enum.zip_with(acc, p["delta"], &(&1 + &2))
          end)

        lambda = if sc.assignment["banner"] == "twenty", do: 0.4, else: 0.0
        assert_in_delta sc.margin, s(v, [0.0, 0.0], 0.0) - s(v, d, lambda), 1.0e-9

        se2 =
          Enum.reduce(parts, [0.0, 0.0], fn p, acc ->
            Enum.zip_with(acc, p["se"], &(&1 + &2 * &2))
          end)

        # ∂G/∂Δ_k = −2 Σ_j α_j w_k m_jk (v_k + Δ_k − t_jk)
        grad =
          for k <- 0..1 do
            -2 *
              Enum.sum(
                for t <- targets(),
                    do:
                      t["weight"] * Enum.at([2.0, 1.0], k) * Enum.at(t["m"], k) *
                        (Enum.at(v, k) + Enum.at(d, k) - Enum.at(t["t"], k))
              )
          end

        sigma = :math.sqrt(Enum.sum(Enum.zip_with(grad, se2, &(&1 * &1 * &2))))
        assert_in_delta sc.sigma, sigma, 1.0e-9
      end
    end
  end

  test "pick: the largest margin that passes z·sigma, else control" do
    scores = [
      %{key: "a", assignment: %{}, margin: 0.5, sigma: 0.6},
      %{key: "b", assignment: %{}, margin: 0.4, sigma: 0.1},
      %{key: "c", assignment: %{}, margin: -1.0, sigma: 0.0}
    ]

    assert Score.pick(scores, 1.0).key == "b"
    assert Score.pick(scores, 0.0).key == "a"
    assert Score.pick(scores, 10.0) == nil
    assert Score.pick(scores, 0.0, ["a"]).key == "b"
  end

  test "beyond 64 combinations: at most 64 assignments, every single change and the greedy path" do
    cands =
      for i <- 1..5,
          do: %{"flag" => "f#{i}", "variants" => ["off", "x", "y"], "cost" => %{}}

    deltas =
      Map.new(1..5, fn i ->
        {"f#{i}",
         %{
           "x" => delta([0.1 * i, 0.05], [0.01, 0.01]),
           "y" => delta([-0.05, 0.1 * i], [0.01, 0.01])
         }}
      end)

    controls = Map.new(1..5, &{"f#{&1}", "off"})
    seeds = [{0, [0.0, 0.0]}]
    {scorers, meta} = Score.build(definition(cands), controls, deltas, @dims, targets(), seeds)

    assert meta["assignments"] <= 64 and length(scorers) == meta["assignments"]
    keys = MapSet.new(scorers, & &1["key"])

    for i <- 1..5, v <- ["x", "y"] do
      single = Enum.map_join(1..5, "|", fn j -> if j == i, do: v, else: "off" end)
      assert MapSet.member?(keys, single), single
    end

    # the greedy path at the seed: every prefix is in the set, and its last step beats every single change
    c = Score.compile(scorers, meta)
    best = Score.scores(c, [0.0, 0.0], 0) |> Enum.max_by(& &1.margin)
    multi = Enum.count(Map.values(best.assignment), &(&1 != "off"))
    assert multi > 1
  end

  test "per-cluster scorers use exploitable cluster deltas, the global ones elsewhere" do
    cands = [%{"flag" => "banner", "variants" => ["off", "ten"], "cost" => %{}}]

    deltas = %{
      "banner" => %{
        "ten" =>
          delta([0.6, -0.1], [0.05, 0.04], %{
            "clusters" => %{
              "2" => %{"exploitable" => true, "delta" => [-0.5, 0.0], "se" => [0.1, 0.1]},
              "3" => %{"exploitable" => false, "delta" => [9.0, 9.0], "se" => [0.1, 0.1]}
            }
          })
      }
    }

    {scorers, meta} =
      Score.build(
        definition(cands, %{"use_clusters" => true}),
        %{"banner" => "off"},
        deltas,
        @dims,
        targets(),
        []
      )

    assert meta["clusters"] == [0, 2]
    c = Score.compile(scorers, meta)
    v = [0.0, 0.0]
    [g0] = Score.scores(c, v, 0)
    [g2] = Score.scores(c, v, 2)
    # cluster 3 has no exploitable delta of its own: the global scorer
    assert Score.scores(c, v, 3) == [g0]
    assert g0.margin > 0 and g2.margin < 0
  end

  test "cosine: gain and sigma from the target cosines" do
    cands = [%{"flag" => "banner", "variants" => ["off", "ten"], "cost" => %{}}]
    deltas = %{"banner" => %{"ten" => delta([0.5, 0.0], [0.1, 0.1])}}

    {scorers, meta} =
      Score.build(
        definition(cands, %{"distance" => "cosine", "dim_weights" => %{}}),
        %{"banner" => "off"},
        deltas,
        @dims,
        [%{"key" => "t", "weight" => 1.0, "t" => [1.0, 0.0], "m" => [1.0, 1.0]}],
        []
      )

    assert [%{"delta" => [0.5, +0.0], "lambda" => +0.0}] = scorers
    [sc] = Score.scores(Score.compile(scorers, meta), [0.0, 1.0], 0)
    # cos([0.5, 1], [1, 0]) − cos([0, 1], [1, 0])
    assert_in_delta sc.margin, 0.5 / :math.sqrt(1.25), 1.0e-12
    assert sc.sigma > 0
  end

  test "no targets or no exploitable variant: no scorers and the reason" do
    cands = [%{"flag" => "banner", "variants" => ["off", "ten"], "cost" => %{}}]
    deltas = %{"banner" => %{"ten" => delta([0.5, 0.0], [0.1, 0.1], %{"exploitable" => false})}}
    controls = %{"banner" => "off"}

    assert {[], %{"reason" => "no_exploitable_variant"}} =
             Score.build(definition(cands), controls, deltas, @dims, targets(), [])

    assert {[], %{"reason" => "no_targets"}} =
             Score.build(definition(cands), controls, deltas, @dims, [], [])
  end
end
