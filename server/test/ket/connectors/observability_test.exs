defmodule Ket.Connectors.ObservabilityTest do
  # The prometheus, loki and tempo kinds (12 §7.2, roadmap #241) against a local Bandit fake serving recorded API
  # replies (test/support/fixtures/observability): normalized results, tenant and auth headers, the argument
  # shapes, the limits (steps, series and points, lines, traces), upstream errors, connectors.test, the same drivers
  # as integration data sources, external dashboard tiles, and a connector_query alert rule that fires.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.{AlertRules, Connectors, Ops, Repo}
  alias Ket.AlertRules.{Incident, Rule}
  alias Ket.Connectors.Prometheus
  alias Ket.Test.ConnectorsFixture

  defmodule Upstream do
    @moduledoc false
    import Plug.Conn

    @fixtures Path.expand("../../support/fixtures/observability", __DIR__)

    def init(opts), do: opts

    def call(conn, _opts) do
      conn = fetch_query_params(conn)

      send(
        :persistent_term.get({__MODULE__, :pid}),
        {:upstream, conn.request_path, conn.query_params, Map.new(conn.req_headers)}
      )

      reply(conn, conn.path_info, conn.query_params)
    end

    defp reply(conn, ["api", "v1", "query"], %{"query" => "bad("}),
      do: fixture(conn, 400, "prom_bad.json")

    defp reply(conn, ["api", "v1", "query"], %{"query" => "down"}),
      do: send_resp(conn, 503, "overloaded")

    defp reply(conn, ["api", "v1", "query"], _q), do: fixture(conn, 200, "prom_query.json")

    defp reply(conn, ["api", "v1", "query_range"], _q),
      do: fixture(conn, 200, "prom_query_range.json")

    defp reply(conn, ["api", "v1", path], _q) when path in ["labels", "series"],
      do: fixture(conn, 200, "prom_labels.json")

    defp reply(conn, ["loki", "api", "v1", "query_range"], %{"query" => ~s({job="big"})}) do
      stream = fn i ->
        %{
          stream: %{"pod" => "p#{i}"},
          values: for(n <- 1..2000, do: ["#{1_765_188_000 + n}000000000", "line #{n}"])
        }
      end

      json(conn, 200, %{
        status: "success",
        data: %{resultType: "streams", result: Enum.map(1..3, stream)}
      })
    end

    defp reply(conn, ["loki", "api", "v1", "query_range"], %{"query" => ~s({job="malformed"})}),
      do:
        json(conn, 200, %{
          status: "success",
          data: %{
            resultType: "streams",
            result: [
              "junk",
              %{stream: "x", values: [["1765188000000000000", "ok"], ["1"], "bad"]}
            ]
          }
        })

    # a log query as an instant query: streams, not series
    defp reply(conn, ["loki", "api", "v1", "query"], _q),
      do: fixture(conn, 200, "loki_streams.json")

    defp reply(conn, ["loki", "api", "v1", "query_range"], %{"query" => "rate" <> _}),
      do: fixture(conn, 200, "loki_matrix.json")

    defp reply(conn, ["loki", "api", "v1", "query_range"], _q),
      do: fixture(conn, 200, "loki_streams.json")

    defp reply(conn, ["loki", "api", "v1", "labels"], _q),
      do: fixture(conn, 200, "prom_labels.json")

    defp reply(conn, ["api", "v2", "traces", "0af7651916cd43dd8448eb211c80319c"], _q),
      do: fixture(conn, 200, "tempo_trace_v2.json")

    defp reply(conn, ["api", "traces", "000000000000000000000000000000ab"], _q),
      do: fixture(conn, 200, "tempo_trace_v1.json")

    defp reply(conn, ["api", "search"], _q), do: fixture(conn, 200, "tempo_search.json")

    defp reply(conn, ["api", "v2", "search", "tags"], _q),
      do: fixture(conn, 200, "tempo_tags.json")

    defp reply(conn, _path, _q), do: send_resp(conn, 404, "trace not found")

    defp fixture(conn, status, name),
      do:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, File.read!(Path.join(@fixtures, name)))

    defp json(conn, status, body),
      do:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(body))
  end

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())
    :persistent_term.put({Upstream, :pid}, self())
    on_exit(fn -> :persistent_term.erase({Upstream, :pid}) end)

    bandit =
      start_supervised!({Bandit, plug: Upstream, port: 0, ip: :loopback, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    for {name, kind} <- [{"metrics", "prometheus"}, {"logs", "loki"}, {"traces", "tempo"}] do
      {:ok, _} =
        Ops.run("connectors.create", c.admin, %{project_id: c.project, name: name, kind: kind})

      {:ok, _} =
        Ops.run("connectors.configure", c.admin, %{
          env_id: c.env,
          id: name,
          settings: %{"base_url" => "http://127.0.0.1:#{port}", "tenant" => "team-a"},
          credentials: %{"bearer_token" => "tok-#{kind}"}
        })
    end

    Map.put(c, :base, "http://127.0.0.1:#{port}")
  end

  defp q(c, name, op, payload, opts \\ []),
    do:
      Connectors.query(
        %{org_id: c.org, project_id: c.project, env_id: c.env},
        name,
        op,
        payload,
        opts
      )

  test "prometheus: range and instant queries, normalized, with tenant and bearer headers", c do
    assert {:ok, r} =
             q(c, "metrics", "query_range", %{
               "args" => [
                 "sum by (code) (rate(http_requests_total[5m]))",
                 %{"start" => 1_765_188_000, "end" => 1_765_188_120, "step" => "1m"}
               ]
             })

    assert %{
             result_type: "matrix",
             truncated: false,
             step: 60.0,
             start: 1_765_188_000.0,
             warnings: ["PromQL info: metric might not be a counter"],
             series: [
               %{
                 labels: %{"code" => "200", "job" => "api"},
                 points: [[1_765_188_000, 12.5], [1_765_188_060, 13.0], [1_765_188_120, nil]]
               },
               %{labels: %{"code" => "500"}, points: [_, _, [1_765_188_120, 0.75]]}
             ]
           } = r

    assert_receive {:upstream, "/api/v1/query_range", params, headers}
    assert params["step"] == "60.000" and params["start"] == "1765188000.000"
    assert params["query"] == "sum by (code) (rate(http_requests_total[5m]))"
    assert params["timeout"] =~ ~r/\A\d+s\z/
    assert headers["x-scope-orgid"] == "team-a"
    assert headers["authorization"] == "Bearer tok-prometheus"

    # a script's client.query(expr, opts) arrives as sql.query; the flat app API form; ms timestamps
    assert {:ok, %{result_type: "vector", series: [%{points: [[_, 0.12]]}, _]}} =
             q(c, "metrics", "sql.query", %{
               "sql" => "up",
               "params" => %{"time" => 1_765_188_120_000}
             })

    assert_receive {:upstream, "/api/v1/query", %{"query" => "up", "time" => "1765188120.000"}, _}
    assert {:ok, %{result_type: "vector"}} = q(c, "metrics", "query", %{"query" => "up"})

    # auto step: range / 250, at least 1 s
    assert {:ok, %{step: 15.0}} =
             q(c, "metrics", "queryRange", %{"query" => "up", "start" => 0, "end" => 3600})

    assert {:ok, %{labels: ["__name__", "code"], truncated: true}} =
             q(c, "metrics", "labels", %{}, max_rows: 2)

    assert {:ok, %{series: [_ | _]}} =
             q(c, "metrics", "series", %{"args" => [["up", "process_start_time_seconds"]]})

    assert_receive {:upstream, "/api/v1/series",
                    %{"match" => ["up", "process_start_time_seconds"]}, _}
  end

  test "prometheus limits and errors", c do
    assert {:error, %{code: :invalid_input, message: "the range has more than 11000 steps" <> _}} =
             q(c, "metrics", "query_range", %{
               "query" => "up",
               "start" => 0,
               "end" => 20_000,
               "step" => 1
             })

    assert {:error, %{code: :invalid_input}} =
             q(c, "metrics", "query_range", %{"query" => "up", "step" => "5w"})

    assert {:error, %{code: :invalid_input}} =
             q(c, "metrics", "query_range", %{"query" => "up", "start" => 10, "end" => 5})

    assert {:error, %{code: :invalid_input}} = q(c, "metrics", "query", %{"query" => ""})

    assert {:error, %{code: :invalid_input}} =
             q(c, "metrics", "label_values", %{"label" => "a b"})

    assert {:error, %{code: :invalid_input}} = q(c, "metrics", "series", %{})
    assert {:error, %{code: :invalid_input}} = q(c, "metrics", "delete_series", %{})

    assert {:error, %{code: :invalid_input, message: "HTTP 400: 1:5: parse error" <> _}} =
             q(c, "metrics", "query", %{"query" => "bad("})

    assert {:error,
            %{code: :connector_error, message: "HTTP 503: overloaded", details: %{status: 503}}} =
             q(c, "metrics", "query", %{"query" => "down"})

    # at most 500 series and 200 000 points per call
    many = for i <- 1..501, do: %{labels: %{"i" => i}, points: [[0, 1.0]]}
    assert {kept, true} = Prometheus.cut(many)
    assert length(kept) == 500

    dense = for i <- 1..3, do: %{labels: %{"i" => i}, points: List.duplicate([0, 1.0], 80_000)}
    assert {[_, _, %{points: last}], true} = Prometheus.cut(dense)
    assert length(last) == 40_000
    assert {[_], false} = Prometheus.cut([hd(dense)])

    # malformed series and points from a misbehaving upstream are dropped, not raised
    assert {:ok,
            %{series: [%{labels: %{}, points: []}, %{labels: %{"a" => "b"}, points: [[1, 2.0]]}]}} =
             Prometheus.result(%{
               "data" => %{
                 "resultType" => "matrix",
                 "result" => [
                   %{"metric" => "x", "values" => nil},
                   "junk",
                   %{"metric" => %{"a" => "b"}, "values" => [[1, "2"], [3], "bad"]}
                 ]
               }
             })

    assert {:ok, %{series: [%{points: []}]}} =
             Prometheus.result(%{"data" => %{"resultType" => "vector", "result" => [%{}]}})
  end

  test "loki: streams, metric queries and the line limit", c do
    assert {:ok, %{result_type: "streams", truncated: false, streams: [s1, s2]}} =
             q(c, "logs", "logs", %{
               "args" => [
                 ~s({app="checkout"} |= "error"),
                 %{"limit" => 50, "direction" => "forward"}
               ]
             })

    assert %{
             labels: %{"level" => "error"},
             entries: [[1_765_188_120.0, "payment declined: card_expired"], [t, _]]
           } = s1

    assert_in_delta t, 1_765_188_110.5, 0.001
    assert %{entries: [[_, "slow upstream: 2.4s"]]} = s2

    assert_receive {:upstream, "/loki/api/v1/query_range", params, %{"x-scope-orgid" => "team-a"}}
    assert %{"limit" => "50", "direction" => "forward"} = params
    assert params["start"] =~ ~r/\A\d{19}\z/

    assert {:ok,
            %{
              result_type: "matrix",
              series: [%{labels: %{"level" => "error"}, points: [_, [_, 7.0]]}]
            }} =
             q(c, "logs", "query_range", %{
               "query" => "rate({app=\"checkout\"}[1m])",
               "step" => "1m"
             })

    assert {:ok, %{truncated: true, streams: streams}} =
             q(c, "logs", "query_range", %{"query" => ~s({job="big"}), "limit" => 5000})

    assert streams |> Enum.map(&length(&1.entries)) |> Enum.sum() == 5000

    assert {:error, %{code: :invalid_input}} =
             q(c, "logs", "logs", %{"query" => "{a=\"b\"}", "limit" => 5001})

    assert {:error, %{code: :invalid_input}} =
             q(c, "logs", "logs", %{"query" => "{a=\"b\"}", "direction" => "up"})

    assert {:ok, %{labels: [_ | _]}} = q(c, "logs", "labels", %{})

    assert {:ok, %{streams: [%{labels: %{}, entries: []}, %{labels: %{}, entries: [[_, "ok"]]}]}} =
             q(c, "logs", "logs", %{"query" => ~s({job="malformed"})})
  end

  test "tempo: traces in the trace view's shape, legacy ids, search and tags", c do
    assert {:ok, t} = q(c, "traces", "trace", %{"args" => ["0AF7651916CD43DD8448EB211C80319C"]})

    assert %{
             trace_id: "0af7651916cd43dd8448eb211c80319c",
             span_count: 2,
             error_count: 1,
             services: ["checkout", "payments"],
             duration_ms: 250.0,
             truncated: false
           } = t

    [root, child] = t.spans

    assert %{
             span_id: "b7ad6b7169203331",
             kind: "server",
             status: "error",
             status_message: "upstream failed",
             offset_ns: 0,
             duration_ns: 250_000_000,
             scope: "ket-sdk",
             attributes: %{"http.status_code" => 502}
           } = root

    assert %{
             parent_span_id: "b7ad6b7169203331",
             offset_ns: 50_000_000,
             kind: "client",
             status: "unset",
             service: "payments"
           } =
             child

    assert [%{name: "retry", offset_ns: 50_000_000}] = child.events

    # older Tempo: api/traces with base64 ids
    assert {:ok, %{trace_id: "000000000000000000000000000000ab", spans: [legacy]}} =
             q(c, "traces", "trace", %{"id" => "ab"})

    assert %{span_id: "0102030405060708", kind: "server", status: "ok", scope: "otel-go"} = legacy
    assert {:error, %{code: :not_found}} = q(c, "traces", "trace", %{"id" => "cd"})
    assert {:error, %{code: :invalid_input}} = q(c, "traces", "trace", %{"id" => "not-hex"})

    assert {:ok,
            %{
              traces: [
                %{
                  trace_id: "0af7651916cd43dd8448eb211c80319c",
                  root_service: "checkout",
                  duration_ms: 250
                }
              ]
            }} =
             q(c, "traces", "search", %{
               "args" => [~s({ status = error }), %{"limit" => 5, "start" => 1_765_180_000}]
             })

    assert_receive {:upstream, "/api/search",
                    %{"q" => "{ status = error }", "limit" => "5", "start" => "1765180000"}, _}

    assert {:error, %{code: :invalid_input}} =
             q(c, "traces", "search", %{"query" => "{}", "limit" => 101})

    assert {:ok, %{scopes: [%{name: "resource", tags: ["service.name", "k8s.namespace"]}, _]}} =
             q(c, "traces", "tags", %{})
  end

  test "connectors.test pings each kind; bad tenants are refused", c do
    for name <- ["metrics", "logs", "traces"] do
      assert {:ok, %{ok: true}} = Ops.run("connectors.test", c.admin, %{env_id: c.env, id: name})
    end

    assert {:error, %{code: :invalid_input}} =
             Ops.run("connectors.configure", c.admin, %{
               env_id: c.env,
               id: "metrics",
               settings: %{"base_url" => c.base, "tenant" => "a b"}
             })
  end

  test "the same drivers as integration data sources", c do
    {:ok, _} =
      Ops.run("integrations.create", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        kind: "prometheus",
        name: "prom",
        config: %{"base_url" => c.base, "tenant" => "team-b"},
        credentials: %{"bearer_token" => "tok-int"}
      })

    assert {:ok, %{result: %{"result_type" => "matrix", "series" => [_, _]}}} =
             Ops.run("integrations.query", c.admin, %{
               org_id: c.org,
               project_id: c.project,
               env_id: c.env,
               id: "prom",
               query: %{
                 "op" => "query_range",
                 "query" => "up",
                 "start" => 1_765_188_000,
                 "end" => 1_765_188_120
               }
             })

    assert_receive {:upstream, "/api/v1/query_range", _,
                    %{"x-scope-orgid" => "team-b", "authorization" => "Bearer tok-int"}}
  end

  test "external dashboard tiles hold a connector query", c do
    tile = fn config -> %{"type" => "external", "config" => config} end

    ok = %{
      "connector" => "metrics",
      "op" => "query_range",
      "query" => "sum(rate(x[$__interval]))",
      "step" => "1m"
    }

    assert {:ok, %{tiles: [%{"type" => "external", "config" => ^ok}]}} =
             Ops.run("dashboards.create", c.admin, %{
               project_id: c.project,
               name: "Obs",
               tiles: [tile.(ok)]
             })

    for bad <- [
          Map.put(ok, "op", "delete"),
          Map.put(ok, "connector", "Bad Name"),
          Map.delete(ok, "query"),
          Map.put(ok, "step", "5w"),
          Map.put(ok, "limit", 0),
          Map.put(ok, "extra", 1)
        ] do
      assert {:error, %{code: :invalid_input}} =
               Ops.run("dashboards.create", c.admin, %{
                 project_id: c.project,
                 name: "X",
                 tiles: [tile.(bad)]
               }),
             "accepted #{inspect(bad)}"
    end
  end

  test "a connector_query alert rule fires per series over the threshold", c do
    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
    )

    :ok = AlertRules.seed(c.org)
    Repo.update_all(from(r in Rule, where: r.seeded), set: [enabled: false])

    assert {:error, %{code: :invalid_input}} =
             Ops.run("alert_rules.create", c.admin, %{
               org_id: c.org,
               env_id: c.env,
               name: "No query",
               metric: "connector_query",
               op: ">",
               threshold: 0.05,
               filters: %{"connector" => "metrics"}
             })

    {:ok, %{id: id}} =
      Ops.run("alert_rules.create", c.admin, %{
        org_id: c.org,
        env_id: c.env,
        name: "Error rate",
        metric: "connector_query",
        op: ">",
        threshold: 0.05,
        filters: %{
          "connector" => "metrics",
          "query" => "sum by (job, instance) (rate(errors_total[5m]))"
        }
      })

    rule = fn name, connector ->
      Ops.run("alert_rules.create", c.admin, %{
        org_id: c.org,
        env_id: c.env,
        name: name,
        metric: "connector_query",
        op: ">",
        threshold: 0.05,
        filters: %{"connector" => connector, "query" => ~s({app="checkout"})}
      })
    end

    # only prometheus and loki connectors of the project read series
    assert {:error, %{code: :invalid_input}} = rule.("Traces", "traces")
    assert {:error, %{code: :not_found}} = rule.("Missing", "nope")

    # a loki log query answers streams, not series: an error, never rows
    {:ok, %{id: logs_id}} = rule.("Logs", "logs")
    at = ~U[2026-12-08 10:02:00Z]

    assert {:error, %{message: "connector_query needs a query that returns series"}} =
             AlertRules.evaluate_rule(Repo.get!(Rule, logs_id), at)

    assert [] = Repo.all(from(i in Incident, where: i.rule_id == ^logs_id))

    assert :ok = AlertRules.evaluate_rule(Repo.get!(Rule, id), at)
    assert_receive {:upstream, "/api/v1/query", %{"time" => "1796724120.000"}, _}

    assert [
             %{
               state: :firing,
               value: 0.12,
               labels: %{"job" => "api", "instance" => "10.0.0.1:9090"}
             }
           ] =
             Repo.all(from(i in Incident, where: i.rule_id == ^id))
  end
end
