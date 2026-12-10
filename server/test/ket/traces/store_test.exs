defmodule Ket.Traces.StoreTest do
  # #258 (13 §17, §18, §20): a kept trace goes through the WAL record (Ket.Traces.Store) and the batcher's encoding
  # (Ket.Ingest.Rows) into request_traces and otel_spans on every shared-suite backend; request_traces.list filters
  # and pages it, request_traces.get finds it by req_, air_, trace and client id with its span tree, links and
  # invocations; PII masking, ip_mode, per-row TTL, the WAL half-budget drop and the 256 KiB fit. DSR erasure of the
  # table runs in the generic store suites (its `ket:dsr` header). The memory WAL is node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, IngestWALMemory, Ops, Repo, Tenancy}
  alias Ket.Analytics.Janitor
  alias Ket.Ingest.{EnvConfig, Rows}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Traces.{Read, Store}

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    Application.put_env(:ket, Store, enabled: true)
    IngestWALMemory.reset()
    on_exit(fn -> Application.put_env(:ket, Store, enabled: false) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    admin = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: admin.id, role: "admin"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: viewer.id, role: "viewer"})

    %{
      env: env.id,
      org: org.id,
      conn: F.db_conn(fx),
      admin: %Actor{kind: :member, id: admin.id, org_id: org.id},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id}
    }
  end

  # a Ket.Trace.finish/0 shaped trace: root, an AI upstream span linking its air_ record, a script span linking its
  # invocation (with an event), started `ago_s` seconds ago
  defp trace(env, extra \\ %{}, vars \\ %{}, ago_s \\ 60) do
    t0 = System.os_time(:nanosecond) - ago_s * 1_000_000_000
    <<_::48, rest::80>> = :crypto.strong_rand_bytes(16)
    rid = Ket.ID.encode("req", <<div(t0, 1_000_000)::48, rest::80>>)
    {:ok, bin} = Ket.ID.decode(rid, "req")
    air = Ket.ID.encode("air", bin)
    inv = Ket.ID.generate("inv")

    Map.merge(
      %{
        trace_id: :crypto.strong_rand_bytes(16),
        root_span_id: <<1::64>>,
        parent_span_id: nil,
        tracestate: nil,
        request_id: rid,
        start_unix_ns: t0,
        duration_ns: 5_000_000,
        ttfb_ns: 1_000_000,
        response_end_ns: 4_000_000,
        recording: :full,
        env_id: env,
        span_count: 3,
        error_count: 0,
        dropped: 0,
        late: 0,
        truncated: false,
        client_request_id: "cli-#{System.unique_integer([:positive])}",
        air: air,
        inv: inv,
        spans: [
          span(1, nil, "POST /ai/v1/chat/completions", 0, 5_000_000, %{
            "http.response.status_code" => 200
          }),
          span(2, 1, "ai.upstream", 100_000, 3_900_000, %{
            "ket.link.kind" => "ai_request",
            "ket.link.id" => air
          }),
          %{
            span(3, 1, "script.invoke", 4_100_000, 4_900_000, %{
              "ket.link.kind" => "script_invocation",
              "ket.link.id" => inv,
              "ket.phase" => "post_response"
            })
            | events: [%{name: "log", at: 4_200_000, attrs: %{"msg" => "done"}}]
          }
        ],
        vars:
          Map.merge(
            %{
              "request.type" => "ai",
              "request.route" => "/ai/v1/chat/completions",
              "request.method" => "POST",
              "request.listener" => "public",
              "request.ip" => "203.0.113.77",
              "request.user_agent" => "openai-node/4.77.0",
              "request.bytes_in" => 120,
              "response.status" => 200,
              "response.bytes_out" => 900,
              "geo.country" => "IT",
              "geo.region" => "Lazio",
              "geo.city" => "Rome",
              "geo.asn" => 3269,
              "user.id" => Ket.ID.generate("usr"),
              "user.app_id" => "user-42",
              "ai.model" => "smart",
              "ai.provider" => "anthropic",
              "scripts.ids" => [Ket.ID.generate("scr")],
              "cache.hits" => ["kex"]
            },
            vars
          )
      },
      extra
    )
  end

  defp span(id, parent, name, start, stop, attrs),
    do: %{
      id: <<id::64>>,
      parent: parent && <<parent::64>>,
      name: name,
      kind: if(parent, do: :internal, else: :server),
      start: start,
      end: stop,
      status: :ok,
      message: nil,
      attrs: attrs,
      events: []
    }

  # Store.write, then the WAL record through the batcher encoding into the fixture database
  defp store!(c, t, meta \\ %{reason: :slow, ttl_days: 7}) do
    IngestWALMemory.reset()
    :ok = Store.write(t, meta)
    [{env, entries}] = IngestWALMemory.appended()

    for {table, es} <- Enum.group_by(entries, &Rows.table/1) do
      {n, data} = Rows.encode(table, env, es)
      assert n == length(es)

      :ok =
        Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
          columns: Rows.columns(table),
          conn: c.fx.w
        )
    end

    t
  end

  defp list(c, actor, input),
    do: Ops.run("request_traces.list", actor, Map.put(input, :env_id, c.env), conn: c.conn)

  defp get(c, actor, id, extra \\ %{}),
    do:
      Ops.run(
        "request_traces.get",
        actor,
        Map.merge(%{env_id: c.env, id: id}, extra),
        conn: c.conn
      )

  test "a kept trace round-trips: list filters and pages, get finds it by every id form", c do
    t1 = store!(c, trace(c.env, %{}, %{}, 120))
    t2 = store!(c, trace(c.env, %{}, %{"request.type" => "flags", "response.status" => 503}, 60))

    assert {:ok, %{requests: [r2, r1], next: nil}} = list(c, c.admin, %{})
    assert r1.request_id == t1.request_id and r2.request_id == t2.request_id

    assert r1.type == "ai" and r1.status == 200 and r1.duration_us == 4_000 and
             r1.post_us == 1_000

    assert r1.ttfb_us == 1_000 and r1.span_count == 3 and r1.keep_reason == "slow"
    assert r1.ai_request_id == t1.air and r1.invocation_ids == [t1.inv]
    assert Enum.sort(r1.link_kinds) == ["ai_request", "script_invocation"]
    # ip_mode defaults to drop
    assert r1.ip == nil and r1.distinct_id == "user-42" and r1.country == "IT"
    assert r1.env_id == c.env and r1.retention_days == 7

    assert {:ok, %{requests: [%{request_id: id2}]}} = list(c, c.admin, %{status_class: 5})
    assert id2 == t2.request_id
    assert {:ok, %{requests: [%{type: "ai"}]}} = list(c, c.admin, %{type: "ai"})
    assert {:ok, %{requests: [_, _]}} = list(c, c.admin, %{link_kind: "ai_request"})
    assert {:ok, %{requests: []}} = list(c, c.admin, %{min_duration_ms: 60})

    # the request source (owner feedback 2026-12-05): classified when recorded, filtered in the query
    assert r1.source == "ai_proxy" and r2.source == "other"
    assert {:ok, %{requests: [%{request_id: ^id2}]}} = list(c, c.admin, %{source: "other"})
    assert {:ok, %{requests: [%{source: "ai_proxy"}]}} = list(c, c.admin, %{source: "ai_proxy"})
    assert {:ok, %{requests: []}} = list(c, c.admin, %{source: "dashboard"})

    assert {:ok, %{requests: [first], next: cursor}} = list(c, c.admin, %{limit: 1})
    assert first.request_id == t2.request_id and is_binary(cursor)
    assert {:ok, %{requests: [second], next: nil}} = list(c, c.admin, %{limit: 1, after: cursor})
    assert second.request_id == t1.request_id

    trace_hex = Base.encode16(t1.trace_id, case: :lower)

    for id <- [t1.request_id, t1.air, trace_hex, t1.client_request_id] do
      assert {:ok, %{trace: %{request_id: rid}}} = get(c, c.admin, id), "lookup by #{id}"
      assert rid == t1.request_id
    end

    assert {:ok, out} = get(c, c.admin, t1.request_id)

    assert Enum.map(out.spans, & &1.name) == [
             "POST /ai/v1/chat/completions",
             "ai.upstream",
             "script.invoke"
           ]

    [root, ai, script] = out.spans
    assert root.parent_span_id == nil and ai.parent_span_id == root.span_id
    assert ai.start_us == 100 and ai.duration_us == 3_800
    assert script.phase == "post_response"
    assert [%{name: "log", offset_us: 4_200}] = script.events
    assert [%{span_id: _, attributes: %{"ket.link.kind" => "script_invocation"}}] = script.links
    assert [%{attributes: %{"ket.link.id" => air}}] = ai.links
    assert air == t1.air
    kinds = Enum.map(out.links, & &1.kind) |> Enum.sort()
    assert kinds == ["ai_request", "script_invocation"]
    assert Enum.all?(out.links, &is_binary(&1.href))

    assert {:ok, %{spans: [], tree: tree}} = get(c, c.admin, t1.request_id, %{format: "tree"})
    assert tree =~ "POST /ai/v1/chat/completions 5.00ms @0.00ms"

    assert tree =~
             "\n  script.invoke 0.80ms @4.10ms [after response, -> script_invocation #{t1.inv}]"

    assert {:error, %{code: :not_found}} = get(c, c.admin, Ket.ID.generate("req"))
    assert {:error, %{code: :invalid_input}} = get(c, c.admin, "not an id!")
  end

  test "client_traced and client_sampled (21 §6.5) are stored and read back", c do
    t1 =
      store!(
        c,
        trace(c.env, %{}, %{"trace.client_traced" => true, "trace.client_sampled" => true}, 120)
      )

    t2 = store!(c, trace(c.env, %{}, %{}, 60))

    assert {:ok, %{requests: [r2, r1]}} = list(c, c.admin, %{})
    assert r1.request_id == t1.request_id and r1.client_traced and r1.client_sampled
    assert r2.request_id == t2.request_id and not r2.client_traced and not r2.client_sampled
  end

  test "without pii:read the ip and the app user id are left out", c do
    t = store!(c, trace(c.env))
    assert {:ok, %{requests: [r]}} = list(c, c.viewer, %{})
    assert r.ip == nil and r.distinct_id == nil and r.country == "IT"
    assert {:ok, %{trace: %{ip: nil}}} = get(c, c.viewer, t.request_id)
  end

  test "ip_mode and geo_precision shape what is stored" do
    v = %{
      "request.ip" => "203.0.113.77",
      "geo.country" => "IT",
      "geo.region" => "Lazio",
      "geo.city" => "Rome",
      "geo.asn" => 1
    }

    assert {"203.0.113.77", %{city: "Rome"}} =
             Store.privacy(v, %{ip_mode: :full, geo_precision: :city})

    assert {"203.0.113.0", %{city: "", region: "Lazio"}} =
             Store.privacy(v, %{ip_mode: :truncate, geo_precision: :region})

    v6 = %{v | "request.ip" => "2001:db8:1:2:3:4:5:6"}

    assert {"2001:db8:1::", %{region: "", country: "IT"}} =
             Store.privacy(v6, %{ip_mode: :truncate, geo_precision: :country})

    assert {"", %{country: "", asn: 0}} =
             Store.privacy(v, %{ip_mode: :drop, geo_precision: :none})
  end

  test "per-row TTL expires a trace past its retention_days", c do
    old = store!(c, trace(c.env, %{}, %{}, 10 * 86_400), %{reason: :error, ttl_days: 7})
    kept = store!(c, trace(c.env, %{}, %{}, 10 * 86_400), %{reason: :error, ttl_days: 30})

    if c.fx.backend == :clickhouse,
      do: F.db_exec!(c.fx, c.conn, "OPTIMIZE TABLE request_traces FINAL"),
      else: assert({:ok, _} = Janitor.run(DateTime.utc_now(), conn: c.conn))

    range = %{from: DateTime.add(DateTime.utc_now(), -11 * 86_400), limit: 10}
    assert {:ok, %{requests: rows}} = list(c, c.admin, range)
    ids = Enum.map(rows, & &1.request_id)
    assert kept.request_id in ids
    refute old.request_id in ids
  end

  # #566 (27 §9.2): the edge and replica columns on every backend (Doris: the read goldens)
  test "edge columns are written, read and filtered; get finds a request by the edge's request id",
       c do
    prev = Application.get_env(:ket, Ket.Railway)
    node = %{replica_id: "rep-1", region: "us-west2", deployment_id: "dep-1"}
    Application.put_env(:ket, Ket.Railway, Keyword.put(prev || [], :env, node))

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.Railway, prev),
        else: Application.delete_env(:ket, Ket.Railway)
    end)

    edge = %{
      edge_kind: "railway",
      edge_request_id: "rw-req-1",
      edge_region: "europe-west4",
      edge_queue_us: 350_000,
      skew: false,
      queue?: true
    }

    slow = store!(c, trace(c.env, %{edge: edge}))

    fast =
      store!(
        c,
        trace(c.env, %{edge: %{edge | edge_request_id: "rw-req-2", edge_queue_us: 20_000}})
      )

    plain = store!(c, trace(c.env))

    assert {:ok, %{requests: rows}} = list(c, c.admin, %{})
    by = Map.new(rows, &{&1.request_id, &1})
    r = by[slow.request_id]

    assert {r.edge_kind, r.edge_request_id, r.edge_region, r.edge_queue_us} ==
             {"railway", "rw-req-1", "europe-west4", 350_000}

    assert {r.replica_id, r.replica_region, r.deployment_id} == {"rep-1", "us-west2", "dep-1"}
    p = by[plain.request_id]
    assert p.edge_kind == nil and p.edge_queue_us == nil and p.replica_region == "us-west2"

    ids = fn input ->
      {:ok, %{requests: rs}} = list(c, c.admin, input)
      rs |> Enum.map(& &1.request_id) |> Enum.sort()
    end

    assert ids.(%{min_edge_queue_ms: 200}) == [slow.request_id]
    assert ids.(%{edge_kind: "railway"}) == Enum.sort([slow.request_id, fast.request_id])
    assert ids.(%{edge_region: "europe-west4", edge_request_id: "rw-req-2"}) == [fast.request_id]

    assert length(
             ids.(%{replica_id: "rep-1", replica_region: "us-west2", deployment_id: "dep-1"})
           ) == 3

    assert ids.(%{replica_region: "asia-southeast1"}) == []

    assert {:ok, %{trace: %{request_id: rid, edge_region: "europe-west4"}}} =
             get(c, c.admin, "rw-req-1")

    assert rid == slow.request_id

    # request_trace_settings.test over stored rows sees the edge variables
    assert %{
             "edge.queue_ms" => 350,
             "edge.region" => "europe-west4",
             "replica.region" => "us-west2"
           } =
             Read.vars(r)

    refute Map.has_key?(Read.vars(p), "edge.queue_ms")
  end

  test "an env-less request is stored under the instance env and read by the instance Ops", c do
    t = store!(c, trace(nil, %{}, %{"request.type" => "oauth"}))
    assert {:ok, %{requests: []}} = list(c, c.admin, %{})

    assert {:ok, %{requests: [r]}} =
             Ops.run("request_traces.list_instance", c.admin, %{org_id: c.org}, conn: c.conn)

    assert r.request_id == t.request_id and r.env_id == nil and r.type == "oauth"

    assert {:ok, %{trace: %{request_id: rid}}} =
             Ops.run("request_traces.get_instance", c.admin, %{org_id: c.org, id: t.request_id},
               conn: c.conn
             )

    assert rid == t.request_id
  end

  test "request_trace_settings.test runs over the stored requests", c do
    t = store!(c, trace(c.env, %{}, %{"response.status" => 503}))
    store!(c, trace(c.env))

    assert {:ok, out} =
             Ops.run(
               "request_trace_settings.test",
               c.admin,
               %{env_id: c.env, expression: "response.status >= 500"},
               conn: c.conn
             )

    assert out.matches == 1
    [hit] = Enum.filter(out.results, & &1.match)
    assert hit.request_id == t.request_id and hit.values == %{"response.status" => 503}

    rows = Read.list(c.env, %{}, conn: c.conn) |> elem(1) |> Map.fetch!(:requests)
    assert Enum.all?(rows, &(Read.vars(&1)["request.type"] == "ai"))
  end

  describe "write path" do
    setup do
      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:ket, :trace, :write_dropped],
          [:ket, :trace, :truncated]
        ])

      on_exit(fn -> :telemetry.detach(ref) end)
      %{ref: ref}
    end

    test "a WAL at half its budget drops traces first, counted", %{ref: ref} do
      assert Store.admit?()
      IngestWALMemory.set_half(true)
      refute Store.admit?()
      assert_received {[:ket, :trace, :write_dropped], ^ref, %{count: 1}, %{reason: :wal}}
      IngestWALMemory.set_pressure(true)
      refute Store.admit?()
    after
      IngestWALMemory.reset()
    end

    test "a failed append is counted, not raised", c do
      IngestWALMemory.fail(true)
      assert {:error, :append} = Store.write(trace(c.env), %{reason: :slow, ttl_days: 7})
      assert_received {[:ket, :trace, :write_dropped], _, %{count: 1}, %{reason: :append}}
    after
      IngestWALMemory.reset()
    end

    test "a trace over 256 KiB loses events, then attributes, then its deepest spans", c do
      big = String.duplicate("x", 4_000)

      spans =
        for i <- 2..200,
            do: %{
              span(i, i - 1, "deep.#{i}", i, i + 1, %{"payload" => big, "http.route" => "/r"})
              | events: [%{name: "e", at: i, attrs: %{"payload" => big}}]
            }

      t = trace(c.env, %{spans: [span(1, nil, "root", 0, 300, %{}) | spans]})
      {_summary, fitted} = Store.build(t, %{reason: :slow, ttl_days: 7}, EnvConfig.default())
      assert_received {[:ket, :trace, :truncated], _, %{count: 1}, _}
      assert :erlang.external_size(fitted) < 400 * 1024
      [root | rest] = fitted
      assert root.attrs["ket.truncated"] == true
      assert Enum.all?(rest, &(&1.events == []))
      # attributes go deepest first, until it fits
      assert Enum.find(rest, &(&1.name == "deep.200")).attrs == %{}
      assert Enum.find(rest, &(&1.name == "deep.2")).attrs["payload"] == big
    end
  end
end
