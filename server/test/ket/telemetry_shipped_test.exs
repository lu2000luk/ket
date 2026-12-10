defmodule Ket.TelemetryShippedTest do
  # 08 §8.1, §8.3 (#125): the new metric families, and every ket_* name in the shipped Grafana dashboards and
  # Prometheus rules exists in Ket.Telemetry, so the dashboards and alerts show data
  use ExUnit.Case, async: true

  import Plug.Test

  @deploy Path.expand("../../../deploy", __DIR__)

  # every name /metrics can export: counters and gauges as is, histograms with their three series
  defp exported_names do
    for m <- Ket.Telemetry.metrics(),
        base = Ket.Telemetry.prom_name(m.name),
        name <-
          if(match?(%Telemetry.Metrics.Distribution{}, m),
            do: [base <> "_bucket", base <> "_sum", base <> "_count"],
            else: [base]
          ),
        into: MapSet.new(),
        do: name
  end

  defp ket_names(text), do: ~r/\bket_[a-z0-9_]+/ |> Regex.scan(text) |> List.flatten()

  test "metric names are unique (one Prometheus family each)" do
    names = Enum.map(Ket.Telemetry.metrics(), &Ket.Telemetry.prom_name(&1.name))
    assert names -- Enum.uniq(names) == []
  end

  test "every shipped dashboard is a Grafana dashboard over existing ket_* metrics" do
    files = Path.wildcard(Path.join(@deploy, "grafana/ket-*.json"))

    assert files |> Enum.map(&Path.basename/1) |> Enum.sort() ==
             ~w(ket-ai.json ket-app-db.json ket-beam.json ket-clickhouse.json ket-flags.json ket-ingest.json
                ket-jobs.json ket-overview.json ket-query.json ket-scripts.json)

    known = exported_names()

    for file <- files do
      d = file |> File.read!() |> Jason.decode!()
      assert "ket-" <> _ = d["uid"]
      assert "Ket / " <> _ = d["title"]
      assert Enum.map(d["templating"]["list"], & &1["name"]) == ["datasource", "instance"]
      assert d["panels"] != []

      ids = Enum.map(d["panels"], & &1["id"])
      assert ids == Enum.uniq(ids)

      for p <- d["panels"], t <- p["targets"] do
        assert p["datasource"]["uid"] == "${datasource}" and is_binary(t["refId"])
        expr = t["expr"]
        assert is_binary(expr) and expr != ""
        assert balanced?(expr), "#{Path.basename(file)} #{p["title"]}: unbalanced #{expr}"

        for name <- ket_names(expr),
            do: assert(name in known, "#{Path.basename(file)} #{p["title"]}: unknown #{name}")
      end
    end
  end

  test "the shipped Prometheus rules cover 08 §8.3 and name existing metrics" do
    {:ok, %{"groups" => groups}} =
      YamlElixir.read_from_file(Path.join(@deploy, "prometheus/ket-rules.yaml"))

    rules = Enum.flat_map(groups, & &1["rules"])
    alerts = Enum.map(rules, & &1["alert"])

    for a <-
          ~w(KetIngestP99High KetWalFilling KetClickHouseInsertFailing KetFlagEvalP99High KetObanBacklog
             KetWorkerdRestarts KetNodeDown KetDiskLow KetBackupStale KetCertExpiry),
        do: assert(a in alerts)

    assert alerts == Enum.uniq(alerts)
    known = exported_names()

    for r <- rules do
      assert r["labels"]["severity"] in ["warning", "critical"]
      assert is_binary(r["annotations"]["summary"])
      assert balanced?(r["expr"]), "#{r["alert"]}: unbalanced"

      for name <- ket_names(r["expr"]),
          do: assert(name in known, "#{r["alert"]}: unknown #{name}")
    end
  end

  test "the compose monitoring overlay mounts the shipped files" do
    {:ok, overlay} = YamlElixir.read_from_file(Path.join(@deploy, "compose/monitoring.yml"))
    mounts = overlay["services"] |> Map.values() |> Enum.flat_map(&(&1["volumes"] || []))

    for src <-
          ~w(../prometheus/ket-rules.yaml ../prometheus/prometheus.yml ../grafana ../grafana/provisioning),
        do: assert(Enum.any?(mounts, &String.starts_with?(&1, src <> ":")))

    assert File.exists?(Path.join(@deploy, "compose/monitoring/clickhouse-prometheus.xml"))
  end

  test "HTTP requests are counted by route group and status class, never by path" do
    for {path, status} <- [
          {"/i/v1/batch", 200},
          {"/acme/app.git/info/refs", 200},
          {"/zzz-#{System.unique_integer()}", 404}
        ] do
      conn = conn(:post, path) |> Map.put(:status, status)
      :telemetry.execute([:bandit, :request, :stop], %{duration: 1_000_000}, %{conn: conn})
    end

    :telemetry.execute([:bandit, :request, :stop], %{duration: 1}, %{error: "closed"})

    text = IO.iodata_to_binary(Ket.Telemetry.export())

    assert text =~
             ~r/ket_http_requests_total\{(route="ingest",status_class="2xx"|status_class="2xx",route="ingest")\}/

    assert text =~ ~s(route="git")
    assert text =~ ~s(route="other")
    assert text =~ "ket_ingest_request_duration_ms_count"
    refute text =~ "zzz-"
    refute text =~ "acme"
  end

  test "route groups" do
    tags = fn path -> Ket.Telemetry.http_tags(%{conn: %{conn(:get, path) | status: 503}}) end
    assert tags.("/f/v1") == %{route: "flags", status_class: "5xx"}
    assert tags.("/ofrep/v1/evaluate/flags").route == "flags"
    assert tags.("/api/v1/orgs").route == "api"
    assert tags.("/ai/v1/chat/completions").route == "ai"
    assert tags.("/_health/ready").route == "admin"
    assert tags.("/").route == "other"
    assert Ket.Telemetry.http_tags(%{}) == %{route: "other", status_class: "5xx"}
  end

  test "node stats and the per-family snapshot" do
    :ok = Ket.Telemetry.node_stats()
    :telemetry.execute([:ket, :oban, :queue], %{depth: 3}, %{queue: "snapshot_test"})

    snap = Ket.Telemetry.snapshot("ket_")
    assert snap == Enum.sort_by(snap, & &1.name)
    assert %{type: "gauge", value: 1} = Enum.find(snap, &(&1.name == "ket_build_info"))
    assert %{type: "gauge", series: n} = Enum.find(snap, &(&1.name == "ket_oban_queue_depth"))
    assert n >= 1
    assert [%{name: "ket_build_info"}] = Ket.Telemetry.snapshot("ket_build")

    :telemetry.execute([:ket, :op, :stop], %{duration: 2_000_000}, %{op: "snap.test", ok: true})

    assert %{type: "histogram", count: c} =
             Enum.find(snap_of("ket_op_duration"), &(&1.name == "ket_op_duration_ms"))

    assert c >= 1
  end

  defp snap_of(prefix), do: Ket.Telemetry.snapshot(prefix)

  defp balanced?(expr) do
    expr
    |> String.graphemes()
    |> Enum.reduce_while(0, fn
      "(", n -> {:cont, n + 1}
      ")", 0 -> {:halt, -1}
      ")", n -> {:cont, n - 1}
      _, n -> {:cont, n}
    end) == 0
  end
end
