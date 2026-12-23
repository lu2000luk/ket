defmodule Ket.Obs.FederationTest do
  # #400 (21 §4.4–§4.5): federated query over Ket's own tables, a fake Tempo (Ket.Test.FakeObs) and a fake peer
  # (the Ket.Obs.Federation.Peers seam) on every shared-suite backend: one trace split across the three renders as
  # one tree with each span's source; a timed-out source answers `timeout` and the rest still answer (`partial`);
  # masking for viewers without pii:read; obs.sources; the answer cache; "Import this trace" (idempotent); the
  # request detail's customer parent span from the fake vendor. The app env and the memory WAL are node-global: not
  # async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, IngestWALMemory, Integrations, Ops, Repo, Tenancy}
  alias Ket.Compliance.PII.Policy
  alias Ket.Ingest.Rows
  alias Ket.Integrations.Obs.Otlp
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.{ConnectorsFixture, FakeObs}
  alias Ket.Traces.Store

  @trace "0af7651916cd43dd8448eb211c80319c"
  @parent "a000000000000001"
  @root "b000000000000002"
  @child "b000000000000003"
  @peer_span "c000000000000004"

  defmodule FakePeer do
    @moduledoc false
    # one Ket peer; its spans and delay come from the app env (the fan-out runs in other processes)
    @behaviour Ket.Obs.Federation.Peers

    @impl true
    def sources(_target) do
      cfg = Application.get_env(:ket, __MODULE__, [])

      [
        %{
          name: "edge-ket",
          kind: "ket",
          signals: ["traces", "logs"],
          status: "ok",
          error: nil,
          query: fn
            %Ket.Obs.Query.TraceGet{} ->
              if d = cfg[:delay], do: Process.sleep(d)
              {:ok, %{"spans" => cfg[:spans] || []}}

            _ ->
              {:ok, %{"traces" => [], "logs" => []}}
          end
        }
      ]
    end
  end

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    on_exit(ConnectorsFixture.allow_hosts())
    Application.put_env(:ket, Ket.Obs.Federation, peers: FakePeer)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Obs.Federation)
      Application.delete_env(:ket, FakePeer)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: viewer.id, role: "viewer"})

    # ten minutes ago, on a whole second
    t0 = (System.os_time(:second) - 600) * 1000
    target = %{org_id: org.id, project_id: prj.id, env_id: env.id}

    f =
      FakeObs.start(
        %{
          spans: [
            span(@parent, nil, "web", "GET /checkout", t0, 400, %{
              "enduser.email" => "ada@example.com"
            }),
            # the vendor's copy of a span Ket also has: Ket's wins
            span(@root, @parent, "api-copy", "copy", t0 + 10, 300)
          ]
        },
        "tok"
      )

    on_exit(fn -> FakeObs.stop(f) end)

    {:ok, _i, _} =
      Integrations.create(
        target,
        %{
          kind: "tempo",
          name: "tempo",
          # the filter is for pulls: importing a trace by hand passes it by
          config: %{"base_url" => f.url, "pull_filter" => "severity >= 13"},
          credentials: %{"bearer_token" => "tok"}
        },
        "test"
      )

    Application.put_env(:ket, FakePeer,
      spans: [
        Otlp.view(span(@peer_span, @root, "worker", "charge card", t0 + 100, 100))
        |> Map.put("source", "ignored")
      ]
    )

    c = %{
      fx: fx,
      env: env,
      prj: prj,
      t0: t0,
      f: f,
      target: target,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r2"}
    }

    write_local!(c, [
      span(@root, @parent, "api", "POST /cart", t0 + 10, 300),
      span(@child, @root, "api", "SELECT cart", t0 + 20, 50)
    ])

    c
  end

  defp span(id, parent, service, name, start_ms, dur_ms, attrs \\ %{}),
    do: %{
      "trace_id" => @trace,
      "span_id" => id,
      "parent_span_id" => parent,
      "name" => name,
      "kind" => 2,
      "status_code" => 0,
      "status_message" => "",
      "service" => service,
      "start_ns" => start_ms * 1_000_000,
      "end_ns" => (start_ms + dur_ms) * 1_000_000,
      "attributes" => attrs,
      "resource" => %{},
      "events" => []
    }

  # pushed spans: the receiver's normalization, written into the fixture database
  defp write_local!(c, spans) do
    body = Jason.encode!(Otlp.request("traces", spans))
    {:ok, msg} = Decode.decode(:traces, :json, body)

    ctx = %{
      env_id: c.env.id,
      format: :json,
      verified: 1,
      policy: Policy.default(),
      settings: Settings.defaults(),
      retention: %{otel: 14, otel_metrics: 90},
      now_ms: System.os_time(:millisecond)
    }

    %{entries: [e | _] = entries, rejected: 0} = Normalize.run(:traces, msg, ctx)
    table = Rows.table(e)
    {_n, data} = Rows.encode(table, c.env.id, entries)

    :ok =
      Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
        columns: Rows.columns(table),
        conn: c.fx.w
      )
  end

  defp run(c, op, actor, input, extra \\ []),
    do:
      Ops.run(
        op,
        actor,
        Map.put(input, "env_id", c.env.id),
        [conn: c.fx.r, database: c.fx.db] ++ extra
      )

  defp trace_query(c, extra \\ %{}),
    do:
      Map.merge(
        %{"shape" => "trace_get", "query" => %{"trace_id" => @trace}},
        extra
      )
      |> then(&Map.put(&1, "query", Map.merge(&1["query"], window(c))))

  defp window(c), do: %{"from_ms" => c.t0 - 60_000, "to_ms" => c.t0 + 60_000}

  test "a trace split across Ket, a fake Tempo and a fake peer renders as one tree with source chips",
       c do
    # without federation: Ket's two spans, the root's parent missing
    assert {:ok, local} = run(c, "otel_traces.get", c.owner, %{"trace_id" => @trace})
    assert Enum.map(local.spans, & &1.span_id) == [@root, @child]
    assert local.start_ns == (c.t0 + 10) * 1_000_000

    assert {:ok, tr} =
             run(c, "otel_traces.get", c.owner, %{"trace_id" => @trace, "federated" => true})

    by_id = Map.new(tr.spans, &{&1.span_id, &1})
    assert Enum.map(tr.spans, & &1.span_id) == [@parent, @root, @child, @peer_span]
    assert by_id[@parent].source == "tempo" and by_id[@parent].service == "web"
    # the duplicate the vendor holds loses to Ket's own span
    assert by_id[@root].source == "local" and by_id[@root].name == "POST /cart"
    assert by_id[@peer_span].source == "edge-ket" and by_id[@peer_span].parent_span_id == @root
    # one tree: every parent is in the trace, offsets from the vendor's earlier root
    ids = MapSet.new(tr.spans, & &1.span_id)
    assert Enum.all?(tr.spans, &(&1.parent_span_id == nil or &1.parent_span_id in ids))
    assert by_id[@parent].offset_ns == 0 and by_id[@root].offset_ns == 10_000_000
    assert tr.span_count == 4 and tr.services == ["web", "api", "worker"]
    assert tr.duration_ms == 400.0

    assert Enum.map(tr.sources, &{&1.name, &1.status}) ==
             [{"local", "ok"}, {"edge-ket", "ok"}, {"tempo", "ok"}]

    parity(Enum.map(tr.spans, &{&1.span_id, &1.source}), :tree)
  end

  test "a trace only a vendor holds opens through federation; nowhere is not_found", c do
    Application.put_env(:ket, FakePeer, spans: [])

    FakeObs.add(c.f, %{
      spans: [
        %{span(@parent, nil, "web", "GET /x", c.t0, 5) | "trace_id" => String.duplicate("d", 32)}
      ]
    })

    assert {:ok, tr} =
             run(c, "otel_traces.get", c.owner, %{
               "trace_id" => String.duplicate("d", 32),
               "federated" => true
             })

    assert [%{source: "tempo", name: "GET /x"}] = tr.spans

    assert {:error, %{code: :not_found}} =
             run(c, "otel_traces.get", c.owner, %{
               "trace_id" => String.duplicate("e", 32),
               "federated" => true
             })
  end

  test "a timed-out source returns partial while the rest answers", c do
    Application.put_env(:ket, FakePeer, delay: 5_000, spans: [])

    assert {:ok, out} = run(c, "obs.query", c.owner, Map.put(trace_query(c), "timeout_ms", 1500))

    status = Map.new(out.sources, &{&1.name, &1.status})
    assert status == %{"local" => "ok", "edge-ket" => "timeout", "tempo" => "ok"}
    assert out.partial == true and out.cached == false

    assert out.result["spans"] |> Enum.map(& &1["source"]) |> Enum.sort() ==
             ["local", "local", "tempo"]
  end

  test "vendor values are masked for viewers without pii:read", c do
    assert {:ok, owner} = run(c, "obs.query", c.owner, trace_query(c))
    assert {:ok, viewer} = run(c, "obs.query", c.viewer, trace_query(c))

    email = fn out ->
      Enum.find(out.result["spans"], &(&1["span_id"] == @parent))["attributes"]["enduser.email"]
    end

    assert email.(owner) == "ada@example.com"
    refute email.(viewer) =~ "ada@example.com"
  end

  test "remote span events, links and resources are masked for viewers without pii:read", c do
    leaky =
      span(@peer_span, @root, "worker", "charge card", c.t0 + 100, 100)
      |> Map.merge(%{
        "resource" => %{"user.email" => "jane@example.com"},
        "events" => [
          %{"name" => "exception", "attributes" => %{"exception.message" => "jane@example.com"}}
        ],
        "links" => [%{"span_id" => @root, "attributes" => %{"to" => "jane@example.com"}}]
      })

    Application.put_env(:ket, FakePeer, spans: [leaky])

    q = trace_query(c, %{"sources" => ["edge-ket"]})
    assert {:ok, owner} = run(c, "obs.query", c.owner, q)
    assert {:ok, viewer} = run(c, "obs.query", c.viewer, q)

    peer = fn out -> Enum.find(out.result["spans"], &(&1["span_id"] == @peer_span)) end
    assert inspect(peer.(owner)) =~ "jane@example.com"
    refute inspect(peer.(viewer)) =~ "jane@example.com"
  end

  test "obs.sources, a source list, unknown sources and the cache", c do
    assert {:ok, %{sources: sources, max_sources: 8}} = run(c, "obs.sources", c.owner, %{})

    assert Enum.map(sources, &{&1.name, &1.type, &1.importable}) ==
             [
               {"local", "local", false},
               {"edge-ket", "peer", false},
               {"tempo", "integration", true}
             ]

    q = trace_query(c, %{"sources" => ["tempo"]})
    assert {:ok, first} = run(c, "obs.query", c.owner, q)
    assert Enum.map(first.sources, & &1.name) == ["tempo"] and first.cached == false
    assert {:ok, %{cached: true}} = run(c, "obs.query", c.owner, q)

    assert {:error, %{code: :invalid_input}} =
             run(c, "obs.query", c.owner, trace_query(c, %{"sources" => ["nope"]}))

    # a log search skips the trace-only Tempo
    assert {:ok, logs} =
             run(c, "obs.query", c.owner, %{
               "shape" => "log_search",
               "query" => window(c)
             })

    assert Enum.map(logs.sources, & &1.name) == ["local", "edge-ket"]
  end

  test "Import this trace copies the vendor's spans once", c do
    opts = [import_opts: [conn: c.fx.w, read_conn: c.fx.r, database: c.fx.db]]
    input = %{"trace_id" => @trace, "source" => "tempo"}

    assert {:error, %{code: :forbidden}} = run(c, "obs.import_trace", c.viewer, input, opts)
    assert {:ok, %{read: 2, written: 2}} = run(c, "obs.import_trace", c.owner, input, opts)
    assert {:ok, %{written: 0, deduped: 2}} = run(c, "obs.import_trace", c.owner, input, opts)

    assert {:ok, tr} = run(c, "otel_traces.get", c.owner, %{"trace_id" => @trace})
    assert @parent in Enum.map(tr.spans, & &1.span_id)

    assert {:error, %{code: :invalid_input}} =
             run(c, "obs.import_trace", c.owner, %{input | "source" => "edge-ket"}, opts)
  end

  describe "request detail" do
    setup do
      Application.put_env(:ket, Store, enabled: true)
      IngestWALMemory.reset()
      on_exit(fn -> Application.put_env(:ket, Store, enabled: false) end)
      :ok
    end

    test "shows the customer parent span from a fake vendor", c do
      t = request_trace(c)
      store!(c, t)

      assert {:ok, out} =
               Ops.run(
                 "request_traces.get",
                 c.owner,
                 %{env_id: c.env.id, id: t.request_id},
                 conn: F.db_conn(c.fx),
                 database: c.fx.db
               )

      assert %{name: "GET /checkout", service: "web", source: "tempo"} = out.customer_parent
      assert out.customer_parent.span_id == @parent

      # a request without an inbound parent has none
      t2 = request_trace(c, nil, String.duplicate("f", 32))
      store!(c, t2)

      assert {:ok, %{customer_parent: nil}} =
               Ops.run("request_traces.get", c.owner, %{env_id: c.env.id, id: t2.request_id},
                 conn: F.db_conn(c.fx),
                 database: c.fx.db
               )
    end
  end

  # a kept Ket request in the fixture's trace, called from the vendor's span `parent`
  defp request_trace(c, parent \\ @parent, trace \\ @trace) do
    t0 = System.os_time(:nanosecond) - 60_000_000_000
    <<_::48, rest::80>> = :crypto.strong_rand_bytes(16)
    rid = Ket.ID.encode("req", <<div(t0, 1_000_000)::48, rest::80>>)
    parent_bin = parent && Base.decode16!(parent, case: :lower)

    %{
      trace_id: Base.decode16!(trace, case: :lower),
      root_span_id: <<1::64>>,
      parent_span_id: parent_bin,
      tracestate: nil,
      request_id: rid,
      start_unix_ns: t0,
      duration_ns: 5_000_000,
      ttfb_ns: 1_000_000,
      response_end_ns: 4_000_000,
      recording: :full,
      env_id: c.env.id,
      span_count: 1,
      error_count: 0,
      dropped: 0,
      late: 0,
      truncated: false,
      client_request_id: "cli-#{System.unique_integer([:positive])}",
      spans: [
        %{
          id: <<1::64>>,
          parent: parent_bin,
          name: "POST /v1/flags/evaluate",
          kind: :server,
          start: 0,
          end: 5_000_000,
          status: :ok,
          message: nil,
          attrs: %{"http.response.status_code" => 200},
          events: []
        }
      ],
      vars: %{
        "request.type" => "flags",
        "request.route" => "/v1/flags/evaluate",
        "request.method" => "POST",
        "request.listener" => "public",
        "response.status" => 200
      }
    }
  end

  defp store!(c, t) do
    IngestWALMemory.reset()
    :ok = Store.write(t, %{reason: :slow, ttl_days: 7})
    [{env, entries}] = IngestWALMemory.appended()

    for {table, es} <- Enum.group_by(entries, &Rows.table/1) do
      {_n, data} = Rows.encode(table, env, es)

      :ok =
        Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
          columns: Rows.columns(table),
          conn: c.fx.w
        )
    end
  end
end
