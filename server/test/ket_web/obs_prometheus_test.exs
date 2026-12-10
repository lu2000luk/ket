defmodule KetWeb.ObsPrometheusTest do
  # #405 (21 §5.3.4): the Prometheus HTTP API over the collector fixture's metrics and a counter on every
  # shared-suite backend: the requests Grafana's Prometheus data source sends (recorded from Grafana 11), a
  # remote-read client decoding both response types, auth, PII masking, the API switch and Op obs.promql.
  use Ket.AnalyticsCase, repo: true

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.Compliance.PII.Policy
  alias Ket.Fixtures.Otlp
  alias Ket.Ingest.Rows
  alias Ket.Obs.RemoteRead
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias KetWeb.PathDispatch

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

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    # an hour ago, on a whole minute: ClickHouse drops rows past their TTL
    at = div(System.os_time(:second) - 3600, 60) * 60

    c = %{
      fx: fx,
      org: org,
      env: env,
      at: at,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }

    write!(c, Otlp.json_body(:metrics, at * 1_000_000_000))
    write!(c, Jason.encode!(counter(at)))

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    {:ok, sat, _} =
      Keys.issue(%{
        kind: :sat,
        org_id: org.id,
        name: "reader",
        grants: [%{"perm" => "analytics:read", "envs" => [env.id]}]
      })

    Map.merge(c, %{sk: sk, sat: sat})
  end

  # jobs.done: a cumulative counter growing 1/s, a point every 15 s for 5 min, with an end-user attribute
  defp counter(at) do
    ns = &Integer.to_string((at + &1) * 1_000_000_000)

    points =
      for i <- 0..20 do
        %{
          "startTimeUnixNano" => ns.(-60),
          "timeUnixNano" => ns.(i * 15),
          "asInt" => Integer.to_string(i * 15),
          "attributes" => [%{"key" => "enduser.id", "value" => %{"stringValue" => "user-42"}}]
        }
      end

    %{
      "resourceMetrics" => [
        %{
          "resource" => %{
            "attributes" => [%{"key" => "service.name", "value" => %{"stringValue" => "worker"}}]
          },
          "scopeMetrics" => [
            %{
              "scope" => %{"name" => "jobs"},
              "metrics" => [
                %{
                  "name" => "jobs.done",
                  "sum" => %{
                    "aggregationTemporality" => 2,
                    "isMonotonic" => true,
                    "dataPoints" => points
                  }
                }
              ]
            }
          ]
        }
      ]
    }
  end

  defp write!(c, body) do
    {:ok, msg} = Decode.decode(:metrics, :json, body)

    ctx = %{
      env_id: c.env.id,
      format: :json,
      verified: 1,
      policy: Policy.default(),
      settings: Settings.defaults(),
      retention: %{otel: 14, otel_metrics: 90},
      now_ms: System.os_time(:millisecond)
    }

    %{entries: [e | _] = entries, rejected: 0} = Normalize.run(:metrics, msg, ctx)
    table = Rows.table(e)
    {_n, data} = Rows.encode(table, c.env.id, entries)

    :ok =
      Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
        columns: Rows.columns(table),
        conn: c.fx.w
      )
  end

  # Grafana's data source sends the key as the Basic password (the user names the env), its user agent and org header
  defp grafana(c, key),
    do: [
      {"authorization", "Basic " <> Base.encode64("#{c.env.id}:" <> key)},
      {"user-agent", "Grafana/11.3.0"},
      {"x-grafana-org-id", "1"}
    ]

  defp request(method, path, headers, body \\ "") do
    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> PathDispatch.call(PathDispatch.init([]))
  end

  defp get(c, path, key \\ nil), do: request(:get, @base <> path, grafana(c, key || c.sk))

  defp form(c, path, params, key \\ nil) do
    request(
      :post,
      @base <> path,
      [{"content-type", "application/x-www-form-urlencoded"} | grafana(c, key || c.sk)],
      URI.encode_query(params)
    )
  end

  defp ok!(conn) do
    assert conn.status == 200, conn.resp_body
    assert %{"status" => "success", "data" => data} = Jason.decode!(conn.resp_body)
    data
  end

  defp query(c, q, t, key \\ nil), do: form(c, "/api/v1/query", %{"query" => q, "time" => t}, key)

  describe "Grafana's Prometheus data source" do
    test "health check: buildinfo and POST query 1+1", c do
      assert %{"version" => "2.53.0"} = ok!(get(c, "/api/v1/status/buildinfo"))
      assert get(c, "/-/ready").status == 200

      now = c.at + 300
      assert %{"resultType" => "scalar", "result" => [^now, "2"]} = ok!(query(c, "1+1", "#{now}"))
    end

    test "the metric browser: labels, __name__ values, series and metadata", c do
      range = "?start=#{c.at - 600}&end=#{c.at + 600}"

      labels = ok!(get(c, "/api/v1/labels" <> range))

      assert "__name__" in labels and "job" in labels and "http_route" in labels and
               "le" in labels

      names = ok!(get(c, "/api/v1/label/__name__/values" <> range))

      for n <-
            ~w(process_cpu_utilization_ratio http_server_requests_total http_server_duration_milliseconds_bucket
               http_server_duration_milliseconds_count queue_latency_seconds_bucket gc_pause_milliseconds
               gc_pause_milliseconds_sum jobs_done_total),
          do: assert(n in names, n)

      assert ok!(get(c, "/api/v1/label/job/values" <> range)) == ["checkout", "worker"]

      series =
        ok!(
          get(
            c,
            "/api/v1/series" <>
              range <>
              "&match%5B%5D=" <>
              URI.encode_www_form(~s(http_server_requests_total{http_route="/cart"}))
          )
        )

      assert [
               %{
                 "__name__" => "http_server_requests_total",
                 "job" => "checkout",
                 "http_route" => "/cart"
               }
             ] = series

      meta = ok!(get(c, "/api/v1/metadata"))
      assert [%{"type" => "counter"}] = meta["http_server_requests_total"]

      assert [%{"type" => "histogram", "unit" => "milliseconds"}] =
               meta["http_server_duration_milliseconds"]

      assert [%{"type" => "summary"}] = meta["gc_pause_milliseconds"]
      assert [%{"type" => "gauge"}] = meta["process_cpu_utilization_ratio"]
    end

    test "instant queries over the fixture", c do
      t = "#{c.at + 30}"

      assert %{"resultType" => "vector", "result" => r} =
               ok!(query(c, "sum by (http_route) (http_server_requests_total)", t))

      assert Map.new(r, &{&1["metric"]["http_route"], Enum.at(&1["value"], 1)}) == %{
               "/cart" => "1250",
               "/login" => "7"
             }

      assert %{"result" => [%{"value" => [_, q]}]} =
               ok!(
                 query(
                   c,
                   "histogram_quantile(0.5, sum by (le) (http_server_duration_milliseconds_bucket))",
                   t
                 )
               )

      assert_in_delta String.to_float(q), 36.667, 0.01

      assert %{"result" => [%{"value" => [_, "20"]}]} =
               ok!(query(c, ~s(gc_pause_milliseconds{quantile="0.99"}), t))

      # a 400 for what the subset leaves out, Prometheus's error shape
      conn = query(c, "rate(jobs_done_total[5m:1m])", t)
      assert conn.status == 400

      assert %{"status" => "error", "errorType" => "bad_data", "error" => _} =
               Jason.decode!(conn.resp_body)
    end

    test "query_range: a counter's rate", c do
      conn =
        form(c, "/api/v1/query_range", %{
          "query" => "rate(jobs_done_total[2m])",
          "start" => "#{c.at + 180}",
          "end" => "#{c.at + 300}",
          "step" => "60"
        })

      assert %{"resultType" => "matrix", "result" => [%{"metric" => m, "values" => vals}]} =
               ok!(conn)

      assert m["job"] == "worker" and m["enduser_id"] == "user-42" and
               not Map.has_key?(m, "__name__")

      # 0.9999999999999999, as Prometheus's extrapolation prints it
      assert [[t0, _], [t1, _], [t2, v]] = vals
      assert [t0, t1, t2] == [c.at + 180, c.at + 240, c.at + 300]
      assert_in_delta String.to_float(v), 1.0, 1.0e-9

      bad =
        form(c, "/api/v1/query_range", %{
          "query" => "up",
          "start" => "1",
          "end" => "2",
          "step" => "x"
        })

      assert bad.status == 400
    end
  end

  describe "remote read" do
    defp read(c, accepted, key \\ nil) do
      body =
        RemoteRead.encode_request(
          [
            %{
              start_ms: (c.at - 60) * 1000,
              end_ms: (c.at + 600) * 1000,
              matchers: [{"__name__", "=", "jobs_done_total"}]
            },
            %{
              start_ms: (c.at - 60) * 1000,
              end_ms: (c.at + 600) * 1000,
              matchers: [
                {"__name__", "=~", "http_server_requests_total"},
                {"http_route", "=", "/login"}
              ]
            }
          ],
          accepted
        )

      request(
        :post,
        @base <> "/api/v1/read",
        [
          {"content-type", "application/x-protobuf"},
          {"content-encoding", "snappy"},
          {"x-prometheus-remote-read-version", "0.1.0"},
          {"authorization", "Bearer " <> (key || c.sk)}
        ],
        body
      )
    end

    test "SAMPLES", c do
      conn = read(c, [RemoteRead.samples()])
      assert conn.status == 200, conn.resp_body
      assert ["application/x-protobuf"] = get_resp_header(conn, "content-type")
      assert ["snappy"] = get_resp_header(conn, "content-encoding")

      assert {:ok, [[jobs], [login]]} = RemoteRead.decode_read_response(conn.resp_body)
      assert {"__name__", "jobs_done_total"} in jobs.labels
      assert jobs.labels == Enum.sort(jobs.labels)
      assert length(jobs.samples) == 21
      assert hd(jobs.samples) == {c.at * 1000, 0.0}
      assert List.last(jobs.samples) == {(c.at + 300) * 1000, 300.0}
      assert {"http_route", "/login"} in login.labels
      assert login.samples == [{c.at * 1000, 7.0}]
    end

    test "STREAMED_XOR_CHUNKS", c do
      conn = read(c, [RemoteRead.streamed(), RemoteRead.samples()])
      assert conn.status == 200, conn.resp_body
      assert [ct] = get_resp_header(conn, "content-type")
      assert ct =~ "application/x-streamed-protobuf; proto=prometheus.ChunkedReadResponse"

      assert {:ok, [f0, f1]} = RemoteRead.decode_frames(conn.resp_body)
      assert f0.query_index == 0 and f1.query_index == 1
      assert [%{chunks: [chunk]}] = f0.series
      assert chunk.type == 1 and chunk.min_time_ms == c.at * 1000
      assert length(chunk.samples) == 21
      assert [%{chunks: [%{samples: [{_, 7.0}]}]}] = f1.series
    end

    test "a bad body is a 400", c do
      conn =
        request(
          :post,
          @base <> "/api/v1/read",
          [{"authorization", "Bearer " <> c.sk}],
          "not snappy"
        )

      assert conn.status == 400
    end
  end

  describe "access" do
    test "PII: a reader without pii:read sees masked values and cannot match on them", c do
      t = "#{c.at + 300}"

      assert %{"result" => [%{"metric" => %{"enduser_id" => "user-42"}}]} =
               ok!(query(c, "jobs_done_total", t))

      assert %{"result" => [%{"metric" => %{"enduser_id" => "[masked]"}}]} =
               ok!(query(c, "jobs_done_total", t, c.sat))

      conn = query(c, ~s(jobs_done_total{enduser_id="user-42"}), t, c.sat)
      assert conn.status == 403
      assert %{"errorType" => "forbidden"} = Jason.decode!(conn.resp_body)
    end

    test "no key, a bad key, and the API switch", c do
      assert request(:get, @base <> "/api/v1/labels", []).status == 401
      assert get(c, "/api/v1/labels", "sk_nope").status == 401

      {:ok, _} =
        Ops.run("obs_api.settings_update", c.owner, %{"env_id" => c.env.id, "prometheus" => false})

      {:ok, sk2, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.env.id, name: "sk2"})
      assert get(c, "/api/v1/labels", sk2).status == 403
    end

    test "Op obs.promql", c do
      opts = [conn: c.fx.r, database: c.fx.db]
      iso = &(&1 |> DateTime.from_unix!() |> DateTime.to_iso8601())

      assert {:ok, %{result_type: "vector", result: [%{value: [_, "300"]}]}} =
               Ops.run(
                 "obs.promql",
                 c.owner,
                 %{
                   "env_id" => c.env.id,
                   "query" => "increase(jobs_done_total[5m])",
                   "time" => iso.(c.at + 300)
                 },
                 opts
               )

      assert {:error, %Ket.Error{code: :invalid_input, details: %{unsupported: _}}} =
               Ops.run(
                 "obs.promql",
                 c.owner,
                 %{"env_id" => c.env.id, "query" => "predict_linear(jobs_done_total[5m], 60)"},
                 opts
               )
    end
  end
end
