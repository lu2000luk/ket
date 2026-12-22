defmodule Ket.Obs.PromQLKrmGoldenTest do
  # #555 (26 §15.4, 11 §8): the statements KRM series are read with in the PromQL subset, per analytics dialect,
  # pinned in test/support/golden/<dialect>/obs (KET_GOLDEN_UPDATE=1 rewrites them); Doris has no server in the
  # tests (R-25), so its goldens and the Compat check are its proof (KetWeb.ObsKrmTest runs ClickHouse and DuckDB).
  # Also: names equal the agent catalog's Prometheus names, planning of job/monitor/instance matchers, resolution
  # routing by step and the catalog copy.
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Obs.PromQL.{Krm, Parser}
  alias Ket.Test.Golden

  @ed {"00000000-0000-0000-0000-000000000001", "ket"}
  @window %{from: 1_793_491_200_000, to: 1_793_498_400_000}
  @web "00000000-0000-0000-0000-00000000000a"
  @db "00000000-0000-0000-0000-00000000000b"
  @monitors %{@web => "web-1", @db => "db-1"}
  @catalog [["system.cpu.utilization", "gauge", "1"], ["system.network.io", "counter", "By"]]
  @catalog_file Path.expand("../../../priv/krm/catalog.json", __DIR__)

  defp families, do: Enum.flat_map(@catalog, &Krm.named/1)

  defp plan(q) do
    {:ok, {:sel, s}} = Parser.selector(q)

    {:ok, plan} =
      Krm.plan(
        %{name: s.name, matchers: s.matchers},
        families(),
        ["team", "host.name"],
        @monitors
      )

    plan
  end

  defp check(name, fun) do
    Golden.check!("obs", name, fn -> List.wrap(fun.()) end)

    for stmt <- Analytics.with_backend(:doris, fn -> List.wrap(fun.()) end) do
      sql =
        Analytics.with_backend(:doris, fn -> Dialect.rewrite(Analytics.dialect(), stmt.sql) end)

      assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
             "#{inspect(name)}: no Doris equivalent"
    end
  end

  test "a scraped metric keeps its Prometheus name" do
    assert [%{prom: "http_requests_seconds_bucket", part: :value, type: "counter"}] =
             Krm.named(["http_requests_seconds_bucket", "counter", ""])

    assert [%{prom: "jobs:rate5m", type: "gauge"}] = Krm.named(["jobs:rate5m", "gauge", "By"])

    assert [%{prom: "queue_depth_ratio"}] = Krm.named(["queue.depth", "gauge", "1"])
  end

  test "catalog, keys, series and points (raw and rollups) per dialect" do
    check({:promql_krm, :catalog}, fn -> Krm.statement(:catalog, @ed, @window) end)

    check({:promql_krm, :keys}, fn ->
      Krm.statement(:keys, @ed, {["system.cpu.utilization"], @window})
    end)

    check({:promql_krm, :series}, fn ->
      Krm.statement(
        :series,
        @ed,
        {plan(~s(system_cpu_utilization_ratio{team="core", instance="web-1"})), @window, 10_001}
      )
    end)

    for res <- [0, 60, 3600, 86_400] do
      check({:promql_krm, :points, res}, fn ->
        Krm.statement(
          :points,
          @ed,
          {plan(~s(system_network_io_bytes_total{team=~"co.*", monitor!="db-1"})), res, @window,
           1_000_001}
        )
      end)
    end
  end

  test "KRM names are the agent catalog's Prometheus names, the copy is the agent's" do
    catalog = @catalog_file |> File.read!() |> Jason.decode!()

    for m <- catalog["metrics"],
        [f] = Krm.named([m["name"], m["kind"], m["unit"]]),
        do: assert(f.prom == m["prometheus"], m["name"])

    assert Krm.help("system.cpu.utilization") =~ "CPU"
    assert Krm.help("my.custom.metric") == ""

    shared = Path.expand("../../../../packages/krm/catalog.json", __DIR__)

    if File.exists?(shared),
      do:
        assert(Jason.decode!(File.read!(shared)) == catalog, "re-copy packages/krm/catalog.json")
  end

  test "job, monitor and instance matchers resolve here; the others compile to SQL over labels" do
    p = plan(~s(system_cpu_utilization_ratio{job="krm", instance="web-1", team="core"}))
    assert p.names == ["system.cpu.utilization"]
    assert p.params["mons"] == [@web]
    assert "monitor_id IN {mons:Array(UUID)}" in p.conds
    assert Enum.any?(p.conds, &(&1 =~ "mapKeys(labels)"))

    # no monitor matcher: every monitor, no monitor condition
    p = plan(~s(system_network_io_bytes_total))
    assert p.conds == [] and p.monitors == @monitors

    {:ok, {:sel, s}} = Parser.selector(~s(system_cpu_utilization_ratio{job="checkout"}))

    assert {:ok, :none} =
             Krm.plan(%{name: s.name, matchers: s.matchers}, families(), [], @monitors)

    {:ok, {:sel, s}} = Parser.selector(~s(system_cpu_utilization_ratio{monitor="nope"}))

    assert {:ok, :none} =
             Krm.plan(%{name: s.name, matchers: s.matchers}, families(), [], @monitors)

    {:ok, {:sel, s}} = Parser.selector(~s(http_server_requests_total))

    assert {:ok, :none} =
             Krm.plan(%{name: s.name, matchers: s.matchers}, families(), [], @monitors)
  end

  test "rows become series with krm labels; rollups give averages and counters' last values" do
    p = plan(~s(system_network_io_bytes_total))

    rows = [
      [
        "system.network.io",
        @web,
        "7",
        ["team", "host.name"],
        ["core", "a"],
        60_000,
        "counter",
        10.0,
        2,
        30.0
      ],
      [
        "system.network.io",
        @web,
        "7",
        ["team", "host.name"],
        ["core", "a"],
        0,
        "counter",
        4.0,
        2,
        20.0
      ],
      [
        "system.network.io",
        "00000000-0000-0000-0000-0000000000ff",
        "8",
        [],
        [],
        0,
        "counter",
        1.0,
        1,
        1.0
      ]
    ]

    [a, b] = Krm.expand(rows, p)

    assert a.labels == %{
             "__name__" => "system_network_io_bytes_total",
             "job" => "krm",
             "instance" => "web-1",
             "monitor" => "web-1",
             "team" => "core",
             "host_name" => "a"
           }

    assert a.samples == {{0, 20.0}, {60_000, 30.0}}
    # an unknown (deleted) monitor is named by its id
    assert "krm_" <> _ = b.labels["instance"]

    g = plan(~s(system_cpu_utilization_ratio))
    [s] = Krm.expand([["system.cpu.utilization", @db, "9", [], [], 0, "gauge", 3.0, 6, 0.0]], g)
    assert s.samples == {{0, 0.5}}
  end

  test "resolution by step: raw below 60 s, else the coarsest level not above it" do
    assert Krm.resolution(0) == 0
    assert Krm.resolution(59_999) == 0
    assert Krm.resolution(60_000) == 60
    assert Krm.resolution(3_599_000) == 60
    assert Krm.resolution(3_600_000) == 3600
    assert Krm.resolution(7 * 86_400_000) == 86_400
  end
end
