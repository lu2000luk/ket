defmodule Ket.LiveTest do
  # #558 (26 §16.1): the live subscription registry. No fold without subscribers (the counter), folds only for the
  # subscribed env, metric and matchers, ticks to the subscriber, the per-env cap, partials folded on two nodes merge
  # to the single-node reference. The registry and its server are node-global: not async.
  use ExUnit.Case, async: false

  alias Ket.Live
  alias Ket.Live.{Agg, Server, Spec}

  setup do
    Application.put_env(:ket, Live, tick_ms: 10)
    on_exit(fn -> Application.delete_env(:ket, Live) end)
    %{env: "env_" <> Integer.to_string(System.unique_integer([:positive]))}
  end

  defp mid, do: <<System.unique_integer([:positive])::128>>

  defp sample(metric, ts, v, mid, labels \\ %{}),
    do:
      {:krm_sample,
       %{metric: metric, ts: ts, value: v, labels: labels, monitor_id: mid, series_hash: 1}}

  defp otel(name, ts, v, attrs),
    do:
      {:otel_metric,
       %{name: name, ts: ts, kind: "gauge", value: v, attrs: attrs, service_name: "api"}}

  defp sub!(attrs, step \\ 1) do
    {:ok, sub} = Spec.check(Map.merge(%{"id" => "t1", "source" => "krm"}, attrs), step)
    sub
  end

  # the scope's join and leave notices reach the server before :pg returns; this waits until it handled them
  defp sync, do: :sys.get_state(Server)

  test "no subscribers: publishing folds nothing and sends nothing", c do
    before = Live.folded()
    Live.publish(c.env, for(i <- 1..100, do: sample("system.uptime", i, i * 1.0, mid())))
    refute Live.active?(c.env)
    assert Live.folded() == before

    # a subscription in another env does not make this one active
    {:ok, _g} = Live.subscribe(c.env <> "x", sub!(%{"metric" => "system.uptime"}))
    sync()
    Live.publish(c.env, [sample("system.uptime", 1, 1.0, mid())])
    assert Live.folded() == before
    refute_receive {:ket_live, _, _}, 50
  end

  test "a subscriber gets the folded partials of its metric and matchers", c do
    m1 = mid()
    m2 = mid()
    k1 = Ket.ID.encode("krm", m1)

    sub =
      sub!(%{
        "metric" => "system.cpu.load_average.1m",
        "matchers" => [["monitor", "=", k1]],
        "by" => ["monitor"]
      })

    {:ok, group} = Live.subscribe(c.env, sub)
    sync()
    assert Live.active?(c.env)
    before = Live.folded()

    Live.publish(c.env, [
      sample("system.cpu.load_average.1m", 1_000, 0.5, m1),
      sample("system.cpu.load_average.1m", 1_500, 1.5, m1),
      sample("system.cpu.load_average.1m", 1_200, 9.0, m2),
      sample("system.memory.utilization", 1_200, 0.3, m1),
      otel("system.cpu.load_average.1m", 1_000, 7.0, %{})
    ])

    assert_receive {:ket_live, ^group, deltas}, 1_000
    assert Live.folded() - before == 2
    assert [%{labels: %{"monitor" => ^k1}, points: [[1_000, 1.0]]}] = Agg.series(deltas, "avg")
    assert [%{points: [[1_000, 1.5]]}] = Agg.series(deltas, "last")

    Live.unsubscribe(group)
    sync()
    refute Live.active?(c.env)
  end

  test "OTel metrics fold by attributes and service", c do
    sub =
      sub!(%{
        "source" => "otel",
        "metric" => "http.server.active_requests",
        "matchers" => [["route", "=~", "/a|/b"]],
        "by" => ["service.name"],
        "agg" => "sum"
      })

    {:ok, group} = Live.subscribe(c.env, sub)
    sync()

    Live.publish(c.env, [
      otel("http.server.active_requests", 2_000, 3.0, %{"route" => "/a"}),
      otel("http.server.active_requests", 2_100, 4.0, %{"route" => "/b"}),
      otel("http.server.active_requests", 2_200, 5.0, %{"route" => "/c"})
    ])

    assert_receive {:ket_live, ^group, deltas}, 1_000

    assert [%{labels: %{"service.name" => "api"}, points: [[2_000, 7.0]]}] =
             Agg.series(deltas, "sum")
  end

  test "at most max_per_env subscriptions per env", c do
    Application.put_env(:ket, Live, tick_ms: 10, max_per_env: 2)

    for m <- ~w(a b), do: {:ok, _} = Live.subscribe(c.env, sub!(%{"metric" => m}))
    assert {:error, %{code: :tail_limit}} = Live.subscribe(c.env, sub!(%{"metric" => "c"}))
  end

  test "specs: alternatives, not patterns; unknown sources and aggregations refused" do
    assert {:ok, %{spec: %{matchers: [{"monitor", :in, ["krm_a", "krm_b"]}]}}} =
             Spec.check(
               %{
                 "id" => "t",
                 "source" => "krm",
                 "metric" => "m",
                 "matchers" => [["monitor", "=~", "krm_b|krm_a"]]
               },
               5
             )

    assert {:error, %{code: :invalid_input}} =
             Spec.check(
               %{
                 "id" => "t",
                 "source" => "krm",
                 "metric" => "m",
                 "matchers" => [["x", "=~", "web.*"]]
               },
               5
             )

    assert {:error, _} = Spec.check(%{"id" => "t", "source" => "prom", "metric" => "m"}, 5)

    assert {:error, _} =
             Spec.check(%{"id" => "t", "source" => "krm", "metric" => "m", "agg" => "rate"}, 5)

    assert {:error, _} = Spec.check(%{"id" => "a b", "source" => "krm", "metric" => "m"}, 5)

    {:ok, s} =
      Spec.check(
        %{"id" => "t", "source" => "krm", "metric" => "m", "matchers" => [["env", "!=", "dev"]]},
        5
      )

    assert Spec.matches?(s.spec.matchers, %{"env" => "prod"})
    assert Spec.matches?(s.spec.matchers, %{})
    refute Spec.matches?(s.spec.matchers, %{"env" => "dev"})
  end

  test "partials folded on two nodes merge to the single-node reference" do
    spec = %{step_ms: 5_000, by: ["monitor"], p95: true}

    points =
      for i <- 0..499 do
        {1_000_000 + i * 97, :math.sin(i) * 50 + 60,
         %{"monitor" => "krm_#{rem(i, 3)}", "cpu" => "#{rem(i, 4)}"}}
      end

    reference = Agg.fold(points, spec)
    {a, b} = Enum.split_with(points, fn {ts, _, _} -> rem(ts, 2) == 0 end)
    merged = Agg.merge_deltas(Agg.fold(a, spec), Agg.fold(b, spec))

    for agg <- Agg.aggs() do
      assert approx(Agg.series(merged, agg)) == approx(Agg.series(reference, agg)), agg
    end

    # merging is order-free too
    assert approx(Agg.series(Agg.merge_deltas(Agg.fold(b, spec), Agg.fold(a, spec)), "p95")) ==
             approx(Agg.series(reference, "p95"))
  end

  defp approx(series),
    do:
      Enum.map(series, fn s ->
        %{s | points: Enum.map(s.points, fn [t, v] -> [t, v && Float.round(v, 6)] end)}
      end)

  test "stored series group by labels like the live fold" do
    series = [
      %{labels: %{"monitor" => "a", "cpu" => "0"}, points: [[0, 1.0], [5, 3.0]]},
      %{labels: %{"monitor" => "a", "cpu" => "1"}, points: [[0, 3.0], [5, nil]]},
      %{labels: %{"monitor" => "b", "cpu" => "0"}, points: [[0, nil]]}
    ]

    assert Agg.group_series(series, ["monitor"], "avg") == [
             %{labels: %{"monitor" => "a"}, points: [[0, 2.0], [5, 3.0]]},
             %{labels: %{"monitor" => "b"}, points: [[0, nil]]}
           ]

    assert [%{points: [[0, 4.0], [5, 3.0]]}, _] = Agg.group_series(series, ["monitor"], "sum")
  end
end
