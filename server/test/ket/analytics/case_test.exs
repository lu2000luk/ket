defmodule Ket.Analytics.CaseTest do
  # The shared analytics suite's plumbing (11 §8): backend selection under ExUnit filters, the process backend
  # override and result normalization for parity.
  use ExUnit.Case, async: true

  alias Ket.AnalyticsCase

  test "plan: every backend by default, the --only backend tags the module, an excluded one drops out" do
    assert AnalyticsCase.plan(nil, []) == {[:clickhouse], []}

    assert AnalyticsCase.plan(nil, include: [backend: "clickhouse"], exclude: [:test]) ==
             {[:clickhouse], [backend: :clickhouse]}

    # nothing matches: one parameter, untagged, so `exclude: [:test]` drops the module
    assert AnalyticsCase.plan(nil, include: [backend: "doris"], exclude: [:test]) ==
             {[:clickhouse], []}

    # everything excluded: tagged with the excluded backend so the exclusion drops the module
    assert AnalyticsCase.plan(nil, exclude: [backend: "clickhouse"]) ==
             {[:clickhouse], [backend: :clickhouse]}

    # a module for a backend that is not registered yet is skipped
    assert {[nil], [skip: _]} = AnalyticsCase.plan([:not_registered], [])
  end

  test "with_backend sets the process backend and restores it" do
    assert Ket.Analytics.with_backend(:clickhouse, fn -> Ket.Analytics.name() end) == :clickhouse
    assert Process.get(:ket_analytics_backend) == nil
    assert_raise ArgumentError, fn -> Ket.Analytics.with_backend(:nope, fn -> :ok end) end
    assert Process.get(:ket_analytics_backend) == nil
  end

  test "normalize drops insight meta, rounds floats, keeps error codes" do
    assert AnalyticsCase.normalize({:ok, %{meta: %{cached: true}, series: [%{value: 0.1 + 0.2}]}}) ==
             AnalyticsCase.normalize({:ok, %{meta: %{}, series: [%{value: 0.3}]}})

    assert AnalyticsCase.normalize({:error, %Ket.Error{code: :invalid_input, message: "a"}}) ==
             {:error, :invalid_input}

    refute AnalyticsCase.normalize({:ok, %{series: [1]}}) ==
             AnalyticsCase.normalize({:ok, %{series: [2]}})
  end
end
