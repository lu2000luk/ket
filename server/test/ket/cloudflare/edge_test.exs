defmodule Ket.Cloudflare.EdgeTest do
  # #583 (28 §13, §14): Cloudflare on request traces, on every shared-suite backend. Worker spans (OTLP through a
  # Cloudflare destination) join a kept trace by trace id (the Worker's span is the parent of Ket's root), by the
  # request's own ray id, by the ray id of `ket-edge-ray` and by the ParentRayID of the stored HTTP row; the edge field
  # carries the joined HTTP row, firewall events and the Worker's run; `cloudflare_edge.http_log` also answers for
  # requests Ket never saw. Every test has its own env: the fixture database is shared by the module.
  use Ket.AnalyticsCase, repo: true

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, IngestWALMemory, Ops, Repo, Tenancy}
  alias Ket.Cloudflare.{Destinations, Logpush, LogpushJobs, State}
  alias Ket.Fixtures.Cloudflare, as: Fixtures
  alias Ket.Ingest.{RateLimit, Rows}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Traces.{Store, Workers}

  # the fixture's trace: fetch (…0718) with a KV read and the outbound fetch (…071a) that called Ket
  @trace "7b2f9c0d1e3a4b5c6d7e8f9012345678"
  @fetch "a1b2c3d4e5f60718"
  @outbound "a1b2c3d4e5f6071a"
  @ray "8f3a1c2d4e5f6071"

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    conn = F.db_conn(fx)
    saved = Application.get_env(:ket, Logpush, [])
    Application.put_env(:ket, Logpush, read: [conn: conn])
    Application.put_env(:ket, Store, enabled: true)

    on_exit(fn ->
      Application.put_env(:ket, Logpush, saved)
      Application.put_env(:ket, Store, enabled: false)
    end)

    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    {:ok, org} = Tenancy.create_org(%{slug: "cfe-" <> suffix, name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    [admin, viewer] =
      for role <- ~w(admin viewer) do
        m = Repo.insert!(%Member{email: "#{role}-#{suffix}@b.c"})
        Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
        %Actor{kind: :member, id: m.id, org_id: org.id}
      end

    target = %{org_id: org.id, project_id: prj.id, env_id: env.id}
    {:ok, [{_, key} | _]} = Destinations.create(target, %{})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(State.table())

    %{
      env: env.id,
      org: org.id,
      conn: conn,
      key: key,
      admin: admin,
      viewer: viewer,
      now: System.system_time(:millisecond) - 600_000,
      target: target
    }
  end

  defp ray, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  # --- what arrives: Worker spans, Logpush rows, kept requests ------------------------------------------------------

  defp otlp!(c, body) do
    conn =
      conn(:post, "/otlp/v1/traces", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> c.key)

    assert %{status: 200} = KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))
    flush!(c)
  end

  # one Worker invocation of another trace, `ray` its own ray id
  defp worker!(c, ray, ms, script \\ "shop-api") do
    attrs =
      for {k, v} <- [
            {"service.name", script},
            {"cloudflare.script_name", script},
            {"cloudflare.ray_id", ray},
            {"cloudflare.outcome", "ok"},
            {"cloudflare.cpu_time_ms", 7}
          ],
          do: %{
            key: k,
            value: if(is_integer(v), do: %{intValue: "#{v}"}, else: %{stringValue: v})
          }

    span = %{
      traceId: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
      spanId: ray(),
      name: "fetch",
      kind: 2,
      startTimeUnixNano: to_string(ms * 1_000_000),
      endTimeUnixNano: to_string((ms + 30) * 1_000_000),
      attributes: attrs
    }

    resource = %{
      attributes: [%{key: "cloud.provider", value: %{stringValue: "cloudflare"}}]
    }

    otlp!(
      c,
      Jason.encode!(%{resourceSpans: [%{resource: resource, scopeSpans: [%{spans: [span]}]}]})
    )
  end

  defp logpush!(c, dataset, records) do
    {:ok, _job, token} = LogpushJobs.create(c.target, %{dataset: dataset})
    {:ok, auth} = Logpush.authenticate(token, dataset, nil)
    {:ok, st} = Logpush.open(auth)
    {:ok, st} = Logpush.feed(st, Enum.map_join(records, "\n", &Jason.encode!/1))
    {:ok, _} = Logpush.finish(st)
    flush!(c)
  end

  defp http(ray, ms, extra),
    do:
      Map.merge(
        %{
          "RayID" => ray,
          "EdgeStartTimestamp" => ms,
          "EdgeEndTimestamp" => ms + 40,
          "EdgeResponseStatus" => 200,
          "EdgeColoCode" => "AMS",
          "OriginResponseStatus" => 200,
          "OriginResponseDurationMs" => 31,
          "ClientIP" => "203.0.113.9",
          "ClientRequestPath" => "/cart?x=1",
          "ClientRequestProtocol" => "HTTP/3",
          "ClientSSLProtocol" => "TLSv1.3",
          "CacheCacheStatus" => "dynamic",
          "ZoneName" => "example.com"
        },
        extra
      )

  defp firewall(ray, ms),
    do: %{
      "RayID" => ray,
      "Datetime" => ms,
      "Action" => "block",
      "Source" => "firewallCustom",
      "RuleID" => "874a3e31",
      "Description" => "Block scanners",
      "EdgeResponseStatus" => 403,
      "EdgeColoCode" => "FRA"
    }

  # a kept request at `ms`; `edge`: the cf-ray it came with (nil: not through Cloudflare)
  defp trace!(c, ms, edge, opts \\ []) do
    <<_::48, rest::80>> = :crypto.strong_rand_bytes(16)
    parent = opts[:parent] && Base.decode16!(opts[:parent], case: :lower)

    root = %{
      id: <<1::64>>,
      parent: parent,
      name: "GET /cart",
      kind: :server,
      start: 0,
      end: 5_000_000,
      status: :ok,
      message: nil,
      attrs: %{},
      events: []
    }

    t = %{
      trace_id:
        if(opts[:parent],
          do: Base.decode16!(@trace, case: :lower),
          else: :crypto.strong_rand_bytes(16)
        ),
      root_span_id: <<1::64>>,
      parent_span_id: parent,
      tracestate: nil,
      request_id: Ket.ID.encode("req", <<ms::48, rest::80>>),
      start_unix_ns: ms * 1_000_000,
      duration_ns: 5_000_000,
      ttfb_ns: 1_000_000,
      response_end_ns: 5_000_000,
      recording: :full,
      env_id: c.env,
      span_count: 1,
      error_count: 0,
      dropped: 0,
      late: 0,
      truncated: false,
      client_request_id: nil,
      links: opts[:links] || [],
      edge:
        edge &&
          %{
            edge_kind: "cloudflare",
            edge_request_id: edge,
            edge_region: "AMS",
            edge_queue_us: 0
          },
      spans: [root],
      vars: %{
        "request.type" => "api",
        "request.method" => "GET",
        "request.listener" => "public",
        "response.status" => 200
      }
    }

    :ok = Store.write(t, %{reason: :sampled, ttl_days: 5})
    flush!(c)
    t
  end

  # the batcher's encoding into the fixture database
  defp flush!(c) do
    for {env, entries} <- IngestWALMemory.appended(),
        {table, es} <- Enum.group_by(entries, &Rows.table/1) do
      {_, data} = Rows.encode(table, env, es)

      :ok =
        Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
          columns: Rows.columns(table),
          conn: c.fx.w
        )
    end

    IngestWALMemory.reset()
  end

  defp get(c, id, extra \\ %{}, actor \\ nil),
    do:
      Ops.run(
        "request_traces.get",
        actor || c.admin,
        Map.merge(%{env_id: c.env, id: id, from: at(c.now - 3_600_000)}, extra),
        conn: c.conn
      )

  defp http_log(c, id, actor \\ nil),
    do:
      Ops.run(
        "cloudflare_edge.http_log",
        actor || c.admin,
        %{env_id: c.env, id: id, from: at(c.now - 3_600_000)},
        conn: c.conn
      )

  defp at(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # the Worker spans of `out`, by script
  defp workers(out),
    do:
      for(
        s <- out.spans,
        s.attributes["ket.source"] == "cloudflare",
        do: s.attributes["service.name"]
      )

  # --- joins --------------------------------------------------------------------------------------------------------

  test "by trace id: the Worker's outbound fetch is the parent of Ket's root", c do
    # the Worker started 12 ms before Ket's root
    otlp!(c, Fixtures.body(:traces, :camel, (c.now - 12) * 1_000_000))
    t = trace!(c, c.now, @ray <> "-AMS", parent: @outbound)

    # a Worker of the same ray id and another trace: not needed, the trace id matched
    worker!(c, @ray, c.now, "other")

    assert {:ok, out} = get(c, t.request_id)
    assert [%{name: "fetch"} = fetch, %{name: "KV GET"}, outbound, root] = out.spans
    assert fetch.span_id == @fetch and fetch.start_us == 0 and fetch.parent_span_id == nil
    assert outbound.span_id == @outbound and outbound.parent_span_id == @fetch
    assert root.parent_span_id == @outbound and root.start_us == 12_000
    assert Enum.uniq(workers(out)) == ["shop-api"]

    # what the sender wrote does not say who recorded it
    refute root.attributes["ket.source"]

    assert out.edge.worker == %{
             script: "shop-api",
             outcome: "exceededCpu",
             cpu_ms: 50,
             wall_ms: 52
           }

    # no HTTP row arrived
    assert %{source: "cloudflare", available: false, http_log: nil, security: []} = out.edge
    assert out.edge.console_url =~ "workers-and-pages/observability"

    assert {:ok, %{tree: tree}} = get(c, t.request_id, %{format: "tree"})
    assert tree =~ ~r/fetch.*GET api\.example\.com.*GET \/cart/s
  end

  test "by ray id within the window, with or without the data center", c do
    [mine, late] = [ray(), ray()]
    worker!(c, mine, c.now - 20)
    worker!(c, late, c.now + 180_000)
    t = trace!(c, c.now, mine <> "-AMS")
    far = trace!(c, c.now, late <> "-AMS")
    none = trace!(c, c.now, nil)

    assert {:ok, out} = get(c, t.request_id)
    assert workers(out) == ["shop-api"]
    # beside the root: the Worker's trace is another one
    assert [%{parent_span_id: nil}, %{parent_span_id: nil, name: "GET /cart"}] = out.spans
    assert %{outcome: "ok", cpu_ms: 7} = out.edge.worker

    assert {:ok, out} = get(c, far.request_id)
    assert workers(out) == [] and out.edge.worker == nil

    assert {:ok, out} = get(c, none.request_id)
    assert length(out.spans) == 1 and out.edge == nil

    # the ray id opens the request too, and filters the list
    for id <- [mine, mine <> "-AMS", mine <> "-FRA"] do
      assert {:ok, %{trace: %{request_id: rid}}} = get(c, id)
      assert rid == t.request_id

      assert {:ok, %{requests: [%{request_id: ^rid}]}} =
               Ops.run(
                 "request_traces.list",
                 c.admin,
                 %{env_id: c.env, edge_kind: "cloudflare", edge_request_id: id},
                 conn: c.conn
               )
    end
  end

  test "a Worker's subrequest joins through ket-edge-ray and through ParentRayID", c do
    [own, caller, sub, parent] = for _ <- 1..4, do: ray()

    # the @ket/js edge build named its invocation; Ket itself is not behind Cloudflare
    worker!(c, caller, c.now - 20, "with-sdk")
    t = trace!(c, c.now, nil, links: ["cloudflare_ray:" <> caller <> "-AMS"])
    assert {:ok, out} = get(c, t.request_id)
    assert workers(out) == ["with-sdk"]
    link = Enum.find(out.links, &(&1.kind == "cloudflare_ray"))
    assert link.id == caller <> "-AMS" and link.href == "/requests?edge=#{caller}-AMS"

    # the header wins over the zone's own HTTP row
    worker!(c, own, c.now - 10, "own")
    t = trace!(c, c.now, own <> "-AMS", links: ["cloudflare_ray:" <> caller])
    assert {:ok, out} = get(c, t.request_id)
    assert Enum.sort(workers(out)) == ["own", "with-sdk"]

    # without the header: the HTTP row of the subrequest names the Worker's own request
    worker!(c, parent, c.now - 20, "no-sdk")
    t = trace!(c, c.now, sub <> "-AMS")
    assert {:ok, out} = get(c, t.request_id)
    assert workers(out) == []

    logpush!(c, "http_requests", [
      http(sub, c.now, %{"ParentRayID" => parent, "WorkerSubrequest" => true})
    ])

    assert {:ok, out} = get(c, t.request_id)
    assert workers(out) == ["no-sdk"]
    assert %{parent_ray_id: ^parent, worker_subrequest: true} = out.edge.http_log.cloudflare
  end

  test "a failed Worker read leaves the Worker out, not the request" do
    trace = %{
      request_id: "req_x",
      edge_kind: "cloudflare",
      edge_request_id: @ray <> "-AMS",
      links: [],
      ts: DateTime.utc_now(),
      duration_us: 5_000
    }

    failed = {:error, Ket.Error.new(:unavailable, "analytics store unavailable")}
    by_ray = &Workers.by_ray(trace, "span_id", %{"env" => "e", "max" => 10}, &1)

    log =
      capture_log(fn ->
        assert by_ray.(fn _sql, _params -> failed end) == []

        # the HTTP row's read fails after the ray read found nothing
        assert by_ray.(fn sql, _ -> if sql =~ "edge_http_logs", do: failed, else: {:ok, []} end) ==
                 []
      end)

    assert log =~ "req_x is shown without its Cloudflare Worker spans"
    assert by_ray.(fn _sql, _params -> {:ok, [["w"]]} end) == [["w"]]
  end

  test "a Worker with more spans than the limit does not push out Ket's root", c do
    start = (c.now - 1_000) * 1_000_000

    spans =
      # 1 is the id of the root
      for i <- 2..5_002,
          do: %{
            traceId: @trace,
            spanId:
              i |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(16, "0"),
            name: "kv.get",
            startTimeUnixNano: to_string(start + i),
            endTimeUnixNano: to_string(start + i + 1)
          }

    resource = %{attributes: [%{key: "service.name", value: %{stringValue: "shop-api"}}]}

    otlp!(
      c,
      Jason.encode!(%{resourceSpans: [%{resource: resource, scopeSpans: [%{spans: spans}]}]})
    )

    t = trace!(c, c.now, @ray <> "-AMS", parent: @outbound)
    assert {:ok, out} = get(c, t.request_id)
    assert length(out.spans) == 5_000
    assert List.last(out.spans).name == "GET /cart"
  end

  test "a short Cloudflare window keeps the minute before the root", c do
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :cloudflare_join_window_s, 1))
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)

    otlp!(c, Fixtures.body(:traces, :camel, (c.now - 30_000) * 1_000_000))
    t = trace!(c, c.now, @ray <> "-AMS", parent: @outbound)
    assert {:ok, out} = get(c, t.request_id)
    assert hd(out.spans).span_id == @fetch
  end

  # --- the edge field and the Ops -----------------------------------------------------------------------------------

  test "the edge field: HTTP row, firewall events and the Worker's run; masked without pii:read",
       c do
    mine = ray()
    t = trace!(c, c.now, mine <> "-AMS")

    logpush!(c, "http_requests", [
      http(mine, c.now - 5, %{
        "WorkerScriptName" => "shop-api",
        "WorkerStatus" => "ok",
        "WorkerCPUTime" => 7400,
        "WorkerWallTimeUs" => 38_000
      })
    ])

    logpush!(c, "firewall_events", [
      %{firewall(mine, c.now - 5) | "Action" => "managed_challenge"}
    ])

    assert {:ok, %{edge: edge}} = get(c, t.request_id)
    assert edge.available and edge.http_log.request_id == t.request_id

    assert %{
             edge_request_id: ^mine,
             edge_kind: "cloudflare",
             edge_region: "AMS",
             status: 200,
             path: "/cart",
             downstream_proto: "HTTP/3",
             response_details: nil,
             edge_only: false,
             cloudflare: %{
               zone: "example.com",
               cache_status: "dynamic",
               origin_status: 200,
               tls_protocol: "TLSv1.3",
               parent_ray_id: nil
             }
           } = edge.http_log

    assert [
             %{
               action: "managed_challenge",
               source: "firewallCustom",
               rule_id: "874a3e31",
               rule: "Block scanners"
             }
           ] = edge.security

    assert edge.worker == %{script: "shop-api", outcome: "ok", cpu_ms: 7.4, wall_ms: 38.0}
    assert edge.console_url =~ "/example.com/security/analytics/events"

    assert {:ok, %{tree: "edge AMS 200 40.00ms (upstream 31.00ms)\n" <> _}} =
             get(c, t.request_id, %{format: "tree"})

    # the same through the Op, by every id
    for id <- [t.request_id, mine, mine <> "-AMS"] do
      assert {:ok, %{http_log: log}} = http_log(c, id)
      assert log == edge.http_log
    end

    assert {:ok, %{http_log: %{ip: nil}}} = http_log(c, mine, c.viewer)
  end

  test "a request Cloudflare ended has its row and event without a trace", c do
    [blocked, unknown] = [ray(), ray()]
    logpush!(c, "firewall_events", [firewall(blocked, c.now)])

    assert {:ok, %{available: true, http_log: log, security: [%{action: "block"}]} = out} =
             http_log(c, blocked <> "-FRA")

    assert %{edge_only: true, request_id: nil, status: 403} = log

    assert %{security_action: "block", security_rule: "Block scanners", origin_status: nil} =
             log.cloudflare

    assert out.worker == nil and out.console_url =~ "/:zone/security/analytics/events"

    list =
      &Ops.run(
        "railway_edge.list",
        c.admin,
        %{env_id: c.env, edge_kind: &1, from: at(c.now - 60_000)},
        conn: c.conn
      )

    assert {:ok, %{logs: [%{edge_request_id: ^blocked}]}} = list.("cloudflare")
    assert {:ok, %{logs: []}} = list.("railway")

    assert {:error, %{code: :not_found, message: message}} = http_log(c, unknown)
    assert message =~ unknown and message =~ "cloudflare_logpush.create"
    assert {:error, %{code: :not_found}} = http_log(c, Ket.ID.generate("req"))
  end

  test "the env-less form needs instance admin", c do
    input = %{org_id: c.org, id: ray()}

    assert {:error, %{code: :forbidden}} =
             Ops.run("cloudflare_edge.http_log_instance", c.viewer, input, conn: c.conn)
  end
end
