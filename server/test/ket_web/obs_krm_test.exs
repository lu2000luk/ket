defmodule KetWeb.ObsKrmTest do
  # #555 (26 §15.4, §18): KRM in the query APIs on every shared-suite backend (ClickHouse, DuckDB). Two monitors'
  # series written through the ingest path and rolled up, then the requests Grafana's Prometheus and Loki data
  # sources send: labels, values, series and metadata (HELP from the agent's catalog), instant queries on raw points
  # and range queries routed to the 1 m and 1 h rollups, job/monitor/instance and static-label matchers,
  # query_exemplars and format_query, remote read decoding KRM series, KRM logs by source and monitor in Loki, and
  # the KRM-aware Grafana snippet.
  use Ket.AnalyticsCase, repo: true

  import Plug.Conn
  import Plug.Test

  alias Ket.Compliance.PII.Policy
  alias Ket.Ingest.Rows
  alias Ket.{Keys, Tenancy}
  alias Ket.Krm.{Ingest, IngestState, Monitor, Rollup}
  alias Ket.Obs.PromQL.Krm
  alias Ket.Obs.{RemoteRead, Snippets}
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.QueryFixture, as: F
  alias KetWeb.PathDispatch

  @hour 3_600_000
  @base "/obs/v1/prometheus"

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    prev = Application.get_env(:ket, Ket.Obs)
    Application.put_env(:ket, Ket.Obs, query_opts: [conn: fx.r, database: fx.db])

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.Obs, prev),
        else: Application.delete_env(:ket, Ket.Obs)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    IngestState.reset()
    mon = &Repo.insert!(%Monitor{org_id: org.id, project_id: prj.id, env_id: env.id, name: &1})
    web = mon.("web-1")
    db = mon.("db-1")

    now = System.os_time(:millisecond)
    # the previous whole hour and the current one so far
    base = now - Integer.mod(now, @hour) - @hour
    c = %{fx: fx, env: env, web: web, db: db, now: now, base: base, s0: div(base, 1000)}

    # web-1: CPU alternating 0 and 1 every 10 s (a 1 m bucket averages 0.5), a counter growing 1/s
    write!(c, web, fn k ->
      [
        {def_(web, {"system.cpu.utilization", "1"}, "gauge", %{
           "state" => "user",
           "team" => "core"
         }), rem(k, 2) * 1.0},
        {def_(web, {"system.network.io", "By"}, "counter", %{"team" => "core"}), k * 10.0}
      ]
    end)

    # db-1: CPU constant 0.25
    write!(c, db, fn _k ->
      [{def_(db, {"system.cpu.utilization", "1"}, "gauge", %{"state" => "user"}), 0.25}]
    end)

    opts = [conn: fx.w, database: fx.db]
    {:ok, _} = Rollup.reroll(env.id, web.id, base, now, opts)
    {:ok, _} = Rollup.reroll(env.id, db.id, base, now, opts)
    krm_log!(c)

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    Map.put(c, :sk, sk)
  end

  defp def_(m, {name, unit}, kind, labels) do
    [h] = Ket.Wire.krm_series_hashes([{name, Enum.to_list(Map.put(labels, "monitor", m.name))}])
    %{name: name, kind: kind, unit: unit, labels: labels, hash: h}
  end

  # a point every 10 s from the previous whole hour until now
  defp write!(c, m, points) do
    items =
      for {ts, k} <- Enum.with_index(c.base..c.now//10_000),
          {d, v} <- points.(k),
          do: {d, {ts, v, nil, nil, nil, nil}}

    {entries, _} = Ingest.samples(m, items, c.now)
    insert!(c, entries)
  end

  defp insert!(c, entries) do
    for {table, es} <- Enum.group_by(entries, &Rows.table/1) do
      {_n, data} = Rows.encode(table, c.env.id, es)

      :ok =
        Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
          columns: Rows.columns(table),
          conn: c.fx.w
        )
    end
  end

  # a KRM log as the agent's logs land (Ket.Krm.Otlp: source krm, the monitor on the resource)
  defp krm_log!(c) do
    attr = fn k, v -> %{"key" => k, "value" => %{"stringValue" => v}} end

    body = %{
      "resourceLogs" => [
        %{
          "resource" => %{
            "attributes" => [
              attr.("service.name", "krm"),
              attr.("host.name", "node-a"),
              attr.("ket.krm.monitor", "web-1")
            ]
          },
          "scopeLogs" => [
            %{
              "logRecords" => [
                %{
                  "timeUnixNano" => to_string((c.base + 600_000) * 1_000_000),
                  "severityNumber" => 17,
                  "body" => %{"stringValue" => "oom-killer invoked"}
                }
              ]
            }
          ]
        }
      ]
    }

    {:ok, msg} = Decode.decode(:logs, :json, Jason.encode!(body))

    ctx = %{
      env_id: c.env.id,
      format: :json,
      verified: 1,
      policy: Policy.default(),
      settings: Settings.defaults(),
      retention: %{otel: 14, otel_metrics: 90},
      now_ms: System.os_time(:millisecond)
    }

    %{entries: entries, rejected: 0} = Normalize.run(:logs, msg, ctx)
    insert!(c, for({:otel_log, e} <- entries, do: {:otel_log, Map.put(e, :source, "krm")}))
  end

  defp request(method, path, headers, body \\ "") do
    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> PathDispatch.call(PathDispatch.init([]))
  end

  # Grafana's data sources send the key as the Basic password, the user naming the env
  defp grafana(c),
    do: [
      {"authorization", "Basic " <> Base.encode64("#{c.env.id}:" <> c.sk)},
      {"user-agent", "Grafana/11.3.0"},
      {"x-grafana-org-id", "1"}
    ]

  defp get(c, path, params) do
    q = Enum.map_join(params, "&", fn {k, v} -> "#{k}=#{URI.encode_www_form(to_string(v))}" end)
    request(:get, "#{path}?#{q}", grafana(c))
  end

  defp form(c, path, params) do
    request(
      :post,
      @base <> path,
      [{"content-type", "application/x-www-form-urlencoded"} | grafana(c)],
      URI.encode_query(params)
    )
  end

  defp ok!(conn) do
    assert conn.status == 200, conn.resp_body
    assert %{"status" => "success", "data" => data} = Jason.decode!(conn.resp_body)
    data
  end

  defp range(c), do: [{"start", c.s0}, {"end", div(c.now, 1000)}]

  defp instant(c, q, t), do: ok!(form(c, "/api/v1/query", %{"query" => q, "time" => "#{t}"}))

  defp matrix(c, q, from, to, step) do
    data =
      ok!(
        form(c, "/api/v1/query_range", %{
          "query" => q,
          "start" => "#{from}",
          "end" => "#{to}",
          "step" => "#{step}"
        })
      )

    assert data["resultType"] == "matrix"
    Map.new(data["result"], &{&1["metric"]["instance"], &1})
  end

  describe "Grafana's Prometheus data source over KRM series" do
    test "the metric browser: labels, values, series and metadata from the catalog", c do
      labels = ok!(get(c, @base <> "/api/v1/labels", range(c)))
      for l <- ~w(__name__ job instance monitor state team), do: assert(l in labels, l)

      assert ok!(get(c, @base <> "/api/v1/label/instance/values", range(c))) == ["db-1", "web-1"]
      assert ok!(get(c, @base <> "/api/v1/label/job/values", range(c))) == ["krm"]

      names = ok!(get(c, @base <> "/api/v1/label/__name__/values", range(c)))
      assert "system_cpu_utilization_ratio" in names
      assert "system_network_io_bytes_total" in names

      series =
        ok!(
          get(c, @base <> "/api/v1/series", [{"match[]", ~s({job="krm",team="core"})} | range(c)])
        )

      assert Enum.sort_by(series, & &1["__name__"]) == [
               %{
                 "__name__" => "system_cpu_utilization_ratio",
                 "job" => "krm",
                 "instance" => "web-1",
                 "monitor" => "web-1",
                 "state" => "user",
                 "team" => "core"
               },
               %{
                 "__name__" => "system_network_io_bytes_total",
                 "job" => "krm",
                 "instance" => "web-1",
                 "monitor" => "web-1",
                 "team" => "core"
               }
             ]

      meta =
        ok!(get(c, @base <> "/api/v1/metadata", [{"metric", "system_network_io_bytes_total"}]))

      assert meta == %{
               "system_network_io_bytes_total" => [
                 %{
                   "type" => "counter",
                   "unit" => "bytes",
                   "help" => Krm.help("system.network.io")
                 }
               ]
             }

      assert Krm.help("system.network.io") != ""
    end

    test "an instant query reads raw points", c do
      # k = 61 at base + 610 s: CPU 1
      assert %{"resultType" => "vector", "result" => [%{"metric" => metric, "value" => [_, "1"]}]} =
               instant(c, ~s(system_cpu_utilization_ratio{instance="web-1"}), c.s0 + 610)

      assert metric == %{
               "__name__" => "system_cpu_utilization_ratio",
               "job" => "krm",
               "instance" => "web-1",
               "monitor" => "web-1",
               "state" => "user",
               "team" => "core"
             }
    end

    # #565 (27 §8.4): Railway series (they carry railway.service_id) answer as job="railway", quantiles kept
    test "Railway series answer with job railway and their quantile label", c do
      rw =
        Repo.insert!(%Monitor{
          org_id: c.web.org_id,
          project_id: c.web.project_id,
          env_id: c.env.id,
          name: "rw.api",
          platform: "railway",
          group_key: "railway:s1"
        })

      labels = %{"railway.service" => "api", "railway.service_id" => "s1"}

      write!(c, rw, fn _k ->
        [
          {def_(rw, {"container.memory.usage", "By"}, "gauge", labels), 5.0e8},
          {def_(
             rw,
             {"railway.http.duration", "ms"},
             "gauge",
             Map.put(labels, "quantile", "0.99")
           ), 120.0},
          {def_(rw, {"railway.http.duration", "ms"}, "gauge", Map.put(labels, "quantile", "0.5")),
           12.0}
        ]
      end)

      t = c.s0 + 610

      assert %{"result" => [%{"metric" => metric, "value" => [_, "500000000"]}]} =
               instant(
                 c,
                 ~s(container_memory_usage_bytes{job="railway", railway_service="api"}),
                 t
               )

      assert %{"job" => "railway", "instance" => "rw.api", "railway_service_id" => "s1"} = metric
      assert %{"result" => []} = instant(c, ~s(container_memory_usage_bytes{job="krm"}), t)

      assert %{"result" => [%{"metric" => %{"quantile" => "0.99"}, "value" => [_, "120"]}]} =
               instant(c, ~s(railway_http_duration_milliseconds{quantile="0.99"}), t)

      assert "railway" in ok!(get(c, @base <> "/api/v1/label/job/values", range(c)))
    end

    # #585 (28 §15.4): Cloudflare series (they carry cloudflare.account) answer as job="cloudflare", quantiles kept
    test "Cloudflare series answer with job cloudflare and their quantile label", c do
      cf =
        Repo.insert!(%Monitor{
          org_id: c.web.org_id,
          project_id: c.web.project_id,
          env_id: c.env.id,
          name: "cf.shop-api",
          platform: "cloudflare",
          group_key: "cloudflare:acc-1"
        })

      labels = %{"cloudflare.account" => "acc-1", "cloudflare.script" => "shop-api"}
      cpu = {"cloudflare.worker.cpu_time", "us"}

      write!(c, cf, fn _k ->
        [
          {def_(cf, cpu, "gauge", Map.put(labels, "quantile", "0.99")), 4000.0},
          {def_(cf, cpu, "gauge", Map.put(labels, "quantile", "0.5")), 900.0}
        ]
      end)

      t = c.s0 + 610
      q = ~s(cloudflare_worker_cpu_time_microseconds{job="cloudflare", quantile="0.99"})
      assert %{"result" => [%{"metric" => metric, "value" => [_, "4000"]}]} = instant(c, q, t)

      assert %{
               "job" => "cloudflare",
               "instance" => "cf.shop-api",
               "cloudflare_script" => "shop-api"
             } = metric

      krm = ~s(cloudflare_worker_cpu_time_microseconds{job="krm"})
      assert %{"result" => []} = instant(c, krm, t)
      assert "cloudflare" in ok!(get(c, @base <> "/api/v1/label/job/values", range(c)))
    end

    test "a range query at step 60 s reads the 1 m rollups, at 1 h the 1 h rollups", c do
      by = matrix(c, ~s(system_cpu_utilization_ratio{job="krm"}), c.s0 + 600, c.s0 + 1200, 60)
      assert Enum.all?(by["web-1"]["values"], fn [_, v] -> v == "0.5" end)
      assert length(by["web-1"]["values"]) == 11
      assert Enum.all?(by["db-1"]["values"], fn [_, v] -> v == "0.25" end)

      # rate over the rollups' last cumulative values: 1/s
      rate = matrix(c, "rate(system_network_io_bytes_total[5m])", c.s0 + 900, c.s0 + 1200, 60)

      for [_, v] <- rate["web-1"]["values"],
          do: assert_in_delta(elem(Float.parse(v), 0), 1.0, 1.0e-9)

      # a 1 h bucket is found half an hour after its start: the lookback widens to the resolution
      hourly =
        matrix(
          c,
          ~s(system_cpu_utilization_ratio{instance="db-1"}),
          c.s0 - 1800,
          c.s0 + 1800,
          3600
        )

      assert hourly["db-1"]["values"] == [[c.s0 + 1800, "0.25"]]
    end

    test "job, monitor and static-label matchers", c do
      t = c.s0 + 610

      assert %{"result" => [%{"metric" => %{"instance" => "db-1"}}]} =
               instant(c, ~s(system_cpu_utilization_ratio{monitor=~"db.*"}), t)

      assert %{"result" => [%{"metric" => %{"instance" => "web-1"}}]} =
               instant(c, ~s(system_cpu_utilization_ratio{team="core"}), t)

      assert %{"result" => []} = instant(c, ~s(system_cpu_utilization_ratio{job="checkout"}), t)
      assert %{"result" => []} = instant(c, ~s(system_cpu_utilization_ratio{instance="nope"}), t)

      # both monitors' series mixed with arithmetic: 1 + 0.25
      assert %{"result" => [%{"value" => [_, "1.25"]}]} =
               instant(c, "sum(system_cpu_utilization_ratio)", t)
    end

    test "query_exemplars answers an empty list, format_query echoes the query", c do
      assert ok!(
               get(c, @base <> "/api/v1/query_exemplars", [
                 {"query", "system_cpu_utilization_ratio"} | range(c)
               ])
             ) == []

      assert ok!(get(c, @base <> "/api/v1/format_query", [{"query", "  sum(up)  "}])) == "sum(up)"

      bad = get(c, @base <> "/api/v1/format_query", [{"query", "sum("}])
      assert bad.status == 400
      assert %{"status" => "error", "errorType" => "bad_data"} = Jason.decode!(bad.resp_body)
    end

    test "remote read decodes KRM series", c do
      body =
        RemoteRead.encode_request(
          [
            %{
              start_ms: c.base + 600_000,
              end_ms: c.base + 660_000,
              matchers: [
                {"__name__", "=", "system_network_io_bytes_total"},
                {"instance", "=", "web-1"}
              ]
            }
          ],
          [RemoteRead.samples()]
        )

      conn =
        request(
          :post,
          @base <> "/api/v1/read",
          [
            {"content-type", "application/x-protobuf"},
            {"content-encoding", "snappy"},
            {"authorization", "Bearer " <> c.sk}
          ],
          body
        )

      assert conn.status == 200, conn.resp_body
      assert {:ok, [[s]]} = RemoteRead.decode_read_response(conn.resp_body)
      assert {"job", "krm"} in s.labels and {"monitor", "web-1"} in s.labels
      assert length(s.samples) == 7
      assert hd(s.samples) == {c.base + 600_000, 600.0}
      assert List.last(s.samples) == {c.base + 660_000, 660.0}
    end
  end

  describe "KRM in the Loki API and the Grafana snippet" do
    test "KRM logs carry source, ket_krm_monitor and host_name", c do
      ns = fn s -> (c.base + s * 1000) * 1_000_000 end
      window = [{"start", ns.(0)}, {"end", ns.(1200)}]
      loki = "/obs/v1/loki/loki/api/v1/"

      conn =
        get(c, loki <> "query_range", [
          {"query", ~s({source="krm", ket_krm_monitor="web-1"})},
          {"limit", 10} | window
        ])

      assert %{"resultType" => "streams", "result" => [stream]} = ok!(conn)
      assert stream["stream"]["host_name"] == "node-a"
      assert stream["stream"]["source"] == "krm"
      assert [[_, "oom-killer invoked"]] = stream["values"]

      assert ok!(get(c, loki <> "label/source/values", window)) == ["krm"]
      assert "source" in ok!(get(c, loki <> "labels", window))
    end

    test "the Grafana snippet provisions the 26 §17.1 uids with their links", c do
      [%{content: yaml}] = Snippets.for_client("grafana", "https://ket.example.com", c.env.id)

      for s <- [
            "uid: ket-prom-#{c.env.id}",
            "uid: ket-loki-#{c.env.id}",
            "uid: ket-tempo-#{c.env.id}",
            "tracesToLogsV2:",
            "tracesToMetrics:",
            "derivedFields:",
            ~s(job="krm")
          ],
          do: assert(yaml =~ s, s)
    end
  end
end
