defmodule Ket.Otel.ReadGoldenTest do
  # #237 (11 §8): every otel_* read statement per analytics dialect, pinned in
  # test/support/golden/<dialect>/otel (KET_GOLDEN_UPDATE=1 rewrites them). Doris has no server in the tests (R-25),
  # so its goldens are its proof; ClickHouse and DuckDB also run the statements in Ket.Otel.ReadTest.
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Otel.{Metrics, Read, Stats}
  alias Ket.Test.Golden

  @ed {"00000000-0000-0000-0000-000000000001", "ket"}
  @from ~U[2026-11-01 10:00:00Z]
  @to ~U[2026-11-01 12:00:00Z]
  @trace "5b8efff798038103d269b633813fc60c"

  defp check(name, fun) do
    Golden.check!("otel", name, fn -> [fun.()] end)

    sql =
      Analytics.with_backend(:doris, fn ->
        Dialect.rewrite(Analytics.dialect(), fun.().sql)
      end)

    assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
           "#{inspect(name)}: no Doris equivalent"
  end

  test "trace reads" do
    full = %{
      from: @from,
      to: @to,
      service: "checkout",
      q: "cart",
      min_duration_ms: 10,
      max_duration_ms: 5000,
      errors: true,
      user_uuid: "0193f1c2-0000-7000-8000-000000000001",
      trace_id: @trace
    }

    check(:traces, fn -> Read.statement(:traces, @ed, {%{from: @from, to: @to}, nil, 50}) end)

    check(:traces_filtered, fn ->
      Read.statement(:traces, @ed, {full, {1_793_491_200_000, @trace}, 50})
    end)

    check(:histogram, fn -> Read.statement(:histogram, @ed, full) end)
    check(:services, fn -> Read.statement(:services, @ed, %{from: @from, to: @to}) end)
    check(:spans, fn -> Read.statement(:spans, @ed, {@trace, %{from: @from}}) end)
    check(:ai_requests, fn -> Read.statement(:ai_requests, @ed, @trace) end)
    check(:crashes, fn -> Read.statement(:crashes, @ed, @trace) end)
  end

  test "log search" do
    full = %{
      from: @from,
      to: @to,
      severity: 13,
      service: "checkout",
      q: "order",
      trace_id: @trace,
      span_id: "eee19b7ec3c1b174",
      user_uuid: "0193f1c2-0000-7000-8000-000000000001",
      attributes: [{"reason", "declined"}]
    }

    check(:logs, fn -> Read.statement(:logs, @ed, {%{from: @from, to: @to}, nil, 100}) end)

    check(:logs_filtered, fn ->
      Read.statement(:logs, @ed, {full, {1_793_491_200_000, 42}, 100})
    end)
  end

  test "dashboard tile aggregates (#410)" do
    traces = %{
      from: @from,
      to: @to,
      service: "checkout",
      name: "POST /cart",
      errors: true,
      min_duration_ms: 10
    }

    check(:traces_slowest, fn ->
      Read.statement(:traces, @ed, {Map.put(traces, :order, :slowest), nil, 20})
    end)

    check(:red, fn -> Stats.statement(:red, @ed, {%{from: @from, to: @to}, 60_000}) end)

    check(:red_by_service, fn ->
      Stats.statement(:red, @ed, {Map.put(traces, :breakdown, :service), 60_000})
    end)

    check(:red_totals, fn -> Stats.statement(:red, @ed, {traces, nil}) end)

    check(:log_volume, fn ->
      Stats.statement(
        :log_volume,
        @ed,
        {%{
           from: @from,
           to: @to,
           severity: 13,
           service: "checkout",
           q: "order",
           breakdown: :severity
         }, 300_000}
      )
    end)

    check(:log_volume_by_service, fn ->
      Stats.statement(:log_volume, @ed, {%{from: @from, to: @to, breakdown: :service}, 60_000})
    end)

    check(:web_vitals, fn ->
      Stats.statement(:web_vitals, @ed, %{
        from: @from,
        to: @to,
        page: "/pricing",
        device: "mobile",
        country: "DE"
      })
    end)
  end

  test "metric reads" do
    check(:names, fn -> Metrics.statement(:names, @ed, %{since: @from, q: "http"}) end)
    check(:keys, fn -> Metrics.statement(:keys, @ed, %{since: @from, q: nil}) end)

    {:ok, spec} =
      Metrics.check(%{
        "name" => "http.server.requests",
        "group_by" => "http.route",
        "filters" => [
          %{"key" => "service.name", "value" => "checkout"},
          %{"key" => "method", "value" => "GET"}
        ],
        "from" => @from,
        "to" => @to
      })

    check(:shape, fn -> Metrics.statement(:shape, @ed, spec) end)

    for agg <- Metrics.aggregations(), kind <- ["gauge", "histogram"], temporality <- [1, 2] do
      s = Map.merge(spec, %{aggregation: agg, kind: kind, temporality: temporality})
      check({:query, agg, kind, temporality}, fn -> Metrics.statement(:query, @ed, s) end)
    end
  end

  test "metric specs are checked" do
    base = %{"name" => "m", "from" => @from, "to" => @to}
    assert {:ok, %{aggregation: "avg", interval: "minute"}} = Metrics.check(base)
    assert {:ok, %{interval: "day"}} = Metrics.check(%{base | "from" => ~U[2026-01-01 00:00:00Z]})
    # a stored interval too fine for the window is coarsened
    assert {:ok, %{interval: "day"}} =
             Metrics.check(
               Map.merge(base, %{"interval" => "minute", "from" => ~U[2026-01-01 00:00:00Z]})
             )

    assert {:error, _} = Metrics.check(Map.put(base, "aggregation", "median"))
    assert {:error, _} = Metrics.check(Map.put(base, "filters", [%{"key" => 1}]))
    assert {:error, _} = Metrics.check(%{base | "to" => @from})
    assert {:error, _} = Metrics.check(Map.delete(base, "name"))
  end
end
