defmodule KetWeb.RequestIdTest do
  # 13 §12: request ids and trace headers on every public answer, traceparent adoption, and the request trace's
  # decision through `KetWeb.PathDispatch`. App env, the in-memory WAL and the trace tables: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Fixtures.KPK
  alias Ket.Ingest.RateLimit
  alias Ket.IngestWALMemory
  alias Ket.Keys
  alias Ket.Tenancy
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Traces.Settings
  alias KetWeb.{PathDispatch, RequestId}

  @parent "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

  setup do
    boot = Application.get_env(:ket, :boot)
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    Settings.invalidate("instance")

    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:ket, :trace, :decision],
        [:ket, :trace, :kept]
      ])

    on_exit(fn -> :telemetry.detach(ref) end)
    %{ref: ref}
  end

  defp dispatch(conn, opts \\ []), do: PathDispatch.call(conn, PathDispatch.init(opts))

  defp req(method, path, headers \\ [], body \\ nil) do
    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> dispatch()
  end

  defp header(conn, name), do: conn |> get_resp_header(name) |> List.first()

  defp hex_of(rid) do
    {:ok, {"req", bytes}} = Ket.ID.decode(rid)
    Base.encode16(bytes, case: :lower)
  end

  defp assert_ids(conn) do
    assert "req_" <> _ = rid = header(conn, "ket-request-id")
    assert ["00", trace, root, flags] = String.split(header(conn, "traceresponse"), "-")
    assert byte_size(trace) == 32 and byte_size(root) == 16 and flags in ["00", "01"]
    {rid, trace, flags}
  end

  test "every answer carries the three headers: 200, 404 problem, 421 misdirected, chunked" do
    conn = req(:get, "/api/v1/ops")
    assert conn.status == 200
    {rid, trace, "01"} = assert_ids(conn)
    assert header(conn, "x-request-id") == rid
    # without a traceparent the trace id is the req_ id's value
    assert trace == hex_of(rid)

    conn = req(:get, "/nope/route")
    assert conn.status == 404
    {rid, _, _} = assert_ids(conn)
    assert %{"code" => "not_found", "request_id" => ^rid} = Jason.decode!(conn.resp_body)

    conn = :get |> conn("/api/v1/ops") |> dispatch(roles: [:edge])
    assert conn.status == 421
    assert_ids(conn)

    # headers are set before any handler runs, so a streamed answer has them too
    conn = :get |> conn("/x") |> RequestId.start() |> send_chunked(200)
    assert_ids(conn)
    RequestId.finish(conn)
  end

  test "a 503 from the edge carries them too" do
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
    IngestWALMemory.set_pressure(true)
    on_exit(fn -> IngestWALMemory.set_pressure(false) end)

    conn =
      req(
        :post,
        "/i/v1/batch",
        [
          {"authorization", "Bearer " <> sk},
          {"content-type", "application/vnd.ket.kpk"}
        ],
        KPK.frame(KPK.web_events(1))
      )

    assert conn.status == 503
    {rid, _, _} = assert_ids(conn)
    assert %{"request_id" => ^rid} = Jason.decode!(conn.resp_body)
  end

  test "the client's x-request-id is echoed when valid; Ket's id stays in ket-request-id" do
    conn = req(:get, "/api/v1/ops", [{"x-request-id", "client-1.a:b"}])
    assert header(conn, "x-request-id") == "client-1.a:b"
    assert "req_" <> _ = header(conn, "ket-request-id")

    conn = req(:get, "/api/v1/ops", [{"x-request-id", "no spaces <here>"}])
    assert header(conn, "x-request-id") == header(conn, "ket-request-id")
  end

  test "a valid traceparent is adopted; invalid ones are ignored" do
    conn = req(:get, "/api/v1/ops", [{"traceparent", @parent}, {"tracestate", "k=v"}])
    {_, trace, _} = assert_ids(conn)
    assert trace == "4bf92f3577b34da6a3ce929d0e0e4736"
    refute header(conn, "traceresponse") =~ "00f067aa0ba902b7"

    for bad <- [
          String.upcase(@parent),
          "01" <> binary_part(@parent, 2, byte_size(@parent) - 2),
          "00-00000000000000000000000000000000-00f067aa0ba902b7-01",
          "00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01",
          "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7",
          "garbage"
        ] do
      conn = req(:get, "/api/v1/ops", [{"traceparent", bad}])
      {rid, trace, _} = assert_ids(conn)
      assert trace == hex_of(rid), bad
    end

    assert {<<_::128>>, <<0, 240, 103, 170, 11, 169, 2, 183>>} = RequestId.traceparent(@parent)
  end

  test "/ai/ answers air_ with the req_ id's value", _ do
    conn = req(:post, "/ai/v1/chat/completions", [{"content-type", "application/json"}], "{}")
    assert conn.status == 401
    assert "air_" <> _ = air = header(conn, "ket-request-id")
    assert "req_" <> _ = rid = header(conn, "x-request-id")
    assert {:ok, {"air", bytes}} = Ket.ID.decode(air)
    assert {:ok, {"req", ^bytes}} = Ket.ID.decode(rid)
    assert header(conn, "access-control-expose-headers") =~ "traceresponse"
  end

  test "request types by path" do
    for {path, type} <- [
          {"i/v1/batch", "ingest"},
          {"i/v1/hooks/whk_1", "webhook"},
          {"f/v1/evaluate", "flags"},
          {"ofrep/v1/evaluate/flags", "ofrep"},
          {"c/v1/fn/x", "computed"},
          {"ai/v1/chat/completions", "ai"},
          {"mcp", "mcp"},
          {"api/v1/objects/t", "objects"},
          {"oauth/token", "oauth"},
          {"api/v1/flags", "api"},
          {"acme/app.git/info/refs", "git"},
          {"r/x.json", "other"}
        ],
        do: assert(RequestId.type(String.split(path, "/")) == type, path)
  end

  test "the decision: an unauthenticated force is ignored, a pat's is kept with its spans", c do
    conn = req(:get, "/nope", [{"ket-trace", "force"}])
    rid = header(conn, "ket-request-id")
    # the instance set keeps 0 % by default
    assert_received {[:ket, :trace, :decision], _, _,
                     %{decision: :drop, reason: :pct, request_id: ^rid}}

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    m = Repo.insert!(%Member{email: "o@example.com", name: "Owner"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    {:ok, pat, _} =
      Keys.issue(%{
        kind: :pat,
        org_id: org.id,
        member_id: m.id,
        name: "p",
        expires_at: DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second),
        surfaces: ["rest"]
      })

    path = "/api/v1/orgs/#{org.id}/admin/request-traces/settings"
    conn = req(:get, path, [{"authorization", "Bearer " <> pat}, {"ket-trace", "Force"}])
    assert conn.status == 200, conn.resp_body
    rid = header(conn, "ket-request-id")

    assert_received {[:ket, :trace, :decision], _, _,
                     %{decision: :keep, reason: :forced, request_id: ^rid}}

    assert_received {[:ket, :trace, :kept], _, _,
                     %{trace: %{request_id: ^rid} = trace, env_id: nil}}

    _ = c

    [root | _] = trace.spans
    assert root.name == "GET /api/v1/orgs/:org_id/admin/request-traces/settings"
    assert root.attrs["http.response.status_code"] == 200
    assert trace.vars["auth.kind"] == "pat"
    assert trace.vars["request.op"] == "request_trace_settings.get_instance"
    assert trace.vars["request.type"] == "api"
    assert trace.vars["response.ttfb_ms"] != nil
    assert List.last(trace.spans).name == "trace.decide"

    # an expression error over REST: 400 with its position
    conn =
      :patch
      |> conn(path, Jason.encode!(%{expression: "request.type =="}))
      |> put_req_header("authorization", "Bearer " <> pat)
      |> put_req_header("content-type", "application/json")
      |> dispatch()

    assert conn.status == 400

    assert %{
             "code" => "invalid_input",
             "details" => %{"errors" => [%{"path" => "expression", "line" => 1}]}
           } =
             Jason.decode!(conn.resp_body)
  end

  test "an SDK call with the customer's traceparent: client_traced, client_sampled and customer_trace (21 §6.5)" do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    m = Repo.insert!(%Member{email: "o@example.com", name: "Owner"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    {:ok, pat, _} =
      Keys.issue(%{
        kind: :pat,
        org_id: org.id,
        member_id: m.id,
        name: "p",
        expires_at: DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second),
        surfaces: ["rest"]
      })

    path = "/api/v1/orgs/#{org.id}/admin/request-traces/settings"
    auth = [{"authorization", "Bearer " <> pat}, {"ket-trace", "force"}]
    unsampled = String.replace_suffix(@parent, "-01", "-00")

    for {headers, traced, sampled} <- [
          {[{"traceparent", @parent}], true, true},
          {[{"traceparent", unsampled}], true, false},
          {[], false, false}
        ] do
      conn = req(:get, path, auth ++ headers)
      rid = header(conn, "ket-request-id")

      assert_received {[:ket, :trace, :kept], _, _,
                       %{trace: %{request_id: ^rid} = trace}}

      assert trace.vars["trace.client_traced"] == traced
      assert trace.vars["trace.client_sampled"] == sampled

      if traced do
        assert Base.encode16(trace.trace_id, case: :lower) == "4bf92f3577b34da6a3ce929d0e0e4736"
        assert "customer_trace:4bf92f3577b34da6a3ce929d0e0e4736" in trace.links
      end
    end
  end

  test "KET_TRACES=off: ids and headers stay, nothing is recorded or decided" do
    Application.put_env(
      :ket,
      :boot,
      Keyword.put(Application.get_env(:ket, :boot, []), :traces, false)
    )

    conn = req(:get, "/api/v1/ops")
    {rid, _, "00"} = assert_ids(conn)
    refute_received {[:ket, :trace, :decision], _, _, %{request_id: ^rid}}
    assert Process.get(:ket_trace) == nil
  end
end
