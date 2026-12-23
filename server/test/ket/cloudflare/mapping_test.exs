defmodule Ket.Cloudflare.MappingTest do
  # #585 (28 §15.2): Cloudflare's rows → KRM series, late minutes, and every GraphQL query against the snapshot.
  use ExUnit.Case, async: true

  alias Ket.Cloudflare.{Mapping, Queries}
  alias Ket.Integrations.Schema
  alias Ket.Railway.GQL

  @m 60_000
  @worker %{kind: "worker", account: "acc-1", script: "shop-api"}
  @labels %{"cloudflare.account" => "acc-1", "cloudflare.script" => "shop-api"}
  @live {@m, 15}
  # 2026-12-20T10:00:00Z in minutes
  @t0 div(1_797_760_800_000, 60_000)

  defp iso(minute), do: DateTime.to_iso8601(DateTime.from_unix!(minute * 60))

  defp counts(minute, status, requests, errors \\ 0, sub \\ 0),
    do: %{
      "dimensions" => %{
        "datetimeMinute" => iso(minute),
        "scriptName" => "shop-api",
        "status" => status
      },
      "sum" => %{"requests" => requests, "errors" => errors, "subrequests" => sub}
    }

  defp latency(minute, cpu, wall),
    do: %{
      "dimensions" => %{"datetimeMinute" => iso(minute), "scriptName" => "shop-api"},
      "quantiles" => %{
        "cpuTimeP50" => cpu,
        "cpuTimeP99" => cpu * 4,
        "wallTimeP50" => wall,
        "wallTimeP99" => wall * 3
      }
    }

  defp window(from, to), do: {from * @m, to * @m}

  defp find(series, name, labels \\ %{}),
    do: Enum.find(series, &(&1.name == name and Map.take(&1.labels, Map.keys(labels)) == labels))

  defp points(nil), do: nil
  defp points(s), do: for({ts, v} <- s.points, do: {div(ts, @m) - @t0, v})

  test "the worker mapping: metric, unit, kind, labels, points" do
    rows = {
      [
        counts(@t0, "success", 10, 0, 4),
        counts(@t0, "scriptThrewException", 2, 2),
        counts(@t0 + 2, "success", 5)
      ],
      [latency(@t0, 1500, 9000), latency(@t0 + 2, 2000, 8000.5)]
    }

    {series, _} = Mapping.worker(nil, @worker, window(@t0, @t0 + 4), rows, @live)
    at = fn list -> for {i, v} <- list, do: {(@t0 + i) * @m, v} end

    counter = fn name, labels, list ->
      %{
        name: name,
        kind: "counter",
        unit: "{request}",
        labels: Map.merge(@labels, labels),
        points: at.(list)
      }
    end

    gauge = fn name, q, list ->
      %{
        name: name,
        kind: "gauge",
        unit: "us",
        labels: Map.put(@labels, "quantile", q),
        points: at.(list)
      }
    end

    # a series starts with a 0 a minute earlier, quiet minutes repeat the total
    assert Enum.sort(series) ==
             Enum.sort([
               counter.("cloudflare.worker.requests", %{"cloudflare.status" => "success"}, [
                 {-1, 0},
                 {0, 10},
                 {1, 10},
                 {2, 15},
                 {3, 15}
               ]),
               counter.(
                 "cloudflare.worker.requests",
                 %{"cloudflare.status" => "scriptThrewException"},
                 [{-1, 0}, {0, 2}, {1, 2}, {2, 2}, {3, 2}]
               ),
               counter.("cloudflare.worker.errors", %{}, [{-1, 0}, {0, 2}, {1, 2}, {2, 2}, {3, 2}]),
               counter.("cloudflare.worker.subrequests", %{}, [
                 {-1, 0},
                 {0, 4},
                 {1, 4},
                 {2, 4},
                 {3, 4}
               ]),
               gauge.("cloudflare.worker.cpu_time", "0.5", [{0, 1500}, {2, 2000}]),
               gauge.("cloudflare.worker.cpu_time", "0.99", [{0, 6000}, {2, 8000}]),
               gauge.("cloudflare.worker.wall_time", "0.5", [{0, 9000}, {2, 8000.5}]),
               gauge.("cloudflare.worker.wall_time", "0.99", [{0, 27_000}, {2, 24_001.5}])
             ])
  end

  test "zone traffic and security events" do
    zone = %{account: "acc-1", name: "example.com"}

    rows =
      for {status, n} <- [{200, 7}, {204, 1}, {404, 2}, {0, 1}],
          do: %{
            "count" => n,
            "dimensions" => %{"datetimeMinute" => iso(@t0), "edgeResponseStatus" => status}
          }

    {series, _} = Mapping.zone(nil, zone, window(@t0, @t0 + 1), rows)
    by = Map.new(series, &{&1.labels["http.response.status_class"], points(&1)})

    assert by == %{
             "2xx" => [{-1, 0}, {0, 8}],
             "4xx" => [{-1, 0}, {0, 2}],
             "other" => [{-1, 0}, {0, 1}]
           }

    assert %{name: "cloudflare.zone.requests", labels: %{"cloudflare.zone" => "example.com"}} =
             hd(series)

    events = [%{minute: @t0, action: "block", source: "waf|x", count: 3}]
    {[s], _} = Mapping.security(nil, zone, window(@t0, @t0 + 1), events)
    assert %{name: "cloudflare.security.events", unit: "{event}", kind: "counter"} = s
    assert %{"cloudflare.action" => "block", "cloudflare.source" => "waf|x"} = s.labels
    assert points(s) == [{-1, 0}, {0, 3}]
  end

  test "a late minute replaces its points and the ones after it; nothing else is written again" do
    first =
      {[counts(@t0, "success", 10), counts(@t0 + 1, "success", 10)], [latency(@t0, 100, 100)]}

    {_, acc} = Mapping.worker(nil, @worker, window(@t0, @t0 + 3), first, @live)

    again =
      {[
         counts(@t0, "success", 10),
         counts(@t0 + 1, "success", 14),
         counts(@t0 + 3, "success", 1)
       ], [latency(@t0, 100, 100), latency(@t0 + 1, 300, 300)]}

    {series, acc} = Mapping.worker(acc, @worker, window(@t0, @t0 + 5), again, @live)

    assert points(find(series, "cloudflare.worker.requests")) == [
             {1, 24},
             {2, 24},
             {3, 25},
             {4, 25}
           ]

    # the minute that did not move keeps its stored quantile
    assert points(find(series, "cloudflare.worker.cpu_time", %{"quantile" => "0.5"})) == [
             {1, 300}
           ]

    # the same answer again changes nothing
    {series, ^acc} = Mapping.worker(acc, @worker, window(@t0, @t0 + 5), again, @live)
    assert series == []
  end

  test "however a window is re-read, the stored points add up to what Cloudflare said last" do
    :rand.seed(:exsss, {5, 8, 5})

    for _ <- 1..200 do
      truth = for i <- 0..39, :rand.uniform() < 0.6, into: %{}, do: {i, :rand.uniform(50)}

      {stored, _, _} =
        Enum.reduce(1..13, {%{}, nil, 0}, fn poll, {stored, acc, wm} ->
          to = min(poll * 3 + :rand.uniform(3), 40)
          from = max(wm - 10, 0)

          # the newest minutes lag: a part of them is missing or too low until the last polls
          rows =
            for {i, n} <- truth, i >= from and i < to do
              n = if poll < 12 and i > to - 6, do: div(n, :rand.uniform(4)), else: n
              counts(@t0 + i, "success", n)
            end
            |> Enum.reject(&(&1["sum"]["requests"] == 0))

          {series, acc} =
            Mapping.worker(acc, @worker, window(@t0 + from, @t0 + to), {rows, []}, @live)

          new = series |> find("cloudflare.worker.requests") |> points() |> List.wrap()
          {Map.merge(stored, Map.new(new)), acc, to}
        end)

      totals = stored |> Enum.sort() |> Enum.map(&elem(&1, 1))
      assert totals == Enum.sort(totals)
      # the first point is the 0 before the series
      assert List.last(totals) == truth |> Map.values() |> Enum.sum()

      for {i, n} <- truth, before = stored[i - 1], do: assert(stored[i] - before == n)
    end
  end

  test "a gap longer than the catch-up goes on from the total; two idle days end the series" do
    {_, acc} =
      Mapping.worker(nil, @worker, window(@t0, @t0 + 5), {[counts(@t0, "success", 7)], []}, @live)

    {series, acc} =
      Mapping.worker(
        acc,
        @worker,
        window(@t0 + 300, @t0 + 302),
        {[counts(@t0 + 301, "success", 1)], []},
        @live
      )

    assert points(find(series, "cloudflare.worker.requests")) == [{300, 7}, {301, 8}]

    late = @t0 + 301 + 2 * 1440 + 2
    assert {[], acc} = Mapping.worker(acc, @worker, window(late, late + 1), {[], []}, @live)
    assert acc == %{}
  end

  test "the error ratio covers the last 15 minutes" do
    rows = [counts(@t0, "success", 100), counts(@t0 + 14, "scriptThrewException", 25, 25)]
    {_, acc} = Mapping.worker(nil, @worker, window(@t0, @t0 + 15), {rows, []}, @live)
    assert Mapping.error_ratio(acc, @t0 + 15) == 0.2

    {_, acc} = Mapping.worker(acc, @worker, window(@t0 + 5, @t0 + 20), {tl(rows), []}, @live)
    assert Mapping.error_ratio(acc, @t0 + 20) == 1.0
    assert Mapping.error_ratio(acc, @t0 + 40) == nil
    assert Mapping.error_ratio(nil, @t0) == nil
  end

  test "every query is valid against the checked-in Cloudflare schema, and a wrong field is not" do
    schema = Queries.schema()

    for {name, q} <- Queries.all() do
      assert GQL.validate(q, schema) == :ok, "#{name}"
      assert Queries.text(name) =~ "query #{q.name}("
    end

    q = Queries.all().probe
    [{"viewer", [], [{"accounts", args, [{set, args2, _}]}]}] = q.select
    bad = %{q | select: [{"viewer", [], [{"accounts", args, [{set, args2, ["nope"]}]}]}]}
    assert {:error, _} = GQL.validate(bad, schema)
  end

  test "an object setting may raise its key limit (tracked workers' envs and ratios)" do
    s = %{"type" => "object", "additionalProperties" => %{"type" => "number"}}
    map = fn n -> Map.new(1..n, &{"k#{&1}", 0.1}) end
    assert Schema.value(s, map.(64), "m") == []
    assert [_] = Schema.value(s, map.(65), "m")
    assert Schema.value(Map.put(s, "maxProperties", 200), map.(200), "m") == []
    assert [_] = Schema.value(Map.put(s, "maxProperties", 200), map.(201), "m")
  end
end
