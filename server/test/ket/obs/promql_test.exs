defmodule Ket.Obs.PromQLTest do
  # #405 (21 §5.3.4): the PromQL subset parses (every supported construct) or is a 400 naming the construct, and
  # evaluates with Prometheus's semantics over in-memory series; otel_metrics rows become Prometheus series
  # (histogram buckets, exponential histograms as classic buckets, summaries, delta to cumulative).
  use ExUnit.Case, async: true

  alias Ket.Obs.PromQL
  alias Ket.Obs.PromQL.{Compile, Eval, Num, Parser, Series}
  alias Ket.Test.PromQLCases, as: Cases

  describe "parser" do
    test "every supported construct parses" do
      for q <- Cases.supported() do
        assert {:ok, _} = Parser.parse(q), q
      end
    end

    test "every unsupported construct is a 400 naming it" do
      for {q, what} <- Cases.unsupported() do
        assert {:error, %Ket.Error{code: :invalid_input, details: %{unsupported: ^what}}} =
                 Parser.parse(q),
               q
      end
    end

    test "syntax and type errors" do
      for q <- [
            "",
            "rate(x)",
            "sum(x[5m])",
            "1 > 2",
            "x + ",
            ~s({job=""}),
            "x and 1",
            "unknown_fn(x)",
            "(x)[5m]",
            ~s|x{a=~"(?=y)"}|,
            "x offset 1m offset 2m",
            ~s("a" + 1),
            "topk(x)"
          ] do
        assert {:error, %Ket.Error{code: :invalid_input}} = Parser.parse(q), q
      end
    end

    test "precedence and literals" do
      assert {:ok, {:bin, "+", {:num, 1.0}, {:bin, "*", _, _, _}, _}} = Parser.parse("1 + 2 * 3")
      assert {:ok, {:neg, {:bin, "^", _, _, _}}} = Parser.parse("-2 ^ 2")
      assert {:ok, {:bin, "^", _, {:bin, "^", _, _, _}, _}} = Parser.parse("2 ^ 3 ^ 2")
      assert {:ok, {:num, :inf}} = Parser.parse("Inf")
      assert {:ok, {:num, 255.0}} = Parser.parse("0xff")
      assert {:ok, {:range, {:sel, %{name: "x"}}, 5_400_000}} = Parser.parse("x[1h30m]")
      assert {:ok, {:sel, %{name: "x", offset: 300_000}}} = Parser.parse("x offset 5m # comment")
    end
  end

  # ---- evaluation over in-memory series ----

  defp series(labels, points),
    do: %{
      labels: labels,
      samples: points |> Enum.map(fn {t, v} -> {t, v * 1.0} end) |> List.to_tuple()
    }

  # x{job="a"}: a counter at 1/s, every 15 s from 0 to 600 s; x{job="b"} at 2/s
  defp counters do
    [
      series(%{"__name__" => "x", "job" => "a"}, for(i <- 0..40, do: {i * 15_000, i * 15})),
      series(%{"__name__" => "x", "job" => "b"}, for(i <- 0..40, do: {i * 15_000, i * 30})),
      series(%{"__name__" => "y", "job" => "a"}, [{300_000, 10}]),
      series(%{"__name__" => "y", "job" => "b"}, [{300_000, 0}]),
      series(%{"__name__" => "h", "le" => "10"}, [{300_000, 1}]),
      series(%{"__name__" => "h", "le" => "50"}, [{300_000, 4}]),
      series(%{"__name__" => "h", "le" => "+Inf"}, [{300_000, 6}]),
      series(%{"__name__" => "reset", "job" => "a"}, [
        {0, 10},
        {15_000, 20},
        {30_000, 30},
        {45_000, 5}
      ])
    ]
  end

  defp data(ast, all) do
    for node <- Parser.selectors(ast), into: %{} do
      {name, matchers} = Eval.key(node)
      ms = if name, do: [{"__name__", "=", name} | matchers], else: matchers
      {:ok, compiled} = Compile.compiled(ms)
      {Eval.key(node), Enum.filter(all, &Compile.matches?(&1.labels, compiled))}
    end
  end

  defp instant(q, t \\ 300_000, all \\ counters()) do
    {:ok, ast} = Parser.parse(q)
    Eval.instant(ast, t, %{data: data(ast, all), lookback: 300_000, start: t, end: t})
  end

  defp values(q, t \\ 300_000) do
    {:ok, %{result_type: "vector", result: result}} = instant(q, t)
    Map.new(result, fn %{metric: m, value: [_t, v]} -> {m, round9(v)} end)
  end

  # extrapolation leaves float noise (0.9999999999999999, as Prometheus prints it)
  defp round9(v) do
    case Num.parse(v) do
      f when is_float(f) -> Num.format(Float.round(f, 9))
      _ -> v
    end
  end

  defp scalar(q) do
    {:ok, %{result_type: "scalar", result: [_t, v]}} = instant(q)
    v
  end

  test "scalars and IEEE specials" do
    assert scalar("1 + 1") == "2"
    assert scalar("2 ^ 10") == "1024"
    assert scalar("-2 ^ 2") == "-4"
    assert scalar("1 / 0") == "+Inf"
    assert scalar("-1 / 0") == "-Inf"
    assert scalar("0 / 0") == "NaN"
    assert scalar("Inf - Inf") == "NaN"
    assert scalar("7 % 3") == "1"
    assert scalar("1 > bool 2") == "0"
    assert scalar("NaN == bool NaN") == "0"
    assert scalar("time()") == "300"
    assert scalar("scalar(y{job=\"a\"})") == "10"
    assert scalar("scalar(y)") == "NaN"
    assert {:ok, %{result_type: "string", result: [300, "hi"]}} = instant(~s("hi"))
  end

  test "selectors, lookback, offset and @" do
    assert values(~s(x{job="a"})) == %{%{"__name__" => "x", "job" => "a"} => "300"}
    assert values(~s(x{job="a"} offset 1m)) == %{%{"__name__" => "x", "job" => "a"} => "240"}
    assert values(~s(x{job="a"} @ 30)) == %{%{"__name__" => "x", "job" => "a"} => "30"}
    # the newest sample is 600 s; at 1000 s it is older than the 5 min lookback
    assert values(~s(x{job="a"}), 1_000_000) == %{}
    assert values(~s(x{job="a"}), 800_000) == %{%{"__name__" => "x", "job" => "a"} => "600"}

    {:ok, %{result_type: "matrix", result: [%{values: vals}]}} = instant(~s(x{job="a"}[1m]))
    assert vals == [[255, "255"], [270, "270"], [285, "285"], [300, "300"]]
  end

  test "rate, increase, irate, delta, resets, changes, deriv" do
    assert values(~s|rate(x{job="a"}[5m])|) == %{%{"job" => "a"} => "1"}
    assert values(~s|increase(x{job="a"}[5m])|) == %{%{"job" => "a"} => "300"}
    assert values(~s{irate(x[5m])}) == %{%{"job" => "a"} => "1", %{"job" => "b"} => "2"}
    assert values(~s|deriv(x{job="b"}[5m])|) == %{%{"job" => "b"} => "2"}
    assert values(~s{resets(reset[5m])}, 60_000) == %{%{"job" => "a"} => "1"}
    assert values(~s{changes(reset[5m])}, 60_000) == %{%{"job" => "a"} => "3"}
    # the reset is corrected: 10 → 30, then 5 counts from 0
    assert values(~s{increase(reset[1m])}, 45_000) |> Map.values() |> hd() |> Num.parse() > 25.0
    assert values(~s|delta(x{job="a"}[5m])|) == %{%{"job" => "a"} => "300"}
  end

  test "_over_time functions" do
    v = fn f -> values(~s|#{f}(x{job="a"}[1m])|) |> Map.values() |> hd() end
    assert v.("avg_over_time") == "277.5"
    assert v.("min_over_time") == "255"
    assert v.("max_over_time") == "300"
    assert v.("sum_over_time") == "1110"
    assert v.("count_over_time") == "4"
    assert v.("last_over_time") == "300"
    assert v.("present_over_time") == "1"
    assert values(~s|quantile_over_time(0.5, x{job="a"}[1m])|) |> Map.values() == ["277.5"]

    assert values(~s|last_over_time(x{job="a"}[1m])|) |> Map.keys() == [
             %{"__name__" => "x", "job" => "a"}
           ]
  end

  test "aggregations" do
    assert values("sum(x)") == %{%{} => "900"}
    assert values("sum by (job) (x)") == %{%{"job" => "a"} => "300", %{"job" => "b"} => "600"}
    assert values("avg without (job) (x)") == %{%{} => "450"}
    assert values("max(x)") == %{%{} => "600"}
    assert values("count(x)") == %{%{} => "2"}
    assert values("stddev(x)") == %{%{} => "150"}
    assert values("quantile(0.5, x)") == %{%{} => "450"}
    assert values("group(x)") == %{%{} => "1"}

    assert {:ok, %{result: [%{metric: %{"job" => "b"}}]}} = instant("topk(1, x)")
    assert {:ok, %{result: [%{metric: %{"job" => "a"}}]}} = instant("bottomk(1, x)")

    assert values(~s{count_values("v", y)}) == %{%{"v" => "10"} => "1", %{"v" => "0"} => "1"}
  end

  test "binary operators, matching and set operators" do
    assert values("x * 2") == %{%{"job" => "a"} => "600", %{"job" => "b"} => "1200"}
    assert values("x > 400") == %{%{"__name__" => "x", "job" => "b"} => "600"}
    assert values("x > bool 400") == %{%{"job" => "a"} => "0", %{"job" => "b"} => "1"}
    assert values("x / y") == %{%{"job" => "a"} => "30", %{"job" => "b"} => "+Inf"}
    assert values("x - on(job) y") == %{%{"job" => "a"} => "290", %{"job" => "b"} => "600"}
    assert values("x and y > 5") == %{%{"__name__" => "x", "job" => "a"} => "300"}
    assert values("x unless y > 5") == %{%{"__name__" => "x", "job" => "b"} => "600"}
    assert map_size(values("x or y")) == 2
    assert map_size(values("x or on() y")) == 2
    assert map_size(values(~s(y or x{job="z"}))) == 2

    # two series with the same labels once the name is dropped
    assert {:error, %Ket.Error{status: 422}} = instant(~s/abs({__name__=~"x|y"})/)
    # many-to-one needs group_left
    assert {:error, %Ket.Error{status: 422}} = instant("x + on() y")
  end

  test "functions" do
    assert values("histogram_quantile(0.5, h)")
           |> Map.values()
           |> hd()
           |> Num.parse()
           |> Float.round(4) ==
             36.6667

    assert values("histogram_quantile(1, h)") == %{%{} => "50"}
    assert values("histogram_quantile(2, h)") == %{%{} => "+Inf"}
    assert values(~s|abs(y{job="a"} - 20)|) == %{%{"job" => "a"} => "10"}
    assert values(~s|round(y{job="a"} / 3, 0.5)|) == %{%{"job" => "a"} => "3.5"}
    assert values(~s{clamp(x, 400, 500)}) == %{%{"job" => "a"} => "400", %{"job" => "b"} => "500"}
    assert values(~s{clamp_max(x, 400)}) == %{%{"job" => "a"} => "300", %{"job" => "b"} => "400"}
    assert values("vector(3)") == %{%{} => "3"}

    assert values(~s|label_join(y{job="a"}, "dst", "-", "__name__", "job")|) ==
             %{%{"__name__" => "y", "job" => "a", "dst" => "y-a"} => "10"}

    assert values(~s|label_replace(y{job="a"}, "j", "J$1", "job", "(.*)")|) ==
             %{%{"__name__" => "y", "job" => "a", "j" => "Ja"} => "10"}

    assert values(~s|absent(nope{job="a"})|) == %{%{"job" => "a"} => "1"}
    assert values("absent(x)") == %{}
    assert values(~s|timestamp(y{job="a"})|) == %{%{"job" => "a"} => "300"}
    assert values("minute(vector(3600 * 25 + 120))") == %{%{} => "2"}
    assert values("day_of_week(vector(0))") == %{%{} => "4"}

    {:ok, %{result: sorted}} = instant("sort_desc(x)")
    assert Enum.map(sorted, & &1.metric["job"]) == ["b", "a"]
  end

  test "a range query evaluates every step" do
    {:ok, ast} = Parser.parse(~s|rate(x{job="a"}[1m])|)
    ctx = %{data: data(ast, counters()), lookback: 300_000, start: 120_000, end: 240_000}

    assert {:ok, %{result_type: "matrix", result: [%{metric: %{"job" => "a"}, values: vals}]}} =
             Eval.range(ast, 120_000, 240_000, 60_000, ctx)

    assert Enum.map(vals, fn [t, v] -> [t, round9(v)] end) == [[120, "1"], [180, "1"], [240, "1"]]
  end

  test "a series' own :lookback widens only that series (KRM rollups), not the others" do
    old = %{"__name__" => "z", "job" => "otel"}
    krm = %{"__name__" => "z", "job" => "krm"}

    all = [
      series(old, [{0, 1}]),
      Map.put(series(krm, [{0, 2}]), :lookback, 3_600_000)
    ]

    # 30 min after the last sample: past the 5 min lookback, inside the KRM series' 1 h one
    {:ok, %{result: result}} = instant("z", 1_800_000, all)
    assert Enum.map(result, & &1.metric["job"]) == ["krm"]

    {:ok, %{result: ts}} = instant("timestamp(z)", 1_800_000, all)
    assert Enum.map(ts, & &1.metric["job"]) == ["krm"]
  end

  # ---- rows to series ----

  # a row as the :samples statement reads it
  defp row(name, hash, kind, t, fields) do
    base = %{
      temporality: 2,
      monotonic: 0,
      value: 0.0,
      count: 0,
      sum: 0.0,
      bounds: [],
      counts: [],
      scale: 0,
      zero: 0,
      offset: 0,
      neg_offset: 0,
      neg_counts: [],
      quantiles: [],
      qvalues: []
    }

    f = Map.merge(base, fields)

    [
      name,
      hash,
      "checkout",
      ["http.route", "enduser.id"],
      ["/cart", "u1"],
      t,
      kind,
      f.temporality,
      f.monotonic,
      f.value,
      f.count,
      f.sum,
      f.bounds,
      f.counts,
      f.scale,
      f.zero,
      f.offset,
      f.neg_offset,
      f.neg_counts,
      f.quantiles,
      f.qvalues
    ]
  end

  defp expand(rows, catalog, opts \\ []) do
    families = Compile.families(catalog)
    parts = Enum.group_by(families, & &1.otel, &{&1.prom, &1.part})
    Series.expand(rows, parts, [], opts)
  end

  defp at(series, labels) do
    s = Enum.find(series, &(Map.take(&1.labels, Map.keys(labels)) == labels))
    s && Tuple.to_list(s.samples)
  end

  test "a delta histogram is cumulative buckets, _sum and _count" do
    hist = %{temporality: 1, count: 6, sum: 151.5, bounds: [10.0, 50.0], counts: [1, 3, 2]}

    series =
      expand(
        [
          row("http.server.duration", "1", "histogram", 60_000, hist),
          row("http.server.duration", "1", "histogram", 120_000, hist)
        ],
        [["http.server.duration", "histogram", "ms", 0, 1]]
      )

    b = "http_server_duration_milliseconds_bucket"
    assert at(series, %{"__name__" => b, "le" => "10"}) == [{60_000, 1.0}, {120_000, 2.0}]
    assert at(series, %{"__name__" => b, "le" => "50"}) == [{60_000, 4.0}, {120_000, 8.0}]
    assert at(series, %{"__name__" => b, "le" => "+Inf"}) == [{60_000, 6.0}, {120_000, 12.0}]

    assert at(series, %{"__name__" => "http_server_duration_milliseconds_sum"}) == [
             {60_000, 151.5},
             {120_000, 303.0}
           ]

    assert at(series, %{"__name__" => "http_server_duration_milliseconds_count"}) == [
             {60_000, 6.0},
             {120_000, 12.0}
           ]

    assert %{"job" => "checkout", "http_route" => "/cart", "enduser_id" => "u1"} =
             hd(series).labels
  end

  test "an exponential histogram becomes classic buckets at its bounds" do
    exp = %{
      count: 5,
      sum: 3.5,
      scale: 3,
      zero: 1,
      offset: -2,
      counts: [1, 2],
      neg_offset: 1,
      neg_counts: [1]
    }

    series =
      expand([row("queue.latency", "2", "exp_histogram", 0, exp)], [
        ["queue.latency", "exp_histogram", "s", 0, 2]
      ])

    buckets =
      series
      |> Enum.filter(&(&1.labels["__name__"] == "queue_latency_seconds_bucket"))
      |> Enum.map(fn s -> {Num.parse(s.labels["le"]), s.samples |> elem(0) |> elem(1)} end)
      |> Enum.sort_by(fn {le, _} -> Num.sort_key(le) end)

    base = :math.pow(2, 1 / 8)
    assert [{neg, 1.0}, {+0.0, 2.0}, {low, 3.0}, {1.0, 5.0}, {:inf, 5.0}] = buckets
    assert_in_delta neg, -base, 1.0e-9
    assert_in_delta low, 1 / base, 1.0e-9
  end

  test "summaries, counters from deltas and masking" do
    summary = %{count: 10, sum: 55.0, quantiles: [0.5, 0.99], qvalues: [4.0, 20.0]}

    series =
      expand([row("gc.pause", "3", "summary", 0, summary)], [["gc.pause", "summary", "ms", 0, 0]])

    assert at(series, %{"quantile" => "0.99"}) == [{0, 20.0}]
    assert at(series, %{"__name__" => "gc_pause_milliseconds_count"}) == [{0, 10.0}]

    delta = %{temporality: 1, monotonic: 1, value: 5.0}

    series =
      expand(
        [row("jobs", "4", "sum", 0, delta), row("jobs", "4", "sum", 15_000, delta)],
        [["jobs", "sum", "", 1, 1]],
        masked: MapSet.new(["enduser.id"])
      )

    assert [
             %{
               labels: %{"__name__" => "jobs_total", "enduser_id" => "[masked]"},
               samples: {{0, 5.0}, {15_000, 10.0}}
             }
           ] =
             series
  end

  test "values format like Prometheus" do
    assert Num.format(1.0) == "1"
    assert Num.format(0.25) == "0.25"
    assert Num.format(:nan) == "NaN"
    assert Num.format(:ninf) == "-Inf"
    assert Num.parse("+Inf") == :inf
    assert Num.calc("*", 1.0e308, 10.0) == :inf
    assert Num.cmp("!=", :nan, :nan)
  end

  describe "request limits" do
    @day 86_400_000
    @params %{time: 400 * @day, lookback: 300_000, max_range_ms: 30 * @day}

    # the limits are checked before the env is resolved: a query within them fails on the bad env id
    defp err(q, params \\ @params) do
      assert {:error, %Ket.Error{} = e} = PromQL.query("env_bad", q, params)
      {e.code, e.message}
    end

    test "offset, @ and range selectors may not reach beyond max_range_ms" do
      for q <- ["increase(x[3650d])", "x + x @ 0", "x + x offset 5y"] do
        assert {:invalid_input, msg} = err(q)
        assert msg =~ "reach more than 30 days"
      end

      assert {:invalid_id, _} = err("rate(x[29d]) + x offset 1d")
      assert {:invalid_id, _} = err("increase(x[3650d])", Map.delete(@params, :max_range_ms))
    end

    test "at most 50 distinct selectors" do
      assert {:invalid_input, msg} = err(Enum.map_join(1..51, " or ", &~s(a{x="#{&1}"})))
      assert msg =~ "more than 50 distinct selectors"
      assert {:invalid_id, _} = err(Enum.map_join(1..50, " or ", &~s(a{x="#{&1}"})))
    end
  end
end
