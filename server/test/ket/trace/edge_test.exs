defmodule Ket.Trace.EdgeTest do
  # #566 (27 §9): Railway's edge headers on request traces. Trust through the `railway` proxy preset (an edge peer is
  # recorded, a private-network peer is ignored), parsing and normalizing, the edge queue time with skew and its
  # clamp, the node facts, root span and resource attributes, and a request trace expression on edge.queue_ms that
  # keeps the right fixture requests through the real request path. Changes the node's Railway and proxy config and
  # the instance trace settings: not async.
  use Ket.RepoCase, async: false

  alias Ket.Otel.Export.Build
  alias Ket.Trace.Edge
  alias Ket.Traces.Settings

  @edge_peer {203, 0, 113, 9}
  @private_peer {10, 0, 0, 5}
  @node %{replica_id: "rep-1", region: "us-west2", deployment_id: "dep-1"}

  setup do
    prev = Application.get_env(:ket, Ket.Railway)
    Application.put_env(:ket, Ket.Railway, Keyword.put(prev || [], :env, @node))

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.Railway, prev),
        else: Application.delete_env(:ket, Ket.Railway)
    end)

    :ok
  end

  # whole milliseconds, like the edge's X-Request-Start
  defp now_ns, do: System.os_time(:millisecond) * 1_000_000

  defp headers(start_ms, extra \\ []) do
    [
      {"x-railway-request-id", "Rk3xvBq2SmyQ0aZ1L5cJtw"},
      {"x-railway-edge", "railway/europe-west4"},
      {"x-request-start", Integer.to_string(start_ms)},
      {"x-real-ip", "198.51.100.20"}
    ] ++ extra
  end

  test "edge headers count from an edge peer and are ignored from a private-network peer" do
    start = now_ns()
    h = headers(div(start, 1_000_000) - 250)

    edge = Ket.Proxy.resolve(@edge_peer, h)
    assert "railway" in edge.presets and Ket.Proxy.ntoa(edge.client) == "198.51.100.20"

    assert %{
             edge_kind: "railway",
             edge_request_id: "Rk3xvBq2SmyQ0aZ1L5cJtw",
             edge_region: "europe-west4",
             edge_queue_us: q,
             skew: false
           } = Edge.read(edge.presets, h, start)

    assert q == 250_000

    # another service of the project could set the same headers: not trusted, nothing recorded
    private = Ket.Proxy.resolve(@private_peer, h)
    refute private.trusted
    assert Edge.read(private.presets, h, start) == nil
    assert Edge.columns(nil).edge_kind == "" and Edge.columns(nil).replica_region == "us-west2"
  end

  test "parsing: invalid ids dropped, regions normalized, nothing without the edge's own headers" do
    start = now_ns()
    ms = div(start, 1_000_000)

    assert Edge.read(["railway"], [{"x-request-start", "#{ms}"}], start) == nil

    bad = [{"x-railway-request-id", "bad id!"}, {"x-railway-edge", "us-east4-eqdc4a"}]

    assert %{edge_request_id: "", edge_region: "us-east4-eqdc4a", queue?: false} =
             Edge.read(["railway"], bad, start)

    long = [{"x-railway-request-id", String.duplicate("a", 129)}, {"x-railway-edge", "<script>"}]
    assert Edge.read(["railway"], long, start) == nil

    # other presets do not own Railway's headers
    assert Edge.read(["cloudflare"], headers(ms), start) == nil
  end

  test "the queue time: ms, seconds and t= forms; skew stores 0 with ket.edge.skew; clamped to 15 minutes" do
    start = 1_765_000_000_000_000_000
    ms = div(start, 1_000_000)

    assert Edge.queue("#{ms - 40}", start) == {40_000, false, true}
    assert Edge.queue("t=#{div(ms, 1000) - 1}", start) == {1_000_000, false, true}
    assert Edge.queue("#{(ms - 40) * 1000}", start) == {40_000, false, true}
    assert Edge.queue("#{ms + 900}", start) == {0, true, true}
    assert Edge.queue("#{ms - 3_600_000}", start) == {900_000_000, false, true}
    assert Edge.queue("soon", start) == {0, false, false}
    assert Edge.queue(nil, start) == {0, false, false}

    skewed = Edge.read(["railway"], headers(ms + 900), start)
    assert skewed.edge_queue_us == 0
    assert Edge.attrs(skewed)["ket.edge.skew"] == true
    assert Edge.vars(skewed)["edge.queue_ms"] == 0
  end

  test "columns, variables, root span and resource attributes" do
    start = now_ns()
    edge = Edge.read(["railway"], headers(div(start, 1_000_000) - 1_500), start)

    assert Edge.columns(edge) == %{
             edge_kind: "railway",
             edge_request_id: "Rk3xvBq2SmyQ0aZ1L5cJtw",
             edge_region: "europe-west4",
             edge_queue_us: 1_500_000,
             replica_id: "rep-1",
             replica_region: "us-west2",
             deployment_id: "dep-1"
           }

    assert Edge.vars(edge) == %{
             "edge.kind" => "railway",
             "edge.region" => "europe-west4",
             "edge.queue_ms" => 1_500,
             "replica.id" => "rep-1",
             "replica.region" => "us-west2"
           }

    assert Edge.attrs(edge) == %{
             "railway.request_id" => "Rk3xvBq2SmyQ0aZ1L5cJtw",
             "railway.edge" => "europe-west4",
             "railway.replica_id" => "rep-1",
             "railway.region" => "us-west2",
             "railway.deployment_id" => "dep-1",
             "ket.edge.queue_us" => 1_500_000
           }

    # no edge: only the node's facts
    assert Edge.vars(nil) == %{"replica.id" => "rep-1", "replica.region" => "us-west2"}
    refute Map.has_key?(Edge.attrs(nil), "ket.edge.queue_us")

    assert Edge.resource() == [{"ket.platform", "railway"}, {"cloud.region", "us-west2"}]
    %{"resourceSpans" => [res]} = Build.request("traces", [%{env_id: "env_x", json: %{}}], "ket")
    keys = for a <- res["resource"]["attributes"], do: {a["key"], a["value"]["stringValue"]}
    assert {"ket.platform", "railway"} in keys and {"cloud.region", "us-west2"} in keys

    Application.put_env(:ket, Ket.Railway, [])
    assert Edge.resource() == [] and Edge.vars(nil) == %{}
    assert Edge.columns(nil).replica_id == ""
  end

  describe "through the request path" do
    setup do
      ref = :telemetry_test.attach_event_handlers(self(), [[:ket, :trace, :kept]])
      {:ok, _, _} = Settings.update(:instance, %{percent: 100, expression: "edge.queue_ms > 200"})

      # the app DB rolls back; the node's settings cache must not keep the test's set
      on_exit(fn ->
        :telemetry.detach(ref)
        Settings.invalidate("instance")
      end)

      %{ref: ref}
    end

    defp request(peer, hs) do
      conn = Plug.Test.conn(:get, "/zz-edge-test")

      conn =
        Enum.reduce(hs, %{conn | remote_ip: peer}, fn {k, v}, c ->
          Plug.Conn.put_req_header(c, k, v)
        end)

      conn |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([])) |> KetWeb.RequestId.id()
    end

    test "a KEX expression on edge.queue_ms keeps the requests that waited at the edge", %{
      ref: ref
    } do
      ms = System.os_time(:millisecond)
      slow = request(@edge_peer, headers(ms - 2_000))
      fast = request(@edge_peer, headers(ms - 5))
      forged = request(@private_peer, headers(ms - 2_000))
      none = request(@edge_peer, [])

      assert_received {[:ket, :trace, :kept], ^ref, _, %{trace: %{request_id: ^slow} = kept}}

      for id <- [fast, forged, none],
          do: refute_received({[:ket, :trace, :kept], ^ref, _, %{trace: %{request_id: ^id}}})

      assert kept.edge.edge_kind == "railway" and kept.edge.edge_queue_us >= 2_000_000

      assert kept.vars["edge.region"] == "europe-west4" and
               kept.vars["replica.region"] == "us-west2"

      root = hd(kept.spans)
      assert root.attrs["railway.request_id"] == "Rk3xvBq2SmyQ0aZ1L5cJtw"

      assert root.attrs["railway.replica_id"] == "rep-1" and
               root.attrs["ket.edge.queue_us"] >= 2_000_000
    end
  end
end
