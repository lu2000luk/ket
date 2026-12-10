defmodule Ket.Obs.ProductMetricsGoldenTest do
  # #406 (21 §5.4, 11 §8): the statement of every product metric source and measure per analytics dialect, pinned in
  # test/support/golden/<dialect>/product_metrics (KET_GOLDEN_UPDATE=1 rewrites them). Doris has no server in the
  # tests (R-25), so its goldens and the compat check are its proof; ClickHouse and DuckDB also run the statements
  # in Ket.Obs.ProductMetricsTest.
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Obs.ProductMetrics.Sources
  alias Ket.Test.Golden

  @ed {"00000000-0000-0000-0000-000000000001", "ket"}
  @window {1_796_000_000_000, 1_796_000_060_000}

  @metrics [
    {"events", "count", ["event", "platform"], %{"event" => "sign*"}},
    {"events", "unique_users", ["country"], %{"filters" => %{"prop.plan" => "pro"}}},
    {"events", "sum", ["prop.plan"], %{"event" => "purchase", "property" => "amount"}},
    {"events", "histogram", [],
     %{"event" => "purchase", "property" => "amount", "buckets" => [1, 10, 100]}},
    {"ai", "requests", ["model", "status_class"], %{}},
    {"ai", "errors", ["provider"], %{"filters" => %{"alias" => "fast*"}}},
    {"ai", "tokens", ["alias"], %{}},
    {"ai", "input_tokens", [], %{}},
    {"ai", "output_tokens", [], %{}},
    {"ai", "cost", ["key"], %{}},
    {"ai", "cache_hits", [], %{}},
    {"ai", "latency", ["model"], %{}},
    {"ai", "ttft", [], %{}},
    {"flags", "evaluations", ["flag", "variant", "source"], %{}},
    {"flags", "exposures", ["flag"], %{}},
    {"flags", "exposed_users", ["flag", "variant"], %{}},
    {"crashes", "occurrences", ["platform", "level", "handled"], %{}},
    {"crashes", "users", ["release"], %{}},
    {"feedback", "responses", ["source"], %{}},
    {"feedback", "nps", [], %{}},
    {"feedback", "csat", ["question"], %{}},
    {"revenue", "revenue", ["provider", "plan"], %{}},
    {"revenue", "refunds", ["currency"], %{}},
    {"revenue", "payments", ["country", "platform"], %{}},
    {"scripts", "invocations", ["script", "hook"], %{}},
    {"scripts", "errors", ["status"], %{"filters" => %{"hook" => "event.*"}}},
    {"scripts", "duration", ["runtime", "hook_class"], %{}},
    {"requests", "requests", ["type", "route", "status_class"], %{}},
    {"requests", "errors", ["method"], %{}},
    {"requests", "duration", ["keep_reason"], %{}},
    {"users", "active", ["platform", "country"], %{"window_s" => 604_800}}
  ]

  test "every source and measure on every dialect" do
    for {source, measure, labels, params} <- @metrics do
      assert {:ok, _} = Sources.validate(source, measure, nil, labels, params)
      metric = %{source: source, measure: measure, labels: labels, params: params}

      Golden.check!("product_metrics", {source, measure, labels, params}, fn ->
        stmt = Sources.statement(metric, @ed, @window)
        [%{sql: stmt.sql, params: stmt.params, settings: []}]
      end)

      sql =
        Analytics.with_backend(:doris, fn ->
          Dialect.rewrite(Analytics.dialect(), Sources.statement(metric, @ed, @window).sql)
        end)

      assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
             "#{source}.#{measure}: no Doris equivalent"
    end
  end

  test "labels whose Prometheus names collide are refused" do
    assert {:error, "labels repeat" <> _} =
             Sources.validate("events", "count", nil, ["prop.a.b", "prop.a_b"], %{})

    assert {:ok, _} = Sources.validate("events", "count", nil, ["prop.a.b", "prop.ab"], %{})
  end

  test "every catalog measure has a golden case" do
    covered = MapSet.new(@metrics, fn {s, m, _, _} -> {s, m} end)

    for s <- Sources.catalog(), s.key != "insight", m <- s.measures do
      assert MapSet.member?(covered, {s.key, m.key}), "#{s.key}.#{m.key} has no golden"
    end
  end
end
