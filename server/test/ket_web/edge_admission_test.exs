defmodule KetWeb.Edge.AdmissionTest do
  # shares the key cache, the edge ETS tables, the in-flight counter and the in-memory WAL: not async
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Config, IngestWALMemory, Keys, Tenancy}
  alias Ket.Fixtures.KPK
  alias Ket.Ingest.{Dedup, Inflight, RateLimit}
  alias Ket.Ingest.WAL.Unavailable
  alias KetWeb.PathDispatch

  @kpk "application/vnd.ket.kpk"

  defmodule RaisingWAL do
    @moduledoc false
    @behaviour Ket.Ingest.WAL
    @impl true
    def append(_, _), do: raise("disk on fire")
    @impl true
    def pressure, do: :ok
  end

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        # these suites test the wire path; consent enforcement has its own (Ket.Compliance.ConsentTest)
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)

    old = Application.get_env(:ket, :ingest)
    on_exit(fn -> Application.put_env(:ket, :ingest, old) end)

    %{pk: pk, sk: sk}
  end

  defp put_ingest(key, value),
    do:
      Application.put_env(
        :ket,
        :ingest,
        Keyword.put(Application.get_env(:ket, :ingest), key, value)
      )

  defp post_frame(key, frame) do
    :post
    |> conn("/i/v1/batch", frame)
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("content-type", @kpk)
    |> PathDispatch.call(PathDispatch.init([]))
  end

  defp send_batch(key, n \\ 1), do: post_frame(key, KPK.frame(KPK.web_events(n)))

  defp code(conn), do: Jason.decode!(conn.resp_body)["code"]

  describe "in-flight bound" do
    test "over the cap is 503 Retry-After 1 and the slot is not leaked", %{sk: sk} do
      put_ingest(:max_inflight, 1)
      parent = self()

      holder =
        Task.async(fn ->
          Inflight.run(fn ->
            send(parent, :held)

            receive do
              :release -> :done
            end
          end)
        end)

      assert_receive :held
      conn = send_batch(sk)
      assert {conn.status, code(conn)} == {503, "unavailable"}
      assert get_resp_header(conn, "retry-after") == ["1"]
      assert Inflight.inflight() == 1
      assert IngestWALMemory.appended() == []

      send(holder.pid, :release)
      assert Task.await(holder) == :done
      assert send_batch(sk).status == 200
      assert Inflight.inflight() == 0
    end

    test "the counter is released on return, raise, throw and exit" do
      assert Inflight.run(fn -> :ok end) == :ok
      assert_raise RuntimeError, fn -> Inflight.run(fn -> raise "boom" end) end
      assert catch_throw(Inflight.run(fn -> throw(:x) end)) == :x
      assert catch_exit(Inflight.run(fn -> exit(:timeout) end)) == :timeout
      assert Inflight.inflight() == 0
    end

    test "a handler that raises inside the router releases its slot", %{sk: sk} do
      put_ingest(:wal, RaisingWAL)
      # the listener answers the crash itself, with the request id (13 §12.1)
      {conn, log} = ExUnit.CaptureLog.with_log(fn -> send_batch(sk) end)
      assert {conn.status, code(conn)} == {500, "internal"}
      assert [rid] = get_resp_header(conn, "ket-request-id")
      assert log =~ "request #{rid} crashed"
      assert Inflight.inflight() == 0
    end

    test "a refused request does not count itself in", %{sk: sk} do
      put_ingest(:max_inflight, 0)
      assert send_batch(sk).status == 503
      assert Inflight.inflight() == 0
    end
  end

  describe "WAL pressure" do
    test "above the gate: 503 Retry-After 30, nothing appended", %{sk: sk} do
      IngestWALMemory.set_pressure(true)
      conn = send_batch(sk, 3)
      assert {conn.status, code(conn)} == {503, "unavailable"}
      assert get_resp_header(conn, "retry-after") == ["30"]
      assert IngestWALMemory.appended() == []

      IngestWALMemory.set_pressure(false)
      assert send_batch(sk, 3).status == 200
    end

    test "below the gate nothing answers 503 for load: rate limits are 429, a full house is 200",
         %{pk: pk, sk: sk} do
      # exactly at the cap is admitted
      put_ingest(:max_inflight, 1)
      assert send_batch(sk).status == 200

      # rate exhaustion is 429, never 503
      put_ingest(:rates, %{pk: {1, 1}})
      statuses = for _ <- 1..5, do: send_batch(pk).status
      assert Enum.all?(statuses, &(&1 in [200, 429]))
      assert 429 in statuses
      assert Inflight.inflight() == 0
    end

    test "a retried batch is still answered as a duplicate under pressure", %{sk: sk} do
      frame = KPK.frame(KPK.web_events(1), batch_id: <<5::128>>)
      assert post_frame(sk, frame).status == 200
      IngestWALMemory.set_pressure(true)
      assert %{"duplicate" => true} = Jason.decode!(post_frame(sk, frame).resp_body)
    end

    test "the default sink reports pressure" do
      assert Unavailable.pressure() == :high
    end
  end

  describe "421 per role" do
    defp status(path, roles) do
      :get |> conn(path) |> PathDispatch.call(PathDispatch.init(roles: roles)) |> Map.get(:status)
    end

    test "each prefix needs its role on this node" do
      for p <- ~w(/i/v1/capabilities /f/x /c/x /ofrep/x) do
        assert status(p, [:api, :ai]) == 421
        assert status(p, [:edge]) != 421
      end

      assert status("/ai/v1/chat", [:edge, :api]) == 421
      assert status("/ai/v1/chat", [:ai]) == 404
      assert status("/anything", [:edge, :ai]) == 421
      assert status("/anything", [:api]) == 404
    end

    test "the 421 is a problem document" do
      conn = :get |> conn("/ai/x") |> PathDispatch.call(PathDispatch.init(roles: [:edge]))
      assert code(conn) == "misdirected_request"
    end

    test "no roles option serves every prefix" do
      assert PathDispatch.init([]) == [:edge, :api, :ai]
      assert status("/i/v1/capabilities", [:edge, :api, :ai]) == 200
    end
  end

  describe "listener limits" do
    test "an over-long request line is refused (414) and the node keeps serving" do
      pid = start_supervised!(PathDispatch.child_spec(port: 0, roles: [:edge], acceptors: 2))
      {:ok, {_, port}} = ThousandIsland.listener_info(pid)

      req = fn path ->
        {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
        :ok = :gen_tcp.send(s, "GET #{path} HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n")
        {:ok, r} = :gen_tcp.recv(s, 0, 5000)
        r
      end

      assert req.("/" <> String.duplicate("a", 5000)) =~ "HTTP/1.1 414"
      assert req.("/i/v1/capabilities") =~ "HTTP/1.1 200"
    end
  end

  describe "slow and unauthenticated bodies" do
    defp listen do
      pid = start_supervised!(PathDispatch.child_spec(port: 0, roles: [:edge], acceptors: 2))
      {:ok, {_, port}} = ThousandIsland.listener_info(pid)
      {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      s
    end

    test "a bad header key is 401 before the body is read" do
      s = listen()

      req =
        "POST /i/v1/batch HTTP/1.1\r\nhost: x\r\nauthorization: Bearer nope\r\ncontent-length: 1000\r\n\r\n"

      :ok = :gen_tcp.send(s, req)
      # no body is ever sent: reading it first would wait the 5 s read_timeout
      assert {:ok, "HTTP/1.1 401" <> _} = :gen_tcp.recv(s, 0, 2000)
    end

    test "a dripped chunked body is cut off at the body deadline and its slot released", %{pk: pk} do
      put_ingest(:body_deadline_ms, 200)
      s = listen()

      :ok =
        :gen_tcp.send(
          s,
          "POST /i/v1/batch HTTP/1.1\r\nhost: x\r\nauthorization: Bearer #{pk}\r\n" <>
            "content-type: #{@kpk}\r\ntransfer-encoding: chunked\r\n\r\n"
        )

      # one byte per 50 ms never trips the per-receive timeout; the total deadline must close the socket
      closed =
        Enum.find_value(1..100, fn _ ->
          _ = :gen_tcp.send(s, "1\r\na\r\n")
          match?({:error, :closed}, :gen_tcp.recv(s, 0, 50))
        end)

      assert closed
      assert Inflight.inflight() == 0
    end

    test "a dripped /f/v1/evaluate body is cut off too (the flag routes share the slots)", %{
      pk: pk
    } do
      put_ingest(:body_deadline_ms, 200)
      s = listen()

      :ok =
        :gen_tcp.send(
          s,
          "POST /f/v1/evaluate HTTP/1.1\r\nhost: x\r\nauthorization: Bearer #{pk}\r\n" <>
            "content-type: application/json\r\ntransfer-encoding: chunked\r\n\r\n"
        )

      closed =
        Enum.find_value(1..100, fn _ ->
          _ = :gen_tcp.send(s, "1\r\n \r\n")
          match?({:error, :closed}, :gen_tcp.recv(s, 0, 50))
        end)

      assert closed
      assert Inflight.inflight() == 0
    end

    test "deadline kills the caller and gives its slot back exactly once" do
      parent = self()

      {pid, mon} =
        spawn_monitor(fn ->
          Inflight.run(fn ->
            send(parent, :in)
            Inflight.deadline(50, fn -> Process.sleep(:infinity) end)
          end)
        end)

      assert_receive :in
      assert_receive {:DOWN, ^mon, _, ^pid, :killed}, 2000
      assert Inflight.inflight() == 0
      assert Inflight.run(fn -> Inflight.deadline(1000, fn -> :ok end) end) == :ok
      assert Inflight.inflight() == 0
    end
  end

  describe "rate limit buckets" do
    test "a client over its IP allowance does not drain the key bucket" do
      put_ingest(:rates, %{pk: {1, 5}, ip: {1, 2}})
      auth = %{kind: :pk, key_id: "k1"}
      assert RateLimit.check(auth, "1.1.1.1", 2) == :ok
      for _ <- 1..5, do: assert({:error, _} = RateLimit.check(auth, "1.1.1.1", 1))
      # the key still has 3 of its 5: another client gets them
      assert RateLimit.check(auth, "2.2.2.2", 2) == :ok
      assert RateLimit.check(auth, "3.3.3.3", 1) == :ok
      assert {:error, _} = RateLimit.check(auth, "4.4.4.4", 1)
    end

    test "IPv6 shares a bucket per /64, IPv4 and mapped IPv4 per address" do
      assert RateLimit.ip_bucket("2001:db8:1:2::1") == RateLimit.ip_bucket("2001:db8:1:2:ffff::9")
      assert RateLimit.ip_bucket("2001:db8:1:2::1") != RateLimit.ip_bucket("2001:db8:1:3::1")
      assert RateLimit.ip_bucket("::ffff:1.2.3.4") != RateLimit.ip_bucket("::ffff:1.2.3.5")
      assert RateLimit.ip_bucket("1.2.3.4") == "1.2.3.4"
    end
  end

  describe "dedup cap" do
    test "at the cap the oldest slice of the window goes first" do
      put_ingest(:dedup_max, 4)
      now = System.monotonic_time(:millisecond)

      for {id, ttl} <- [old: 10_000, mid: 130_000, new: 250_000, newer: 280_000] do
        :ets.insert(:ket_ingest_dedup, {{"e", id}, now + ttl})
      end

      Dedup.put("e", "fresh")
      assert :ets.info(:ket_ingest_dedup, :size) == 4
      assert [] == :ets.lookup(:ket_ingest_dedup, {"e", :old})
      assert [_] = :ets.lookup(:ket_ingest_dedup, {"e", :mid})
      assert [_] = :ets.lookup(:ket_ingest_dedup, {"e", :newer})
      assert Dedup.seen?("e", "fresh")
    end

    test "when everything is recent it still makes room" do
      put_ingest(:dedup_max, 3)
      for i <- 1..10, do: Dedup.put("e", <<i::128>>)
      assert :ets.info(:ket_ingest_dedup, :size) <= 3
      assert Dedup.seen?("e", <<10::128>>)
    end
  end

  describe "rate limit split and trusted proxies" do
    test "limits are divided by the edge node count, never below 1" do
      assert RateLimit.share({2000, 10_000}, 1) == {2000, 10_000}
      assert RateLimit.share({2000, 10_000}, 4) == {500, 2500}
      assert RateLimit.share({3, 10}, 8) == {1, 1}
    end

    test "X-Forwarded-For is honored for a peer inside a trusted CIDR only" do
      put_ingest(:trusted_proxies, ["10.0.0.0/8", "::1"])
      assert Ket.Ingest.client_ip({10, 9, 8, 7}, "1.2.3.4, 5.6.7.8") == "5.6.7.8"
      assert Ket.Ingest.client_ip({0, 0, 0, 0, 0, 0, 0, 1}, "9.9.9.9") == "9.9.9.9"
      assert Ket.Ingest.client_ip({11, 0, 0, 1}, "1.2.3.4") == "11.0.0.1"
      assert Ket.Ingest.client_ip({10, 0, 0, 1}, nil) == "10.0.0.1"
    end

    test "trusted hops are skipped right to left; client-supplied entries are never used" do
      put_ingest(:trusted_proxies, ["10.0.0.0/8"])
      # CDN 10.1.1.1 -> LB 10.0.0.2 -> Ket: the client is the first untrusted entry from the right
      assert Ket.Ingest.client_ip({10, 0, 0, 2}, "6.6.6.6, 1.2.3.4, 10.1.1.1") == "1.2.3.4"
      assert Ket.Ingest.client_ip({10, 0, 0, 2}, "10.1.1.1, 10.2.2.2") == "10.1.1.1"
    end
  end

  describe "config" do
    test "defaults and parsed values" do
      assert {:ok, c} = Config.from_env(%{})
      assert c[:ingest_max_inflight] == 4096
      assert c[:http_acceptors] == 256
      assert c[:ingest_trusted_proxies] == []
      assert c[:ingest_skew_threshold_ms] == 60_000

      env = %{
        "KET_INGEST_MAX_INFLIGHT" => "10",
        "KET_INGEST_TRUSTED_PROXIES" => "10.0.0.0/8, 192.168.1.1",
        "KET_INGEST_SKEW_THRESHOLD_MS" => "0"
      }

      assert {:ok, c} = Config.from_env(env)
      assert c[:ingest_max_inflight] == 10
      assert c[:ingest_trusted_proxies] == ["10.0.0.0/8", "192.168.1.1"]
      assert c[:ingest_skew_threshold_ms] == 0
    end

    test "errors name the variable, the expectation and the value" do
      assert {:error, ~s(KET_INGEST_MAX_INFLIGHT: expected a positive integer, got "0")} =
               Config.from_env(%{"KET_INGEST_MAX_INFLIGHT" => "0"})

      assert {:error, ~s(KET_HTTP_ACCEPTORS: expected a positive integer, got "lots")} =
               Config.from_env(%{"KET_HTTP_ACCEPTORS" => "lots"})

      assert {:error, ~s(KET_INGEST_SKEW_THRESHOLD_MS: expected a non-negative integer, got "-1")} =
               Config.from_env(%{"KET_INGEST_SKEW_THRESHOLD_MS" => "-1"})

      for bad <- ["nope", "10.0.0.0/33", "10.0.0.0/8/2"] do
        assert {:error, "KET_INGEST_TRUSTED_PROXIES: expected a comma list of IPs or CIDRs" <> _} =
                 Config.from_env(%{"KET_INGEST_TRUSTED_PROXIES" => bad})
      end
    end
  end
end
