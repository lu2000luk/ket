defmodule Ket.Experiments.ReadoutTest do
  # Banners (`Stats.banners/4`) and the readout verdicts (`Readout.build/2`) on hand-made results.
  use ExUnit.Case, async: true

  alias Ket.Experiments.{Readout, Stats}

  @e %{id: "exp_1", key: "k", name: "K", status: :running, decision: nil}

  defp result(primary_outcomes, opts \\ []) do
    variants =
      for {v, o} <- primary_outcomes,
          do: %{
            variant: v,
            n: 1000,
            mean: 0.2,
            effect: if(o == "loss", do: -0.1, else: 0.1 + byte_size(v) / 100),
            lift: 0.1,
            ci: [0.01, 0.2],
            cs: [0.005, 0.25],
            p: 0.01,
            p_adjusted: 0.02,
            significant: o != "inconclusive",
            outcome: o
          }

    %{
      result: %{
        control: "off",
        alpha: 0.05,
        trustworthy: Keyword.get(opts, :trustworthy, true),
        srm: %{p: 0.5, ok: true, units: %{"off" => 1000, "on" => 1000}},
        guardrails: %{
          breached: Keyword.get(opts, :breached, []),
          untested: Keyword.get(opts, :untested, [])
        },
        banners: [],
        metrics: [
          %{
            metric: "met_1",
            key: "purchase",
            role: "primary",
            direction: "increase",
            variants: [%{variant: "off", n: 1000, mean: 0.18} | variants]
          }
        ]
      },
      computed_at: ~U[2026-03-02 10:00:00Z]
    }
  end

  test "verdicts" do
    assert %{verdict: "no_data", recommended_variant: nil} = Readout.build(@e, nil)

    assert %{verdict: "ship", recommended_variant: "onn", summary: s} =
             Readout.build(@e, result([{"on", "win"}, {"onn", "win"}]))

    assert s =~
             "Primary metric purchase: on vs off +10.00 % (95 % confidence sequence +0.50 % to +25.00 %)"

    assert s =~ "Recommendation: ship onn."

    assert %{verdict: "keep_control", recommended_variant: "off"} =
             Readout.build(@e, result([{"on", "loss"}]))

    assert %{verdict: "inconclusive", summary: s} =
             Readout.build(@e, result([{"on", "inconclusive"}, {"b", "loss"}]))

    assert s =~ "b vs off +10.00 %"
    assert s =~ "not significant"

    assert %{verdict: "untrustworthy", recommended_variant: nil} =
             Readout.build(@e, result([{"on", "win"}], trustworthy: false))

    assert %{verdict: "guardrail_breached", recommended_variant: "off", summary: s} =
             Readout.build(
               @e,
               result([{"on", "win"}],
                 breached: [%{metric: "met_2", key: "errors", variant: "on"}]
               )
             )

    assert s =~ "Guardrail errors: harm detected in on."

    assert %{shipped_variant: "on", status: "concluded"} =
             Readout.build(%{@e | status: :concluded, decision: %{"ship" => "on"}}, nil)
  end

  test "an untested guardrail blocks a ship verdict and the narrative does not claim no harm" do
    r =
      result([{"on", "win"}],
        untested: [%{metric: "g", key: "crash", variant: "on", error: "zero"}]
      )

    r =
      update_in(r.result.metrics, fn ms ->
        ms ++ [%{metric: "g", key: "crash", role: "guardrail", variants: [%{variant: "off"}]}]
      end)

    assert %{verdict: "inconclusive", recommended_variant: nil, summary: s} = Readout.build(@e, r)
    assert s =~ "Guardrail crash: moves toward harm in on but could not be tested (zero)"
    refute s =~ "no harm detected"
  end

  test "banners: SRM, guardrails, multi-exposed share, low samples, engine errors" do
    srm = %{p: 0.0001, ok: false, units: %{"off" => 50, "on" => 1000}}

    metrics = [
      %{
        metric: "met_1",
        key: "m",
        variants: [%{variant: "off"}, %{variant: "on", error: "zero variance"}]
      }
    ]

    banners = Stats.banners(srm, 30, metrics, [%{metric: "met_2", key: "g", variant: "on"}])

    assert Enum.map(banners, &{&1.level, &1.code}) == [
             {"error", "srm_mismatch"},
             {"error", "guardrail_breached"},
             {"warning", "multi_exposed"},
             {"info", "low_sample"},
             {"info", "metric_error"}
           ]

    assert Enum.find(banners, &(&1.code == "low_sample")).variant == "off"
    assert Enum.find(banners, &(&1.code == "multi_exposed")).message =~ "30 units (2.8 %)"

    # 1 % or fewer multi-exposed units and healthy arms: nothing to show
    ok = %{p: 0.5, ok: true, units: %{"off" => 1000, "on" => 1000}}
    assert Stats.banners(ok, 20, [], []) == []
  end
end
