defmodule KetWeb.ObsLokiEsTest do
  # #404 (21 §5.3.3, §5.3.5): the Loki and Elasticsearch query APIs on every shared-suite backend (ClickHouse,
  # DuckDB) over the collector fixture's logs and trace, extra logfmt logs, product events and kept request traces:
  # the requests Grafana's Loki and Elasticsearch data sources send (health checks, label browser, log and metric
  # queries, logs volume, _msearch with date histograms), the {__ket__} streams and ket-events / ket-requests
  # indices with PII masked, the tail socket's poll, the 400s and the Ops.
  use Ket.AnalyticsCase, repo: true

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.Compliance.PII.Policy
  alias Ket.Fixtures.Otlp
  alias Ket.Ingest.Rows
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias KetWeb.Obs.{Loki, LokiTail}
  alias KetWeb.PathDispatch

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

    write!(c, :logs, Otlp.json_body(:logs, at * 1_000_000_000))
    write!(c, :logs, Jason.encode!(cart_logs(at)))
    write!(c, :traces, Otlp.json_body(:traces, at * 1_000_000_000))
    events!(c)
    requests!(c)

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    {:ok, sat, _} =
      Keys.issue(%{
        kind: :sat,
        org_id: org.id,
        name: "reader",
        grants: [%{"perm" => "analytics:read", "envs" => [env.id]}]
      })

    Process.put(:env_id, env.id)
    Map.merge(c, %{sk: sk, sat: sat})
  end

  # two logfmt lines of a second service, 5 and 6 seconds in
  defp cart_logs(at) do
    rec = fn s, sev, text, body, attrs ->
      %{
        "timeUnixNano" => to_string((at + s) * 1_000_000_000),
        "severityNumber" => sev,
        "severityText" => text,
        "body" => %{"stringValue" => body},
        "attributes" =>
          Enum.map(attrs, fn {k, v} -> %{"key" => k, "value" => %{"stringValue" => v}} end)
      }
    end

    %{
      "resourceLogs" => [
        %{
          "resource" => %{
            "attributes" => [%{"key" => "service.name", "value" => %{"stringValue" => "cart"}}]
          },
          "scopeLogs" => [
            %{
              "scope" => %{"name" => "cart"},
              "logRecords" => [
                rec.(5, 13, "WARN", ~s(msg="slow query" took=320ms size=2KB), [
                  {"user.email", "a@b.c"}
                ]),
                rec.(6, 9, "INFO", "msg=done took=12ms size=100B", [])
              ]
            }
          ]
        }
      ]
    }
  end

  defp write!(c, signal, body) do
    {:ok, msg} = Decode.decode(signal, :json, body)

    ctx = %{
      env_id: c.env.id,
      format: :json,
      verified: 1,
      policy: Policy.default(),
      settings: Settings.defaults(),
      retention: %{otel: 14, otel_metrics: 90},
      now_ms: System.os_time(:millisecond)
    }

    %{entries: [e | _] = entries, rejected: 0} = Normalize.run(signal, msg, ctx)
    table = Rows.table(e)
    {_n, data} = Rows.encode(table, c.env.id, entries)

    :ok =
      Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
        columns: Rows.columns(table),
        conn: c.fx.w
      )
  end

  defp uuid(id) do
    {:ok, {_p, raw}} = Ket.ID.decode(id)
    Ecto.UUID.load!(raw)
  end

  defp ts(c, s),
    do: (c.at + s) |> DateTime.from_unix!() |> DateTime.to_naive() |> NaiveDateTime.to_string()

  defp events!(c) do
    F.events(c.fx, [
      {"visitor-1", 1, "$pageview", ts(c, 10),
       [
         env: uuid(c.env.id),
         path: "/pricing",
         props: %{"$source" => "web", "plan" => "pro", "email" => "v@x.y"}
       ]},
      {"visitor-2", 2, "signup", ts(c, 20),
       [env: uuid(c.env.id), props: %{"$source" => "web", "plan" => "free"}]}
    ])
  end

  @req_cols ~w(env_id ts request_id trace_id type route method status duration_us bytes_in bytes_out ip user_agent distinct_id keep_reason retention_days)

  defp requests!(c) do
    F.insert(c.fx, "request_traces", @req_cols, [
      [
        uuid(c.env.id),
        DateTime.from_unix!(c.at + 30),
        Ecto.UUID.generate(),
        "5b8efff798038103d269b633813fc60c"
      ] ++
        [
          "api",
          "/cart/checkout",
          "POST",
          500,
          1_500_000,
          120,
          64,
          "203.0.113.9",
          "curl/8",
          "visitor-1",
          "error",
          30
        ]
    ])
  end

  defp get(path, headers) do
    headers
    |> Enum.reduce(conn(:get, path), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> PathDispatch.call(PathDispatch.init([]))
  end

  defp post(path, body, type, headers) do
    [{"content-type", type} | headers]
    |> Enum.reduce(conn(:post, path, body), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> PathDispatch.call(PathDispatch.init([]))
  end

  # the sat key reads many envs: the header names this one
  defp bearer(key),
    do: [{"authorization", "Bearer " <> key}, {"x-scope-orgid", Process.get(:env_id)}]

  defp json!(conn), do: Jason.decode!(conn.resp_body)

  # Grafana's Loki data source sends unix nanoseconds
  defp ns_window(c),
    do: "start=#{(c.at - 600) * 1_000_000_000}&end=#{(c.at + 600) * 1_000_000_000}"

  defp loki(c, path, params, key \\ nil) do
    q = Enum.map_join(params, "&", fn {k, v} -> "#{k}=#{URI.encode_www_form(to_string(v))}" end)
    get("/obs/v1/loki/loki/api/v1/#{path}?#{ns_window(c)}&#{q}", bearer(key || c.sk))
  end

  defp lines(conn) do
    assert conn.status == 200, conn.resp_body

    assert %{"status" => "success", "data" => %{"resultType" => "streams", "result" => result}} =
             json!(conn)

    for s <- result, [_ns, line] <- s["values"], do: {s["stream"], line}
  end

  defp matrix(conn) do
    assert conn.status == 200, conn.resp_body
    assert %{"data" => %{"resultType" => "matrix", "result" => result}} = json!(conn)

    Map.new(result, fn s ->
      {s["metric"], Enum.map(s["values"], fn [_t, v] -> String.to_integer(v) end)}
    end)
  end

  describe "Loki (Grafana's Loki data source)" do
    test "health check, buildinfo and ready", c do
      conn =
        get(
          "/obs/v1/loki/loki/api/v1/query?query=vector(1)%2Bvector(1)&time=#{c.at * 1_000_000_000}",
          bearer(c.sk)
        )

      assert conn.status == 200, conn.resp_body

      assert %{
               "data" => %{
                 "resultType" => "vector",
                 "result" => [%{"metric" => %{}, "value" => [_, "2"]}]
               }
             } = json!(conn)

      assert %{"version" => _} =
               json!(get("/obs/v1/loki/loki/api/v1/status/buildinfo", bearer(c.sk)))

      assert %{status: 200, resp_body: "ready"} = get("/obs/v1/loki/ready", bearer(c.sk))
    end

    test "label browser: labels, values, series and stats", c do
      conn = loki(c, "labels", [])
      assert %{"status" => "success", "data" => labels} = json!(conn)

      assert Enum.all?(
               ~w(service_name level trace_id order_id deployment_environment_name __ket__),
               &(&1 in labels)
             )

      assert %{"data" => ["cart", "checkout"]} = json!(loki(c, "label/service_name/values", []))

      assert %{"data" => ["error", "info"]} =
               json!(loki(c, "label/level/values", [{"query", ~s({service_name="checkout"})}]))

      assert %{"data" => ["$pageview", "signup"]} =
               json!(loki(c, "label/event/values", [{"query", ~s({__ket__="events"})}]))

      assert %{"data" => ["events", "requests"]} = json!(loki(c, "label/__ket__/values", []))

      assert %{"data" => sets} =
               json!(loki(c, "series", [{"match[]", ~s({service_name="cart"})}]))

      assert length(sets) == 2 and Enum.all?(sets, &(&1["service_name"] == "cart"))

      assert %{"streams" => 2, "entries" => 2, "bytes" => bytes} =
               json!(loki(c, "index/stats", [{"query", ~s({service_name="cart"})}]))

      assert bytes > 0
    end

    test "log queries: selectors, line filters, parsers, label filters and formatting", c do
      assert [
               {%{"service_name" => "checkout", "order_id" => "1234", "user_id" => "user-42"},
                "order 1234 placed"}
             ] =
               lines(
                 loki(c, "query_range", [
                   {"query", ~s({service_name="checkout"} |= "order")},
                   {"limit", 1000}
                 ])
               )

      assert [{%{"level" => "error", "reason" => "declined", "attempt" => "3"}, _}] =
               lines(
                 loki(c, "query_range", [
                   {"query", ~s({service_name="checkout"} | json | attempt > 2)}
                 ])
               )

      assert [{%{"msg" => "slow query", "took" => "320ms"}, "slow query"}] =
               lines(
                 loki(c, "query_range", [
                   {"query",
                    ~s({service_name="cart"} | logfmt | took > 100ms | line_format "{{.msg}}")},
                   {"direction", "forward"}
                 ])
               )

      assert [_, _] =
               lines(
                 loki(c, "query_range", [{"query", ~s({service_name=~"ca.*"} |~ "took=[0-9]+ms")}])
               )

      assert [] = lines(loki(c, "query_range", [{"query", ~s({service_name="cart"} != "took")}]))

      # backward (the default) is newest first
      assert [{_, "msg=done" <> _}, {_, "msg=\"slow" <> _}] =
               lines(loki(c, "query_range", [{"query", ~s({service_name="cart"})}]))
    end

    test "metric queries: counts per step on the store, unwrap in Ket, logs volume", c do
      step = [{"step", "60s"}]

      assert %{%{"level" => "error"} => e, %{"level" => "info"} => i, %{"level" => "warn"} => w} =
               matrix(
                 loki(c, "query_range", [
                   {"query", ~s'sum by (level) (count_over_time({service_name=~".+"}[1m]))'}
                   | step
                 ])
               )

      assert Enum.sum(e) == 1 and Enum.sum(i) == 2 and Enum.sum(w) == 1

      # Grafana's logs volume query
      volume =
        ~s'sum by (level, detected_level) (count_over_time({service_name="cart"} | drop __error__[1m]))'

      assert %{%{"level" => "info"} => _, %{"level" => "warn"} => _} =
               matrix(loki(c, "query_range", [{"query", volume} | step]))

      conn =
        loki(c, "query_range", [
          {"query",
           ~s'max by (service_name) (max_over_time({service_name="cart"} | logfmt | unwrap duration(took) [10m]))'},
          {"step", "1m0s"}
        ])

      assert conn.status == 200, conn.resp_body
      assert [%{"values" => values}] = json!(conn)["data"]["result"]
      assert {_, "0.32"} = values |> List.last() |> List.to_tuple()
    end

    test "product events and requests are streams, masked without pii:read", c do
      q = [{"query", ~s({__ket__="events", event="$pageview"})}]

      assert [{%{"event" => "$pageview", "source" => "web"}, line}] =
               lines(loki(c, "query_range", q))

      assert %{"distinct_id" => "visitor-1", "properties" => %{"plan" => "pro"}} =
               Jason.decode!(line)

      assert [{_, masked}] = lines(loki(c, "query_range", q, c.sat))
      assert %{"distinct_id" => "[masked]"} = Jason.decode!(masked)

      assert [{%{"status" => "500", "route" => "/cart/checkout"}, req}] =
               lines(
                 loki(
                   c,
                   "query_range",
                   [{"query", ~s({__ket__="requests"} | json | duration_ms > 1000)}],
                   c.sat
                 )
               )

      assert %{"request_id" => "req_" <> _, "ip" => "[masked]", "user_agent" => "[masked]"} =
               Jason.decode!(req)

      assert %{%{"event" => "$pageview"} => [_ | _], %{"event" => "signup"} => [_ | _]} =
               matrix(
                 loki(c, "query_range", [
                   {"query", ~s'sum by (event) (count_over_time({__ket__="events"}[1m]))'},
                   {"step", "60"}
                 ])
               )

      assert [{%{"user_id" => "[masked]"}, _}] =
               lines(
                 loki(
                   c,
                   "query_range",
                   [{"query", ~s({service_name="checkout"} |= "order")}],
                   c.sat
                 )
               )

      assert loki(c, "query_range", [{"query", ~s({user_id="user-42"})}], c.sat).status == 403
    end

    test "unsupported constructs and bad parameters are 400s with plain text", c do
      for q <- [
            ~s({service_name="a"} | pattern "<_>"),
            ~s'rate({service_name="a"}[5m]) / rate({service_name="b"}[5m])',
            "{"
          ] do
        conn = loki(c, "query_range", [{"query", q}])
        assert conn.status == 400
        assert ["text/plain" <> _] = get_resp_header(conn, "content-type")
      end

      assert loki(c, "query_range", [{"query", ~s({service_name="a"})}, {"limit", 0}]).status ==
               400

      assert loki(c, "query", [{"query", ~s({service_name="a"})}]).status == 400
      assert get("/obs/v1/loki/loki/api/v1/nope", bearer(c.sk)).status == 404
    end

    test "POST form queries, as LogCLI sends them", c do
      body = URI.encode_query(%{"query" => ~s({service_name="cart"}), "limit" => "1"})

      conn =
        post(
          "/obs/v1/loki/loki/api/v1/query_range?#{ns_window(c)}",
          body,
          "application/x-www-form-urlencoded",
          bearer(c.sk)
        )

      assert [{%{"service_name" => "cart"}, _}] = lines(conn)
    end

    test "the tail socket's poll sends new lines once", c do
      {:ok, actor, _env} =
        Ket.Obs.Access.authenticate(%{
          token: c.sk,
          user: nil,
          tenant: nil,
          path_env: nil,
          ip: nil
        })

      actor = %{actor | request_id: "r-tail"}

      st = %{
        actor: actor,
        env_id: c.env.id,
        query: ~s({service_name="cart"}),
        limit: 100,
        delay_s: 0,
        start_ms: (c.at - 60) * 1000,
        ip: nil,
        user_agent: nil,
        query_opts: [conn: c.fx.r, database: c.fx.db],
        cursor_ms: (c.at - 60) * 1000,
        seen: MapSet.new()
      }

      assert {:ok, [_, _] = streams, st} = LokiTail.poll(st)
      assert Enum.all?(streams, &(&1.stream["service_name"] == "cart"))

      assert [[_, "msg=\"slow" <> _], [_, "msg=done" <> _]] =
               streams |> Enum.flat_map(& &1.values) |> Enum.sort()

      assert {:ok, [], _st} = LokiTail.poll(st)
    end
  end

  describe "limits (#404 review)" do
    defp obs_settings!(c, patch),
      do:
        {:ok, _} = Ops.run("obs_api.settings_update", c.owner, Map.put(patch, "env_id", c.env.id))

    defp sk_actor(c) do
      {:ok, actor, _env} =
        Ket.Obs.Access.authenticate(%{
          token: c.sk,
          user: nil,
          tenant: nil,
          path_env: nil,
          ip: nil
        })

      actor
    end

    test "a [range] selector longer than max_range_days is a 400", c do
      conn = loki(c, "query", [{"query", ~s'count_over_time({service_name=~".+"}[3650d])'}])
      assert conn.status == 400
      assert conn.resp_body =~ "range selector"
    end

    test "_msearch takes one rate token per search", c do
      obs_settings!(c, %{"rate_per_minute" => 3})
      body = %{"size" => 1, "query" => %{"match_all" => %{}}}

      pairs =
        for _ <- 1..5,
            do: Jason.encode!(%{"index" => "ket-logs"}) <> "\n" <> Jason.encode!(body) <> "\n"

      conn = post("/obs/v1/es/_msearch", Enum.join(pairs), "application/x-ndjson", bearer(c.sk))
      assert conn.status == 429
    end

    test "tails are capped per key, and a revoked key closes its tail", c do
      obs_settings!(c, %{"concurrency" => 1})
      actor = sk_actor(c)
      settings = Ket.Obs.Settings.of(Tenancy.get_environment(c.env.id))
      assert :ok = Ket.Obs.Access.tail_slot(actor, settings)
      assert {:error, %{code: :rate_limited}} = Ket.Obs.Access.tail_slot(actor, settings)

      assert Ket.Obs.Access.live?(actor)
      :ok = Keys.revoke(actor.key_id)
      refute Ket.Obs.Access.live?(actor)

      st = %{actor: actor, settings: settings, polls: 29}
      assert {:stop, :normal, {1008, _}, _} = LokiTail.handle_info(:ket_tail_poll, st)
    end
  end

  describe "Elasticsearch (Grafana's Elasticsearch data source)" do
    defp es(c, path, key \\ nil), do: get("/obs/v1/es#{path}", bearer(key || c.sk))

    defp msearch(c, pairs, key \\ nil) do
      body =
        Enum.map_join(pairs, "", fn {h, b} ->
          Jason.encode!(h) <> "\n" <> Jason.encode!(b) <> "\n"
        end)

      conn =
        post(
          "/obs/v1/es/_msearch?max_concurrent_shard_requests=5",
          body,
          "application/x-ndjson",
          bearer(key || c.sk)
        )

      assert conn.status == 200, conn.resp_body
      assert ["Elasticsearch"] = get_resp_header(conn, "x-elastic-product")
      json!(conn)["responses"]
    end

    defp range(c),
      do: %{
        "range" => %{
          "@timestamp" => %{
            "gte" => (c.at - 600) * 1000,
            "lte" => (c.at + 600) * 1000,
            "format" => "epoch_millis"
          }
        }
      }

    defp header(index),
      do: %{"ignore_unavailable" => true, "index" => index, "search_type" => "query_then_fetch"}

    test "version, health check and mappings", c do
      assert %{"version" => %{"number" => "8." <> _, "build_flavor" => _}} = json!(es(c, "/"))
      assert %{"status" => "green"} = json!(es(c, "/_cluster/health?wait_for_status=yellow"))

      assert %{"ket-logs" => %{"mappings" => %{"properties" => props}}} =
               json!(es(c, "/ket-logs/_mapping"))

      assert %{"@timestamp" => %{"type" => "date"}, "message" => %{"type" => "text"}} = props

      assert %{"indices" => _, "fields" => %{"event" => %{"keyword" => _}}} =
               json!(es(c, "/ket-events/_field_caps?fields=*"))
    end

    test "a logs query and a date histogram in one _msearch", c do
      logs = %{
        "size" => 500,
        "query" => %{
          "bool" => %{
            "filter" => [
              range(c),
              %{"query_string" => %{"analyze_wildcard" => true, "query" => "service.name:cart"}}
            ]
          }
        },
        "sort" => [
          %{"@timestamp" => %{"order" => "desc", "unmapped_type" => "boolean"}},
          %{"_doc" => %{"order" => "desc"}}
        ],
        "script_fields" => %{},
        "aggs" => %{
          "1" => %{
            "date_histogram" => %{
              "interval" => "10s",
              "field" => "@timestamp",
              "min_doc_count" => 0,
              "extended_bounds" => %{"min" => (c.at - 600) * 1000, "max" => (c.at + 600) * 1000},
              "format" => "epoch_millis"
            }
          }
        },
        "highlight" => %{
          "fields" => %{"*" => %{}},
          "pre_tags" => ["@HIGHLIGHT@"],
          "post_tags" => ["@/HIGHLIGHT@"]
        }
      }

      levels = %{
        "size" => 0,
        "query" => %{"bool" => %{"filter" => [range(c), %{"query_string" => %{"query" => "*"}}]}},
        "aggs" => %{
          "3" => %{
            "terms" => %{
              "field" => "log.level",
              "size" => 10,
              "order" => %{"_count" => "desc"},
              "min_doc_count" => 1
            }
          }
        }
      }

      assert [r1, r2] = msearch(c, [{header("ket-logs"), logs}, {header("ket-logs"), levels}])
      assert %{"status" => 200, "hits" => %{"total" => %{"value" => 2}, "hits" => [h1, h2]}} = r1
      assert h1["_source"]["message"] =~ "msg=done"
      assert h2["_source"]["message"] =~ "slow query"
      assert [_, _] = h1["sort"]
      buckets = r1["aggregations"]["1"]["buckets"]
      assert length(buckets) == 121 and Enum.sum(Enum.map(buckets, & &1["doc_count"])) == 2

      assert %{
               "aggregations" => %{
                 "3" => %{"buckets" => [%{"key" => "info", "doc_count" => 2} | _]}
               }
             } = r2
    end

    test "search_after pages through the hits", c do
      body = %{
        "size" => 1,
        "sort" => [%{"@timestamp" => "asc"}],
        "query" => %{"term" => %{"service.name" => "checkout"}}
      }

      conn =
        post("/obs/v1/es/ket-logs/_search", Jason.encode!(body), "application/json", bearer(c.sk))

      assert %{
               "hits" => %{
                 "hits" => [%{"sort" => cursor, "_source" => %{"message" => "order 1234 placed"}}]
               }
             } = json!(conn)

      conn =
        post(
          "/obs/v1/es/ket-logs/_search",
          Jason.encode!(Map.put(body, "search_after", cursor)),
          "application/json",
          bearer(c.sk)
        )

      assert %{"hits" => %{"hits" => [%{"_source" => %{"log.level" => "error"}}]}} = json!(conn)
    end

    test "ket-events and ket-requests, masked without pii:read", c do
      body = %{
        "size" => 10,
        "query" => %{"term" => %{"event" => "$pageview"}},
        "aggs" => %{"plans" => %{"terms" => %{"field" => "properties.plan"}}}
      }

      assert [r] = msearch(c, [{header("ket-events"), body}])

      assert [%{"_source" => %{"distinct_id" => "visitor-1", "properties.email" => "v@x.y"}}] =
               r["hits"]["hits"]

      assert [%{"key" => "pro", "doc_count" => 1}] = r["aggregations"]["plans"]["buckets"]

      assert [m] = msearch(c, [{header("ket-events"), body}], c.sat)
      assert [%{"_source" => %{"distinct_id" => "[masked]"}}] = m["hits"]["hits"]

      conn = get("/obs/v1/es/ket-requests/_search?q=status:500", bearer(c.sat))
      assert %{"hits" => %{"hits" => [%{"_source" => src}]}} = json!(conn)
      assert %{"route" => "/cart/checkout", "ip" => "[masked]"} = src

      body = %{"query" => %{"term" => %{"distinct_id" => "visitor-1"}}}

      assert [%{"status" => 403, "error" => %{"type" => "security_exception"}}] =
               msearch(c, [{header("ket-events"), body}], c.sat)
    end

    test "ket-spans", c do
      body = %{"size" => 0, "aggs" => %{"svc" => %{"terms" => %{"field" => "service.name"}}}}
      assert [r] = msearch(c, [{header("ket-spans"), body}])
      assert [%{"key" => "checkout"} | _] = r["aggregations"]["svc"]["buckets"]
    end

    test "errors are Elasticsearch-shaped", c do
      assert [
               %{
                 "status" => 400,
                 "error" => %{"type" => "parsing_exception", "root_cause" => [_]}
               }
             ] =
               msearch(c, [{header("ket-logs"), %{"query" => %{"fuzzy" => %{"message" => "x"}}}}])

      conn = es(c, "/nope/_search")
      assert conn.status == 404
      assert %{"error" => %{"type" => "index_not_found_exception"}, "status" => 404} = json!(conn)

      conn = post("/obs/v1/es/ket-logs/_search", "{", "application/json", bearer(c.sk))
      assert %{"status" => 400, "error" => %{"type" => "parsing_exception"}} = json!(conn)
    end
  end

  describe "Ops and settings" do
    test "obs.logql and obs.es_search", c do
      w = %{
        "start" => (c.at - 600) |> DateTime.from_unix!() |> DateTime.to_iso8601(),
        "end" => (c.at + 600) |> DateTime.from_unix!() |> DateTime.to_iso8601()
      }

      opts = [conn: c.fx.r, database: c.fx.db]

      assert {:ok, %{result_type: "streams", streams: [%{values: [[_, "order 1234 placed"]]}]}} =
               Ops.run(
                 "obs.logql",
                 c.owner,
                 Map.merge(w, %{"env_id" => c.env.id, "query" => ~s({order_id="1234"})}),
                 opts
               )

      assert {:ok, %{kind: "labels", labels: labels}} =
               Ops.run(
                 "obs.logql",
                 c.owner,
                 Map.merge(w, %{"env_id" => c.env.id, "kind" => "labels"}),
                 opts
               )

      assert "service_name" in labels

      assert {:ok, %{kind: "search", result: %{hits: %{total: %{value: 2}}}}} =
               Ops.run(
                 "obs.es_search",
                 c.owner,
                 %{"env_id" => c.env.id, "index" => "ket-events", "body" => %{}},
                 opts
               )

      assert {:ok, %{kind: "mapping", result: %{"ket-requests" => _}}} =
               Ops.run(
                 "obs.es_search",
                 c.owner,
                 %{"env_id" => c.env.id, "index" => "ket-requests", "kind" => "mapping"},
                 opts
               )
    end

    test "the Loki and Elasticsearch switches and the line limit", c do
      {:ok, s} = Ops.run("obs_api.settings_get", c.owner, %{"env_id" => c.env.id})
      assert s.loki and s.elasticsearch and s.max_lines == 5000

      {:ok, _} =
        Ops.run("obs_api.settings_update", c.owner, %{
          "env_id" => c.env.id,
          "loki" => false,
          "max_lines" => 1
        })

      {:ok, sk2, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.env.id, name: "sk2"})
      assert loki(c, "labels", [], sk2).status == 403
      assert es(c, "/", sk2).status == 200

      {:ok, _} =
        Ops.run("obs_api.settings_update", c.owner, %{
          "env_id" => c.env.id,
          "loki" => true,
          "elasticsearch" => false
        })

      {:ok, sk3, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.env.id, name: "sk3"})
      assert es(c, "/", sk3).status == 403

      assert [_] =
               lines(
                 loki(
                   c,
                   "query_range",
                   [{"query", ~s({service_name="cart"})}, {"limit", 100}],
                   sk3
                 )
               )

      {:ok, snip} =
        Ops.run("obs_api.connect_snippet", c.owner, %{
          "env_id" => c.env.id,
          "client" => "grafana",
          "base_url" => "https://ket.example.com"
        })

      assert [%{content: yaml}] = snip.snippets
      assert yaml =~ "type: loki" and yaml =~ "type: elasticsearch"
    end

    test "Loki's sample formatting" do
      assert Loki.fmt(2.0) == "2"
      assert Loki.fmt(0.5) == "0.5"
      assert Loki.fmt(3) == "3"
    end
  end
end
