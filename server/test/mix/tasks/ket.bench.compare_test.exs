defmodule Mix.Tasks.Ket.Bench.CompareTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Ket.Bench.Compare

  @fixtures Path.expand("../../fixtures/bench", __DIR__)

  defp compare(pr),
    do: Compare.run([Path.join(@fixtures, "base"), Path.join(@fixtures, pr)])

  test "passes within the limits (+9 % median, +15 % p99)" do
    compare("ok")
  end

  test "fails on an 11 % median regression" do
    assert_raise Mix.Error, "bench regression", fn -> compare("regress") end
  end
end
