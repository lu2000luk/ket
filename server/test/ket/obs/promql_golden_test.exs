defmodule Ket.Obs.PromQLGoldenTest do
  # #405 (21 §5.3.4, 11 §8): the statements every PromQL construct of the subset reads with, per analytics dialect,
  # pinned in test/support/golden/<dialect>/obs (KET_GOLDEN_UPDATE=1 rewrites them). Doris has no server in the
  # tests (R-25): its goldens and the Compat check are its proof; ClickHouse and DuckDB also run them in
  # KetWeb.ObsPrometheusTest.
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Obs.PromQL.{Compile, Eval, Parser}
  alias Ket.Test.Golden
  alias Ket.Test.PromQLCases, as: Cases

  @ed {"00000000-0000-0000-0000-000000000001", "ket"}
  @window %{from: 1_793_491_200_000, to: 1_793_498_400_000}
  @catalog [
    ["http.server.requests", "sum", "{request}", 1, 2],
    ["http.server.duration", "histogram", "ms", 0, 1],
    ["process.cpu.utilization", "gauge", "1", 0, 0],
    ["queue.latency", "exp_histogram", "s", 0, 2],
    ["gc.pause", "summary", "ms", 0, 0]
  ]
  @keys ["http.route", "cpu", "http_route", "enduser.id"]

  defp check(name, fun) do
    Golden.check!("obs", name, fn -> List.wrap(fun.()) end)

    for stmt <- Analytics.with_backend(:doris, fn -> List.wrap(fun.()) end) do
      sql =
        Analytics.with_backend(:doris, fn -> Dialect.rewrite(Analytics.dialect(), stmt.sql) end)

      assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
             "#{inspect(name)}: no Doris equivalent"
    end
  end

  defp plans(q) do
    {:ok, ast} = Parser.parse(q)
    families = Compile.families(@catalog)

    ast
    |> Parser.selectors()
    |> Enum.uniq_by(&Eval.key/1)
    |> Enum.map(fn node ->
      {name, matchers} = Eval.key(node)
      {:ok, plan} = Compile.plan(%{name: name, matchers: matchers}, families, @keys)
      plan
    end)
  end

  test "every supported construct: the samples statements of its selectors" do
    for q <- Cases.supported() do
      check({:promql, q}, fn ->
        for plan <- plans(q), do: Compile.statement(:samples, @ed, {plan, @window, 1_000_001})
      end)
    end
  end

  test "catalog, keys and series" do
    check({:promql, :catalog}, fn -> Compile.statement(:catalog, @ed, @window) end)

    check({:promql, :keys}, fn ->
      Compile.statement(:keys, @ed, {["http.server.requests", "gc.pause"], @window})
    end)

    check({:promql, :series}, fn ->
      [plan] = plans(~s(http_server_requests_total{http_route=~"/c.*", job="checkout"}))
      Compile.statement(:series, @ed, {plan, @window, 10_001})
    end)
  end

  test "names follow the OpenTelemetry to Prometheus rules" do
    names = @catalog |> Compile.families() |> Enum.map(&{&1.prom, &1.part, &1.type})

    assert names == [
             {"http_server_requests_total", :value, "counter"},
             {"http_server_duration_milliseconds_bucket", :bucket, "histogram"},
             {"http_server_duration_milliseconds_sum", :sum, "histogram"},
             {"http_server_duration_milliseconds_count", :count, "histogram"},
             {"process_cpu_utilization_ratio", :value, "gauge"},
             {"queue_latency_seconds_bucket", :bucket, "histogram"},
             {"queue_latency_seconds_sum", :sum, "histogram"},
             {"queue_latency_seconds_count", :count, "histogram"},
             {"gc_pause_milliseconds", :quantile, "summary"},
             {"gc_pause_milliseconds_sum", :sum, "summary"},
             {"gc_pause_milliseconds_count", :count, "summary"}
           ]

    assert Compile.unit_suffix("By/s", "gauge") == "bytes_per_second"
    assert Compile.unit_suffix("{packet}/s", "sum") == "per_second"
    assert Compile.unit_suffix("%", "gauge") == "percent"
    assert [%{prom: "jobs_done_total"}] = Compile.families([["jobs.done.total", "sum", "", 1, 2]])
    assert [%{prom: "x_seconds"}] = Compile.families([["x_seconds", "gauge", "s", 0, 0]])
    assert Compile.label_name("http.route") == "http_route"
    assert Compile.label_name("1st.try") == "_1st_try"
  end

  test "matching attribute labels: both spellings, the first with a value wins" do
    [plan] = plans(~s(http_server_requests_total{http_route="/cart"}))
    assert plan.names == ["http.server.requests"]
    assert plan.params |> Map.values() |> Enum.sort() == ["/cart", "http.route", "http_route"]
    [cond] = plan.conds
    assert cond =~ "if("
  end

  test "a matcher on a masked attribute is forbidden" do
    families = Compile.families(@catalog)
    sel = %{name: "http_server_requests_total", matchers: [{"enduser_id", "=", "u1"}]}

    assert {:error, %Ket.Error{code: :forbidden}} =
             Compile.plan(sel, families, @keys, masked: MapSet.new(["enduser.id"]))

    assert {:ok, _} = Compile.plan(sel, families, @keys)
  end
end
