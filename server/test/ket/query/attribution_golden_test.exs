defmodule Ket.Query.AttributionGoldenTest do
  # golden SQL of attribution.report and campaigns.report (05 §13.2, 22 §10.5, #540) on every dialect: one
  # statement credits all six models, so each half-life and lookback is its own golden; Doris is proven only here
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.Query.Attribution
  alias Ket.Test.Golden

  @opts [
    env_id: "00000000-0000-0000-0000-0000000000e1",
    now: ~U[2026-05-03 00:00:00Z],
    op: "attribution.report"
  ]
  @range %{"from" => "2026-05-01", "to" => "2026-05-02", "timezone" => "Europe/Rome"}

  defp compile(kind, over) do
    params =
      Map.merge(
        %{"date_range" => @range, "goals" => [%{"name" => "Purchase", "event" => "purchase"}]},
        over
      )

    with {:ok, q, prep, ctx} <- Attribution.prepare(params, @opts),
         do: Attribution.compile(kind, q, prep, ctx)
  end

  test "attribution.report: every model per half-life and lookback" do
    for over <- [%{}, %{"half_life_days" => 1}, %{"half_life_days" => 90, "lookback_days" => 7}] do
      [_, _] =
        Golden.check!("attribution", {:attribution, over}, fn -> compile(:attribution, over) end)
    end
  end

  test "campaigns.report" do
    [_, _, _] =
      Golden.check!("attribution", {:campaigns, %{}}, fn -> compile(:campaigns, %{}) end)
  end

  test "half_life_days is 1..90" do
    assert {:error, %{code: :invalid_input}} = compile(:attribution, %{"half_life_days" => 91})
    assert {:error, %{code: :invalid_input}} = compile(:attribution, %{"half_life_days" => 0})
  end
end
