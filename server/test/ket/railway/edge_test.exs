defmodule Ket.Railway.EdgeTest do
  # #567 (27 §10, §11.1): Railway's HTTP logs in edge_http_logs and Railway's spans in otel_spans, against
  # Ket.Test.FakeRailway's HTTP log pages on every shared-suite backend (Doris: the DDL and DSR goldens): each edge
  # sync mode stores the expected rows (OR batches of ≤ 50 ids, edge-only rows only for ids no kept trace has), the
  # on-demand fetch of request_traces.get with its negative cache, imported edge spans as the parents of Ket's root,
  # DSR erasure of a user's edge rows, and the railway_edge Ops. Kept traces go through Ket.Traces.Store and the
  # batcher encoding. Each test reads its own time window: the fixture database is shared by the module.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, IngestWALMemory, Integrations, Ops, Railway, Repo, Tenancy}
  alias Ket.Compliance.DSR.{CH, Stores}
  alias Ket.Compliance.Subject
  alias Ket.Ingest.Rows
  alias Ket.QueryFixture, as: F
  alias Ket.Railway.{Budget, Edge, Env, Mapping, Poller}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeRailway
  alias Ket.Traces.{Settings, Store}

  @env_fixture Path.expand("../../fixtures/railway/env/new.json", __DIR__)
  @project "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10"
  @environment "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71"
  @service "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6"
  # RAILWAY_DEPLOYMENT_ID of the env fixture: the deployment_id of every trace this node keeps
  @dep "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d"
  @r1 "0f1e2d3c-4b5a-4968-8776-655443322110"
  @min 60_000

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    # unlinked: the setup_all process exits
    {:ok, slots} = Agent.start(fn -> 0 end)
    %{fx: fx, slots: slots}
  end

  setup %{fx: fx, slots: slots} do
    saved = Application.get_env(:ket, Ket.Railway)
    fake = FakeRailway.start()
    rw = @env_fixture |> File.read!() |> Jason.decode!() |> Env.read()
    Application.put_env(:ket, Ket.Railway, env: rw, api_url: fake.url, allow_hosts: ["127.0.0.1"])
    Application.put_env(:ket, Store, enabled: true)

    on_exit(fn ->
      FakeRailway.stop(fake)
      Application.put_env(:ket, Ket.Railway, saved || [])
      Application.put_env(:ket, Store, enabled: false)
    end)

    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    token = "rw-edge-" <> suffix
    on_exit(fn -> Budget.reset(Budget.key(token)) end)

    FakeRailway.put_token(fake, token, %{
      kind: :project,
      project_id: @project,
      environment_id: @environment,
      service_id: @service
    })

    {:ok, org} = Tenancy.create_org(%{slug: "rwe-" <> suffix, name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    admin = Repo.insert!(%Member{email: "a-#{suffix}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: admin.id, role: "admin"})
    viewer = Repo.insert!(%Member{email: "v-#{suffix}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: viewer.id, role: "viewer"})

    check = %{kind: "project", project_id: @project, environment_id: @environment, workspaces: []}

    {:ok, i, _} =
      Railway.connect(%{org_id: org.id}, %{token: token, env_id: env.id}, check, "test")

    {:ok, i} = Poller.cancel_backfill(i, i.config["services"])

    # every test its own 10-minute slot (the fixture database is the module's, the kept-trace query reads every env)
    slot = Agent.get_and_update(slots, &{&1 + 1, &1 + 1})
    now = System.system_time(:millisecond) - slot * 10 * @min
    {:ok, world} = Agent.start_link(fn -> %{logs: %{}, spans: [], traces: []} end)
    handlers(fake, world)

    c = %{
      fx: fx,
      fake: fake,
      world: world,
      i: i,
      org: org.id,
      env: env.id,
      conn: F.db_conn(fx),
      now: now,
      suffix: suffix,
      admin: %Actor{kind: :member, id: admin.id, org_id: org.id},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id}
    }

    Map.put(c, :sink, sink(c))
  end

  # --- the fake: HTTP logs by filter, tracing, traces ---------------------------------------------------------------

  defp handlers(fake, world) do
    FakeRailway.respond(fake, "KetHttpLogs", fn vars, _ ->
      logs = Agent.get(world, & &1.logs) |> Map.values()

      picked =
        case vars["filter"] do
          "@requestId:" <> _ = f ->
            ids =
              f |> String.split(" OR ") |> Enum.map(&String.replace_prefix(&1, "@requestId:", ""))

            Enum.filter(logs, &(&1["requestId"] in ids))

          "@httpStatus:>=500" ->
            Enum.filter(logs, &(&1["httpStatus"] >= 500))

          nil ->
            logs
        end

      %{"httpLogs" => Enum.filter(picked, &(&1["deploymentId"] == vars["deploymentId"]))}
    end)

    FakeRailway.respond(fake, "KetTracingStatus", fn _, _ ->
      %{
        "tracingStatus" => [
          %{
            "serviceId" => @service,
            "lastEdgeSpanAt" => "2026-12-10T10:00:00Z",
            "lastServiceSpanAt" => nil
          }
        ]
      }
    end)

    FakeRailway.respond(fake, "KetTraces", fn _, _ ->
      %{"traces" => Agent.get(world, & &1.traces)}
    end)

    FakeRailway.respond(fake, "KetTrace", fn vars, _ ->
      %{"trace" => Enum.filter(Agent.get(world, & &1.spans), &(&1["traceId"] == vars["traceId"]))}
    end)
  end

  defp put_logs(c, logs) do
    by_id = Map.new(logs, &{&1["requestId"], &1})
    Agent.update(c.world, fn w -> %{w | logs: Map.merge(w.logs, by_id)} end)
  end

  defp log(id, status, ts, extra \\ %{}),
    do:
      Map.merge(
        %{
          "requestId" => id,
          "timestamp" => iso(ts),
          "method" => "POST",
          "path" => "/ai/v1/chat/completions?api_key=secret",
          "host" => "ket.example.com",
          "httpStatus" => status,
          "totalDuration" => 41,
          "upstreamRqDuration" => 33,
          "edgeRegion" => "us-west2",
          "upstreamAddress" => "[fd12::7]:8080",
          "upstreamErrors" => "",
          "upstreamProto" => "HTTP/1.1",
          "downstreamProto" => "HTTP/2.0",
          "srcIp" => "203.0.113.9",
          "clientUa" => "curl/8.5.0",
          "rxBytes" => 120,
          "txBytes" => 2048,
          "responseDetails" => "",
          "deploymentId" => @dep,
          "deploymentInstanceId" => @r1
        },
        extra
      )

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # --- kept traces through Ket.Traces.Store ------------------------------------------------------------------------

  # a kept request of `env` at `ms` through Railway's edge with request id `eid`; `parent`: the root adopted the
  # edge's traceparent (its parent span id, 16 hex)
  defp trace(env, ms, eid, opts \\ []) do
    t0 = ms * 1_000_000
    <<_::48, rest::80>> = :crypto.strong_rand_bytes(16)
    rid = Ket.ID.encode("req", <<ms::48, rest::80>>)
    parent = opts[:parent] && Base.decode16!(opts[:parent], case: :lower)

    %{
      trace_id: opts[:trace_id] || :crypto.strong_rand_bytes(16),
      root_span_id: <<1::64>>,
      parent_span_id: parent,
      tracestate: nil,
      request_id: rid,
      start_unix_ns: t0,
      duration_ns: 5_000_000,
      ttfb_ns: 1_000_000,
      response_end_ns: 5_000_000,
      recording: :full,
      env_id: env,
      span_count: 2,
      error_count: 0,
      dropped: 0,
      late: 0,
      truncated: false,
      client_request_id: nil,
      edge: %{
        edge_kind: "railway",
        edge_request_id: eid,
        edge_region: "us-west2",
        edge_queue_us: 1_500
      },
      spans: [
        span(1, parent, "POST /ai/v1/chat/completions", 0, 5_000_000),
        span(2, <<1::64>>, "ai.upstream", 100_000, 4_000_000)
      ],
      vars: %{
        "request.type" => "ai",
        "request.route" => "/ai/v1/chat/completions",
        "request.method" => "POST",
        "request.listener" => "public",
        "response.status" => 200,
        "user.id" => opts[:user] || Ket.ID.generate("usr")
      }
    }
  end

  defp span(id, parent, name, start, stop),
    do: %{
      id: <<id::64>>,
      parent: parent,
      name: name,
      kind: if(id == 1, do: :server, else: :internal),
      start: start,
      end: stop,
      status: :ok,
      message: nil,
      attrs: %{},
      events: []
    }

  defp store!(c, traces) do
    IngestWALMemory.reset()
    for t <- traces, do: :ok = Store.write(t, %{reason: :sampled, ttl_days: 5})

    for {env, entries} <- IngestWALMemory.appended(),
        env == c.env,
        do: :ok = c.sink.(env, entries)

    traces
  end

  # the batcher's encoding into the fixture database
  defp sink(c) do
    fn env_id, entries ->
      for {table, es} <- Enum.group_by(entries, &Rows.table/1) do
        {_n, data} = Rows.encode(table, env_id, es)

        :ok =
          Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
            columns: Rows.columns(table),
            conn: c.fx.w
          )
      end

      :ok
    end
  end

  # --- runs and reads -----------------------------------------------------------------------------------------------

  defp sync(c, mode, cursor \\ nil) do
    i = Repo.get!(Integrations.Integration, c.i.id)
    {:ok, i, _} = Edge.update_settings(i, %{edge_sync: mode})
    {:ok, inst} = Integrations.resolved(i, nil)
    ctx = Poller.context(i, inst, c.now, sink: c.sink, nodes: [], conn: c.conn)

    cursor =
      cursor || %{"services" => %{@service => %{"public" => true, "deployment_id" => @dep}}}

    Edge.sync(ctx, cursor)
  end

  defp rows(c, ids) do
    table = Ket.Analytics.dialect().final("#{c.fx.db}.edge_http_logs")

    sql = """
    SELECT edge_request_id, toString(env_id), toString(request_id), toString(user_id), edge_only, status, path, ip,
      retention_days
    FROM #{table} WHERE edge_request_id IN {ids:Array(String)} ORDER BY edge_request_id
    """

    {:ok, %{rows: rows}} = Ket.Analytics.query({sql, %{"ids" => ids}}, conn: c.fx.w)

    for [eid, env, rid, user, only, status, path, ip, days] <- rows,
        do: %{
          id: eid,
          env: Ket.ID.encode("env", Ecto.UUID.dump!(env)),
          request_id: rid,
          user_id: user,
          edge_only: int(only),
          status: int(status),
          path: path,
          ip: ip,
          retention_days: int(days)
        }
  end

  defp int(n) when is_integer(n), do: n
  defp int(s) when is_binary(s), do: String.to_integer(s)

  defp uuid("req_" <> _ = id), do: id |> Ket.ID.decode("req") |> elem(1) |> Ecto.UUID.cast!()
  defp uuid("usr_" <> _ = id), do: id |> Ket.ID.decode("usr") |> elem(1) |> Ecto.UUID.cast!()

  defp http_calls(c, op \\ "KetHttpLogs"),
    do: c.fake |> FakeRailway.calls() |> Enum.filter(&(&1.op == op))

  defp ids(c, names), do: Enum.map(names, &"#{&1}-#{c.suffix}")

  # --- edge sync ----------------------------------------------------------------------------------------------------

  describe "edge sync (27 §10.2)" do
    test "kept: the kept traces' logs in OR batches of at most 50, matched to their trace", c do
      ids = for n <- 1..55, do: "k#{n}-#{c.suffix}"
      user = Ket.ID.generate("usr")
      [t1 | _] = traces = for id <- ids, do: trace(c.env, c.now - 2 * @min, id, user: user)
      store!(c, traces)
      put_logs(c, for(id <- ids, do: log(id, 200, c.now - 2 * @min)))

      assert {:ok, cursor, [{%{id: @service}, 0}]} = sync(c, "kept")
      assert cursor["wm"]["edge"] == c.now and cursor["edge"]["stored"] == 55

      batches =
        for %{vars: v} <- http_calls(c),
            do: v["filter"] |> String.split(" OR ") |> length()

      assert Enum.sort(batches) == [5, 50]
      assert Enum.all?(http_calls(c), &(&1.vars["deploymentId"] == @dep))

      stored = rows(c, ids)
      assert length(stored) == 55
      first = Enum.find(stored, &(&1.id == hd(ids)))
      assert first.request_id == uuid(t1.request_id) and first.user_id == uuid(user)
      assert first.env == c.env and first.edge_only == 0 and first.retention_days == 5
      # the query string is stripped; the IP per the env's ip_mode
      assert first.path == "/ai/v1/chat/completions" and first.ip != "203.0.113.9"

      # the next run asks only for what is not matched yet
      before = length(http_calls(c))
      assert {:ok, _, _} = sync(c, "kept", cursor)
      assert length(http_calls(c)) == before
    end

    test "errors: 5xx at the edge; edge-only rows only for ids no kept trace has", c do
      [kept, only, ok] = ids(c, ["kept", "only", "ok"])
      [t] = store!(c, [trace(c.env, c.now - @min, kept)])

      put_logs(c, [
        log(kept, 503, c.now - @min),
        log(only, 502, c.now - @min, %{
          "upstreamErrors" => "connection refused",
          "upstreamRqDuration" => 0
        }),
        log(ok, 200, c.now - @min)
      ])

      assert {:ok, cursor, [{_, 1}]} = sync(c, "errors")
      assert cursor["edge"]["edge_only"] == 1

      assert [%{id: ^kept} = k, %{id: ^only} = o] = rows(c, [kept, only, ok])

      assert k.edge_only == 0 and k.request_id == uuid(t.request_id) and k.env == c.env and
               k.status == 503

      # a request Ket never saw: the instance env, no request, the env's request trace TTL
      assert o.edge_only == 1 and o.env == Store.instance_env() and o.status == 502
      assert o.request_id == "00000000-0000-0000-0000-000000000000"
      assert o.retention_days == Settings.compiled(nil).ttl_days
    end

    test "an edge-only row is replaced once its kept trace shows up in a later run", c do
      [late] = ids(c, ["late"])
      put_logs(c, [log(late, 503, c.now - @min)])

      assert {:ok, _, [{_, 1}]} = sync(c, "errors")
      assert [%{edge_only: 1} = o] = rows(c, [late])
      assert o.env == Store.instance_env()

      # the trace was flushed after the first run: the log is stored again in the trace's env, one row left
      [t] = store!(c, [trace(c.env, c.now - @min, late)])
      assert {:ok, _, [{_, 0}]} = sync(c, "errors")
      assert [%{edge_only: 0} = k] = rows(c, [late])
      assert k.env == c.env and k.request_id == uuid(t.request_id)
    end

    test "all: every log of the window, edge-only where no kept trace has it; off: nothing", c do
      [kept, other] = ids(c, ["kept", "other"])
      store!(c, [trace(c.env, c.now - @min, kept)])
      put_logs(c, [log(kept, 200, c.now - @min), log(other, 200, c.now - @min)])

      assert {:ok, _, [{_, 0}]} = sync(c, "off")
      assert http_calls(c) == [] and rows(c, [kept, other]) == []

      assert {:ok, cursor, [{_, 0}]} = sync(c, "all")
      refute cursor["edge"]["sampled"]
      assert [%{id: ^kept, edge_only: 0}, %{id: ^other, edge_only: 1}] = rows(c, [kept, other])
    end

    test "the poller plans the edge stream for public services, not when off", c do
      i = Repo.get!(Integrations.Integration, c.i.id)
      {:ok, inst} = Integrations.resolved(i, nil)
      ctx = Poller.context(i, inst, c.now, nodes: [])
      public = %{"services" => %{@service => %{"public" => true, "deployment_id" => @dep}}}

      {streams, _} = Poller.plan(ctx, public, 1000)
      assert %{priority: 7, calls: 1, every_s: 60} = Enum.find(streams, &(&1.name == "edge"))
      {streams, _} = Poller.plan(ctx, %{}, 1000)
      refute Enum.find(streams, &(&1.name == "edge"))

      {:ok, i, _} = Edge.update_settings(i, %{edge_sync: "off"})
      ctx = Poller.context(i, inst, c.now, nodes: [])
      {streams, _} = Poller.plan(ctx, public, 1000)
      refute Enum.find(streams, &(&1.name == "edge"))

      assert [
               %{
                 name: "railway.http.errors_edge_only",
                 kind: "counter",
                 acc: true,
                 points: [{_, 2.0}]
               }
             ] =
               Mapping.edge_only(%{id: @service, name: "ket"}, c.now, 2)
    end
  end

  # --- spans --------------------------------------------------------------------------------------------------------

  describe "edge spans (27 §10.3)" do
    test "imported edge spans become the parents of Ket's root in the span tree", c do
      [eid] = ids(c, ["traced"])
      tid = :crypto.strong_rand_bytes(16)
      hex = Base.encode16(tid, case: :lower)
      edge_span = "00000000000000e1"
      t0 = c.now - 2 * @min

      [t] = store!(c, [trace(c.env, t0, eid, trace_id: tid, parent: edge_span)])
      put_logs(c, [log(eid, 200, t0)])

      Agent.update(c.world, fn w ->
        %{
          w
          | traces: [%{"traceId" => hex, "hasEdge" => true, "startedAt" => iso(t0)}],
            spans: [
              rspan(
                hex,
                {"00000000000000c1", nil},
                "GET /checkout",
                {"shop", "other-svc", ""},
                {t0 - 20, 60}
              ),
              rspan(
                hex,
                {edge_span, "00000000000000c1"},
                "edge",
                {"ket", @service, "edge"},
                {t0 - 5, 15}
              ),
              # Ket's own span as Railway recorded it: not imported
              rspan(hex, {"0000000000000001", edge_span}, "ket", {"ket", @service, ""}, {t0, 5})
            ]
        }
      end)

      assert {:ok, cursor, _} = sync(c, "kept")
      assert cursor["edge"]["spans"] == 2 and cursor["edge"]["tracing"] == true

      {:ok, out} =
        Ops.run("request_traces.get", c.admin, %{env_id: c.env, id: t.request_id}, conn: c.conn)

      assert [shop, edge, root, child] = out.spans
      assert shop.name == "GET /checkout" and shop.parent_span_id == nil
      assert edge.span_id == edge_span and edge.parent_span_id == shop.span_id
      assert edge.attributes["railway.component"] == "edge"
      assert root.parent_span_id == edge_span and child.parent_span_id == root.span_id
      assert out.edge.available and out.edge.http_log.edge_request_id == eid
    end
  end

  defp rspan(tid, {id, parent}, name, {service, sid, component}, {start_ms, dur_ms}),
    do: %{
      "traceId" => tid,
      "spanId" => id,
      "parentSpanId" => parent,
      "name" => name,
      "kind" => "SPAN_KIND_SERVER",
      "component" => component,
      "startedAt" => iso(start_ms),
      "durationMs" => dur_ms * 1.0,
      "statusCode" => "STATUS_CODE_UNSET",
      "statusMessage" => "",
      "spanAttributes" => %{"http.route" => "/x"},
      "resourceAttributes" => %{},
      "events" => [],
      "serviceId" => sid,
      "serviceName" => service,
      "deploymentId" => @dep,
      "deploymentInstanceId" => @r1
    }

  # --- on demand and Ops --------------------------------------------------------------------------------------------

  describe "on demand (27 §10.2, §11.1)" do
    test "request_traces.get fetches a missing log once, stores it, and caches a miss for a minute",
         c do
      [found, missing] = ids(c, ["found", "missing"])
      [t1, t2] = store!(c, [trace(c.env, c.now, found), trace(c.env, c.now, missing)])
      put_logs(c, [log(found, 200, c.now)])

      get =
        &Ops.run("request_traces.get", &1, Map.merge(%{env_id: c.env, id: &2}, &3),
          conn: c.conn,
          sink: c.sink
        )

      assert {:ok, %{edge: edge}} = get.(c.admin, t1.request_id, %{})
      assert edge.available and edge.fetched_at != nil and edge.http_log.status == 200

      assert edge.http_log.request_id == t1.request_id and
               edge.http_log.path == "/ai/v1/chat/completions"

      assert [%{vars: %{"filter" => "@requestId:" <> ^found, "beforeLimit" => 5}}] = http_calls(c)

      # stored now: read from the table, no call
      assert {:ok, %{edge: %{available: true, fetched_at: nil}, tree: tree}} =
               get.(c.admin, t1.request_id, %{format: "tree"})

      assert tree =~ ~r/\Aedge us-west2 200 41\.00ms \(upstream 33\.00ms\)\nPOST/
      assert length(http_calls(c)) == 1

      assert {:ok, %{edge: %{available: false, http_log: nil}}} =
               get.(c.admin, t2.request_id, %{})

      assert {:ok, %{edge: %{available: false}}} = get.(c.admin, t2.request_id, %{})
      assert length(http_calls(c)) == 2

      # a viewer reads it too (masked per pii:read)
      assert {:ok, %{edge: %{available: true, http_log: %{ip: nil}}}} =
               get.(c.viewer, t1.request_id, %{})
    end

    test "railway_edge.http_log by edge id, req_ id and for an edge-only request", c do
      [kept, only] = ids(c, ["kept", "only"])
      [t] = store!(c, [trace(c.env, c.now - @min, kept)])
      put_logs(c, [log(kept, 200, c.now - @min), log(only, 502, c.now - @min)])
      assert {:ok, _, _} = sync(c, "errors")

      run =
        &Ops.run("railway_edge.http_log", c.admin, %{env_id: &1, id: &2},
          conn: c.conn,
          sink: c.sink
        )

      assert {:ok, %{available: true, http_log: %{edge_request_id: ^kept} = l}} =
               run.(c.env, t.request_id)

      assert l.request_id == t.request_id and not l.edge_only
      assert {:ok, %{http_log: %{request_id: rid}}} = run.(c.env, kept)
      assert rid == t.request_id

      # an edge-only row of Ket's own service is in the instance env
      assert {:ok, row} = Edge.stored(Store.instance_env(), only, conn: c.conn)
      assert %{edge_only: true, status: 502, request_id: nil} = Edge.view(row, [])

      assert {:error, %{code: :not_found}} = run.(c.env, Ket.ID.generate("req"))
    end

    test "railway_edge_settings.get and update", c do
      org = %{org_id: c.org, id: c.i.id}

      assert {:ok,
              %{edge_sync: "errors", edge_spans: true, edge_all_max_per_s: 500, last_sync: nil}} =
               Ops.run("railway_edge_settings.get", c.admin, org)

      assert {:ok, %{edge_sync: "all", edge_all_max_per_s: 50}} =
               Ops.run(
                 "railway_edge_settings.update",
                 c.admin,
                 Map.merge(org, %{edge_sync: "all", edge_all_max_per_s: 50})
               )

      assert {:ok, %{edge_sync: "all"}} = Ops.run("railway_edge_settings.get", c.admin, org)
      # the poller saves the cursor; last_sync reads it
      assert {:ok, cursor, _} = sync(c, "all")
      assert %{stored: 0, sampled: false, edge_only: 0} = Edge.last_sync(%{c.i | cursor: cursor})

      assert {:error, %{code: :invalid_input}} =
               Ops.run("railway_edge_settings.update", c.admin, Map.put(org, :edge_sync, "some"))

      assert {:error, %{code: :forbidden}} =
               Ops.run("railway_edge_settings.update", c.viewer, Map.put(org, :edge_sync, "off"))
    end
  end

  # --- the list (#568) ----------------------------------------------------------------------------------------------

  describe "the list (27 §11.2, #568)" do
    test "railway_edge.list and list_instance: filters, edge only, paging; http_log_instance",
         c do
      [k1, k2, only] = ids(c, ["l1", "l2", "lonly"])
      [t1, _t2] = store!(c, [trace(c.env, c.now - 2 * @min, k1), trace(c.env, c.now - @min, k2)])

      put_logs(c, [
        log(k1, 503, c.now - 2 * @min),
        log(k2, 500, c.now - @min, %{"edgeRegion" => "europe-west4"}),
        log(only, 502, c.now - @min, %{"upstreamErrors" => "connection refused"})
      ])

      assert {:ok, _, _} = sync(c, "errors")
      range = %{from: iso(c.now - 5 * @min), to: iso(c.now)}
      run = fn op, input -> Ops.run(op, c.admin, Map.merge(range, input), conn: c.conn) end

      assert {:ok, %{logs: [%{edge_request_id: ^k2}, l1], next: nil}} =
               run.("railway_edge.list", %{env_id: c.env})

      assert l1.edge_request_id == k1 and l1.request_id == t1.request_id and l1.status == 503
      refute l1.edge_only

      # paged by (ts, edge id)
      assert {:ok, %{logs: [%{edge_request_id: ^k2}], next: next}} =
               run.("railway_edge.list", %{env_id: c.env, limit: 1})

      assert {:ok, %{logs: [%{edge_request_id: ^k1}], next: nil}} =
               run.("railway_edge.list", %{env_id: c.env, limit: 1, after: next})

      assert {:ok, %{logs: [%{edge_request_id: ^k2}]}} =
               run.("railway_edge.list", %{env_id: c.env, edge_region: "europe-west4"})

      assert {:ok, %{logs: [%{edge_request_id: ^k1}]}} =
               run.("railway_edge.list", %{env_id: c.env, status: 503, edge_only: false})

      assert {:ok, %{logs: []}} = run.("railway_edge.list", %{env_id: c.env, status_class: 2})
      assert {:ok, %{logs: []}} = run.("railway_edge.list", %{env_id: c.env, edge_only: true})

      # Ket's own service's edge-only rows are env-less: the instance Ops
      assert {:ok, %{logs: [%{edge_request_id: ^only, edge_only: true, request_id: nil}]}} =
               run.("railway_edge.list_instance", %{org_id: c.org, edge_only: true})

      assert {:ok, %{available: true, http_log: %{upstream_errors: "connection refused"}} = e} =
               Ops.run("railway_edge.http_log_instance", c.admin, %{org_id: c.org, id: only},
                 conn: c.conn
               )

      assert e.console_url ==
               "https://railway.com/project/#{@project}/service/#{@service}?environmentId=#{@environment}"

      assert {:error, %{code: :forbidden}} =
               Ops.run("railway_edge.list_instance", c.viewer, %{org_id: c.org}, conn: c.conn)

      assert {:error, %{code: :invalid_input}} =
               run.("railway_edge.list", %{env_id: c.env, after: "not-a-cursor"})
    end
  end

  # --- DSR ----------------------------------------------------------------------------------------------------------

  test "DSR erasure removes a user's edge rows, by user and by the user's request traces", c do
    [mine, other] = ids(c, ["mine", "other"])
    user = Ket.ID.generate("usr")
    store!(c, [trace(c.env, c.now - @min, mine, user: user), trace(c.env, c.now - @min, other)])
    put_logs(c, [log(mine, 200, c.now - @min), log(other, 200, c.now - @min)])
    assert {:ok, _, _} = sync(c, "kept")
    assert length(rows(c, [mine, other])) == 2

    subject = %Subject{env_id: c.env, user_ids: [user]}
    assert {:ok, 1} = CH.count_linked("edge_http_logs", subject, conn: c.conn)
    assert {:ok, n} = Stores.Otel.erase([subject], conn: c.conn)
    assert n >= 3
    assert {:ok, 0} = Stores.Otel.verify(subject, conn: c.conn)
    assert [%{id: ^other}] = rows(c, [mine, other])
  end
end
