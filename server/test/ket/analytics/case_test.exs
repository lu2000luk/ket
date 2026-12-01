defmodule Ket.Analytics.CaseTest do
  # The shared analytics suite's plumbing (11 §8): backend selection under ExUnit filters, the process backend
  # override and result normalization for parity.
  use ExUnit.Case, async: true

  alias Ket.AnalyticsCase
  alias Ket.Test.Golden

  test "plan: every backend by default, the --only backend tags the module, an excluded one drops out" do
    [first | _] = all = AnalyticsCase.backends()
    assert first == :clickhouse
    assert AnalyticsCase.plan(nil, []) == {all, []}

    assert AnalyticsCase.plan(nil, include: [backend: "clickhouse"], exclude: [:test]) ==
             {[:clickhouse], [backend: :clickhouse]}

    # nothing matches: one parameter, untagged, so `exclude: [:test]` drops the module
    assert AnalyticsCase.plan(nil, include: [backend: "nope"], exclude: [:test]) == {[first], []}

    # one backend excluded: the others stay
    assert AnalyticsCase.plan(nil, exclude: [backend: "clickhouse"]) ==
             if(all == [:clickhouse],
               do: {all, [backend: :clickhouse]},
               else: {all -- [:clickhouse], []}
             )

    # every backend excluded: tagged with an excluded backend so the exclusion drops the module
    assert AnalyticsCase.plan(nil, exclude: Enum.map(all, &{:backend, to_string(&1)})) ==
             {[first], [backend: first]}

    # a module for a backend that is not registered yet is skipped
    assert {[nil], [skip: _]} = AnalyticsCase.plan([:not_registered], [])
  end

  test "parity: the second backend to record a call must equal the first" do
    id = fn n -> {__MODULE__, make_ref(), :k, n} end
    same = id.(0)
    AnalyticsCase.compare(same, :a, {:ok, [1]})
    AnalyticsCase.compare(same, :b, {:ok, [1]})
    # a re-run of one backend replaces its own record
    AnalyticsCase.compare(same, :a, {:ok, [1]})

    differ = id.(1)
    AnalyticsCase.compare(differ, :a, {:ok, [1]})

    assert_raise ExUnit.AssertionError, ~r/b result differs from a/, fn ->
      AnalyticsCase.compare(differ, :b, {:ok, [2]})
    end
  end

  test "a Task inherits the backend override; bind carries it into plain processes" do
    Ket.Analytics.with_backend(:clickhouse, fn ->
      assert Task.async(fn -> Process.get(:ket_analytics_backend) end) |> Task.await() == nil
      probe = fn -> Process.get(:ket_analytics_backend) end
      # bind sees the override only through `$callers`, so this proves the Task inherited it
      assert Task.async(fn -> Ket.Analytics.bind(probe).() end) |> Task.await() == :clickhouse

      bound = Ket.Analytics.bind(probe)
      parent = self()
      spawn(fn -> send(parent, {:bound, bound.()}) end)
      assert_receive {:bound, :clickhouse}
    end)

    fun = fn -> :ok end
    assert Ket.Analytics.bind(fun) == fun
  end

  test "golden check! with a compile function checks every dialect, so it takes no dialect" do
    assert_raise ArgumentError, fn -> Golden.check!("x", :x, fn -> [] end, "duckdb") end
  end

  test "with_backend sets the process backend and restores it" do
    assert Ket.Analytics.with_backend(:clickhouse, fn -> Ket.Analytics.name() end) == :clickhouse
    assert Process.get(:ket_analytics_backend) == nil
    assert_raise ArgumentError, fn -> Ket.Analytics.with_backend(:nope, fn -> :ok end) end
    assert Process.get(:ket_analytics_backend) == nil
  end

  test "normalize drops insight meta, keeps error codes; floats compare within 1e-8 relative" do
    assert AnalyticsCase.same?(
             AnalyticsCase.normalize(
               {:ok, %{meta: %{cached: true}, series: [%{value: 0.1 + 0.2}]}}
             ),
             AnalyticsCase.normalize({:ok, %{meta: %{}, series: [%{value: 0.3}]}})
           )

    refute AnalyticsCase.same?(
             AnalyticsCase.normalize({:ok, %{series: [%{value: 0.3}]}}),
             AnalyticsCase.normalize({:ok, %{series: [%{value: 0.30001}]}})
           )

    assert AnalyticsCase.normalize({:error, %Ket.Error{code: :invalid_input, message: "a"}}) ==
             {:error, :invalid_input}

    assert AnalyticsCase.normalize({:ok, [1, 2.5]}) == AnalyticsCase.normalize({:ok, [1.0, 2.5]})

    refute AnalyticsCase.normalize({:ok, %{series: [1]}}) ==
             AnalyticsCase.normalize({:ok, %{series: [2]}})
  end
end
