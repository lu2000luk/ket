defmodule Ket.Obs.LogQLTest do
  # #404 (21 §5.3.3): the parts of LogQL evaluated in Ket: the parser's literals, the pipeline stages and the metric
  # evaluation over sample points
  use ExUnit.Case, async: true

  alias Ket.Obs.LogQL.{Metrics, Parser, Pipeline}

  defp entry(line, labels \\ %{}),
    do: %{ts: 1000, ns: 1_000_000_000, line: line, labels: labels, value: nil}

  defp run(q, entries) do
    {:ok, {:log, %{stages: stages}}} = Parser.parse(q)
    Pipeline.run(entries, stages)
  end

  test "durations and byte sizes" do
    assert {:ok, 5400.0} = Parser.duration_seconds("1h30m")
    assert {:ok, 0.25} = Parser.duration_seconds("250ms")
    assert {:ok, 60.0} = Parser.duration_seconds("1m0s")
    assert :error = Parser.duration_seconds("5x")
    assert {:ok, 2000.0} = Parser.bytes("2KB")
    assert {:ok, 1536.0} = Parser.bytes("1.5KiB")
    assert :error = Parser.bytes("KB")
  end

  test "json flattens nested keys, logfmt parses quoted values, failures carry __error__" do
    assert [%{labels: %{"a_b" => "1", "c" => "x"}}] =
             run(~s({s="a"} | json), [entry(~s({"a":{"b":1},"c":"x"}))])

    assert [%{labels: %{"__error__" => "JSONParserErr"}}] =
             run(~s({s="a"} | json), [entry("not json")])

    assert [] = run(~s({s="a"} | json | __error__=""), [entry("not json")])

    assert [%{labels: %{"msg" => "slow query", "took" => "3s"}}] =
             run(~s({s="a"} | logfmt), [entry(~s(msg="slow query" took=3s))])

    assert [%{labels: %{"r" => "x"}}] =
             run(~s({s="a"} | json r="a.b"), [entry(~s({"a":{"b":"x"}}))])

    # a parsed key that collides with a stream label gets the _extracted suffix
    assert [%{labels: %{"s" => "a", "s_extracted" => "b"}}] =
             run(~s({s="a"} | json), [entry(~s({"s":"b"}), %{"s" => "a"})])
  end

  test "label filters compare strings, numbers, durations and bytes" do
    es = [entry(~s({"n":3,"d":"2s","b":"2KB"})), entry(~s({"n":1,"d":"20ms","b":"10B"}))]
    assert [_] = run(~s({s="a"} | json | n > 2), es)
    assert [_] = run(~s({s="a"} | json | d >= 1s), es)
    assert [_] = run(~s({s="a"} | json | b < 1KB), es)
    assert [_, _] = run(~s({s="a"} | json | n > 2 or d < 1s), es)
    assert [] = run(~s({s="a"} | json | n > 2 and d < 1s), es)
  end

  test "line filters, line_format, label_format, drop and keep" do
    es = [
      entry("GET /a 200", %{"svc" => "x", "pod" => "p1"}),
      entry("POST /b 500", %{"svc" => "y", "pod" => "p2"})
    ]

    assert [%{line: "POST /b 500"}] = run(~s({s="a"} |= "POST"), es)
    assert [%{line: "GET /a 200"}] = run(~s({s="a"} !~ "5[0-9]{2}"), es)
    assert [_, _] = run(~s({s="a"} |= "GET" or "POST"), es)
    assert [%{line: "x p1"}, _] = run(~s({s="a"} | line_format "{{.svc}} {{.pod}}"), es)
    assert [%{labels: %{"service" => "x"}}, _] = run(~s({s="a"} | label_format service=svc), es)
    assert [%{labels: labels}, _] = run(~s({s="a"} | drop pod), es)
    refute Map.has_key?(labels, "pod")
    assert [%{labels: %{"pod" => "p1"} = kept}, _] = run(~s({s="a"} | keep pod), es)
    assert map_size(kept) == 1
  end

  test "range functions over windows, aggregations, topk and scalar operators" do
    {:ok, {:metric, m}} = Parser.parse(~s'sum by (svc) (count_over_time({s="a"}[1m]))')
    a = %{"svc" => "a", "pod" => "1"}
    b = %{"svc" => "a", "pod" => "2"}
    pts = %{a => [{10_000, 1, 5, nil}, {70_000, 1, 5, nil}], b => [{20_000, 1, 5, nil}]}

    assert %{%{"svc" => "a"} => [{60_000, 2.0}, {120_000, 1.0}]} =
             Metrics.eval(m, pts, [60_000, 120_000])

    {:ok, {:metric, r}} = Parser.parse(~s'rate({s="a"}[1m])')
    assert %{^a => [{60_000, v}]} = Metrics.eval(r, pts, [60_000])
    assert_in_delta v, 1 / 60, 1.0e-9

    {:ok, {:metric, t}} = Parser.parse(~s'topk(1, count_over_time({s="a"}[2m]))')
    assert %{^a => [{120_000, 2.0}]} = Metrics.eval(t, pts, [120_000])

    {:ok, {:metric, g}} = Parser.parse(~s'count_over_time({s="a"}[2m]) > 1')
    assert [^a] = Map.keys(Metrics.eval(g, pts, [120_000]))

    {:ok, {:metric, v}} = Parser.parse("vector(1) + vector(1)")
    assert %{%{} => [{0, 2.0}]} = Metrics.eval(v, %{}, [0])
  end
end
