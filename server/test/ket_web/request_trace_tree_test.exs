defmodule KetWeb.RequestTraceTreeTest do
  # 13 §15.2 (#257): golden span-name trees of recorded requests through `KetWeb.PathDispatch` (the request runs in
  # the test process): an API Op, an ingest batch, a flags evaluation, plus the links their handlers set
  # (`event_batch`, `flag_explain`, `customer_trace`). App-DB `db.query` spans are left out of the trees (their
  # number follows caches, not the pipeline). Key cache, flag snapshot, WAL and trace tables: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, IngestWALMemory, Keys, Tenancy}
  alias Ket.Fixtures.KPK
  alias Ket.Flags.Store
  alias Ket.Ingest.RateLimit
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Traces.Settings

  @sys %Actor{kind: :system}

  setup do
    Settings.invalidate("instance")
    ref = :telemetry_test.attach_event_handlers(self(), [[:ket, :trace, :kept]])
    on_exit(fn -> :telemetry.detach(ref) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    %{org: org, prj: prj, env: env, sk: sk}
  end

  defp req(method, path, headers, body \\ nil) do
    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp kept(conn) do
    rid = conn |> get_resp_header("ket-request-id") |> hd()
    assert_received {[:ket, :trace, :kept], _, _, %{trace: %{request_id: ^rid} = trace}}
    trace
  end

  defp tree(trace) do
    spans = Enum.reject(trace.spans, &(&1.name == "db.query"))
    by_parent = Enum.group_by(spans, & &1.parent)
    [root | _] = trace.spans
    {root.name, children(by_parent, root.id)}
  end

  defp children(by_parent, id) do
    by_parent
    |> Map.get(id, [])
    |> Enum.sort_by(& &1.start)
    |> Enum.map(&{&1.name, children(by_parent, &1.id)})
  end

  defp span(trace, name), do: Enum.find(trace.spans, &(&1.name == name))

  test "an API Op: route, authz, the Op with its queries, audit", c do
    m = Repo.insert!(%Member{email: "o@example.com", name: "Owner"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: "owner"})

    {:ok, pat, _} =
      Keys.issue(%{
        kind: :pat,
        org_id: c.org.id,
        member_id: m.id,
        name: "p",
        expires_at: DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second),
        surfaces: ["rest"]
      })

    path = "/api/v1/orgs/#{c.org.id}/admin/request-traces/settings"
    conn = req(:get, path, [{"authorization", "Bearer " <> pat}, {"ket-trace", "force"}])
    assert conn.status == 200, conn.resp_body
    trace = kept(conn)

    assert tree(trace) ==
             {"GET /api/v1/orgs/:org_id/admin/request-traces/settings",
              [
                {"ket.route", []},
                {"ops.authz", []},
                {"ops.run request_trace_settings.get_instance", []},
                {"audit.write", []},
                {"trace.decide", []}
              ]}

    # the Op's app-DB reads are its children, with their statement templates
    run = span(trace, "ops.run request_trace_settings.get_instance")
    assert Enum.any?(trace.spans, &(&1.name == "db.query" and &1.parent == run.id))
  end

  test "an ingest batch: read, auth, decode, consent, enrich, WAL append (linked), hooks, then the fan-out",
       c do
    body = KPK.frame(KPK.web_events(3))

    conn =
      req(
        :post,
        "/i/v1/batch",
        [
          {"authorization", "Bearer " <> c.sk},
          {"content-type", "application/vnd.ket.kpk"},
          {"ket-trace", "force"}
        ],
        body
      )

    assert conn.status == 200, conn.resp_body
    trace = kept(conn)
    {"POST /i/v1/batch", top} = tree(trace)

    assert Enum.map(top, &elem(&1, 0)) == [
             "ket.route",
             "ingest.read",
             "ingest.auth",
             "ingest.decode",
             "ingest.auth",
             "ingest.decode",
             "ingest.consent",
             "ingest.enrich",
             "ingest.wal_append",
             "ingest.hooks",
             "ingest.fan_out",
             "trace.decide"
           ]

    wal = span(trace, "ingest.wal_append")
    assert wal.kind == :producer
    assert wal.attrs["ket.link.kind"] == "event_batch"
    assert wal.attrs["ket.link.id"] == trace.request_id
    assert length(wal.attrs["ket.event.uuids"]) == 3
    assert span(trace, "ingest.enrich").attrs["ket.aggregate.count"] == 3
    assert span(trace, "ingest.fan_out").attrs["ket.phase"] == "post_response"
    assert trace.vars["request.bytes_in"] == byte_size(body)
  end

  test "a flags evaluation: snapshot (cached) and one evaluate span linked to each flag's explain view",
       c do
    for key <- ["a", "b"],
        do: {:ok, _} = Store.create(c.prj.id, %{key: key, name: key, value_type: "boolean"}, @sys)

    conn =
      req(
        :post,
        "/f/v1/evaluate",
        [
          {"authorization", "Bearer " <> c.sk},
          {"content-type", "application/json"},
          {"ket-trace", "force"}
        ],
        Jason.encode!(%{"context" => %{"user" => %{"appId" => "alice"}}})
      )

    assert conn.status == 200, conn.resp_body
    trace = kept(conn)
    {"POST /f/v1/*_path", top} = tree(trace)
    names = Enum.map(top, &elem(&1, 0))
    assert ["ket.route" | _] = names

    assert Enum.take(names -- ["ket.route", "trace.decide"], 2) == [
             "flags.snapshot",
             "flags.evaluate"
           ]

    assert span(trace, "flags.snapshot").attrs["ket.cached"] == true
    ev = span(trace, "flags.evaluate").attrs
    assert ev["ket.link.kind"] == "flag_explain"
    assert Enum.sort(ev["ket.link.ids"]) == ["flag_explain:a", "flag_explain:b"]
    assert "flags_snapshot" in trace.vars["cache.hits"]
  end

  test "an adopted traceparent links the root to the caller's own trace (customer_trace)", c do
    tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

    conn =
      req(
        :post,
        "/f/v1/evaluate",
        [
          {"authorization", "Bearer " <> c.sk},
          {"content-type", "application/json"},
          {"traceparent", tp},
          {"ket-trace", "force"}
        ],
        "{}"
      )

    trace = kept(conn)
    [root | _] = trace.spans
    assert root.attrs["ket.link.kind"] == "customer_trace"
    assert root.attrs["ket.link.id"] == "4bf92f3577b34da6a3ce929d0e0e4736"
    assert "customer_trace:4bf92f3577b34da6a3ce929d0e0e4736" in trace.links
  end
end
