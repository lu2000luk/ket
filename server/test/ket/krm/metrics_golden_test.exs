defmodule Ket.Krm.MetricsGoldenTest do
  # #554 (26 §15): the KRM metrics statements per analytics dialect, pinned in test/support/golden/<dialect>/krm
  # (KET_GOLDEN_UPDATE=1 rewrites them): filtered reads, the series catalog reads and the Nodes page tables. Doris has
  # no server in the tests (R-25), so its goldens are its proof; ClickHouse and DuckDB run them in Ket.Krm.MetricsTest.
  # Also: the bundled metric catalog equals the agent's, and the builder preset's state.
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Krm.{Metrics, Read}
  alias Ket.Query.Builder
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-000000000001"
  @mon "00000000-0000-0000-0000-000000000002"
  @mon2 "00000000-0000-0000-0000-000000000003"
  @range {1_796_464_800_000, 1_796_468_400_000}
  @since 1_796_000_000_000

  defp check(name, fun) do
    Golden.check!("krm", name, fn -> [fun.()] end)

    sql =
      Analytics.with_backend(:doris, fn -> Dialect.rewrite(Analytics.dialect(), fun.().sql) end)

    assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
           "#{inspect(name)}: no Doris equivalent"
  end

  test "filtered reads: monitors and labels" do
    ctx = %{
      env: @env,
      db: "ket",
      metric: "system.cpu.utilization",
      monitor: nil,
      monitors: [@mon, @mon2],
      labels: [{"state", "user"}, {"cpu", "total"}]
    }

    check(:read_filtered_raw, fn -> Read.statement(0, @range, ctx) end)
    check(:read_filtered_1m, fn -> Read.statement(60, @range, ctx) end)
  end

  test "series catalog reads" do
    ed = {@env, "ket"}
    f = %{since: @since, metric: "system.cpu.utilization", monitors: [@mon]}

    check(:names, fn ->
      Metrics.statement(:names, ed, %{since: @since, q: "cpu", monitors: nil})
    end)

    check(:label_keys, fn -> Metrics.statement(:label_keys, ed, f) end)

    check(:label_values, fn ->
      Metrics.statement(:label_values, ed, Map.merge(f, %{label: "state", q: "us"}))
    end)

    check(:series_page, fn ->
      Metrics.statement(
        :series,
        ed,
        Map.merge(f, %{labels: %{"state" => "user"}, cursor: {@mon, 42}, limit: 101})
      )
    end)
  end

  test "the Nodes page tables" do
    ed = {@env, "ket"}

    check(:table_processes, fn ->
      Metrics.statement(:table, ed, %{
        match: {:prefix, "process."},
        monitors: [@mon],
        since: @since
      })
    end)

    check(:table_runtimes, fn ->
      Metrics.statement(:table, ed, %{match: {:label, "runtime"}, monitors: nil, since: @since})
    end)
  end

  test "the bundled metric catalog is the agent's" do
    root = Path.expand("../../../..", __DIR__)
    agent = root |> Path.join("packages/krm/catalog.json") |> File.read!() |> Jason.decode!()
    c = Metrics.catalog()

    # the platform collectors (Railway, #565; Cloudflare, #585) are the server's own additions
    own = %{
      c
      | "collectors" => Enum.reject(c["collectors"], &(&1["name"] in ~w(railway cloudflare))),
        "metrics" => Enum.reject(c["metrics"], &(&1["collector"] in ~w(railway cloudflare)))
    }

    assert own == agent
  end

  test "the Node metrics preset builds over the rollups or the raw samples" do
    mon = Ket.ID.encode("krm", <<2::128>>)

    {:ok, s} =
      Metrics.preset(%{
        metric: "system.cpu.utilization",
        resolution: "1h",
        monitor_ids: [mon],
        hours: 168
      })

    assert {:ok, q} = Builder.build(s)

    for part <- [
          "FROM krm_rollups",
          "krm_rollups.res = 3600",
          "toStartOfHour(krm_rollups.timestamp)",
          "avg(krm_rollups.v_avg)",
          "IN ('#{mon}')"
        ],
        do: assert(q =~ part, q)

    {:ok, raw} = Metrics.preset(%{metric: "system.cpu.utilization", resolution: "raw"})
    assert {:ok, q} = Builder.build(raw)
    assert q =~ "FROM krm_samples" and q =~ "avg(krm_samples.value)"

    assert {:error, %{code: :invalid_input}} = Metrics.preset(%{metric: "m", resolution: "5m"})
  end

  test "monitor globs" do
    g = &Metrics.glob?(&1, String.split(&2, "*"))

    assert g.("web-1", "web-*") and g.("web-1", "*") and g.("web-1", "*-1") and
             g.("web-1", "w*b*1")

    assert g.("web-1", "w**1") and g.("a.b", "a.*")

    refute g.("db-1", "web-*") or g.("web-1", "web-*-2") or g.("web", "web-*") or
             g.("ab", "a*b*b")
  end

  test "insight checks" do
    assert {:ok, _} =
             Metrics.check_insight(%{"kind" => "krm_metric", "metric" => "m", "range" => "7d"})

    for bad <- [
          %{"kind" => "krm_metric"},
          %{"kind" => "krm_metric", "metric" => "m", "aggregation" => "median"},
          %{"kind" => "krm_metric", "metric" => "m", "filters" => [%{"key" => 1}]},
          %{"kind" => "krm_metric", "metric" => "m", "oops" => 1}
        ],
        do: assert({:error, %{code: :invalid_input}} = Metrics.check_insight(bad))
  end
end
