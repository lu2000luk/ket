defmodule KetWeb.ComputedStreamTest do
  # 02 §11.3: SSE and WebSocket change delivery over a real Bandit listener. Shares the key and computed caches and
  # the stream registry of the node: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Computed, Keys, Tenancy}
  alias KetWeb.Edge.ComputedStream

  defmodule Verifier do
    @moduledoc false
    # "ok:<env_id>:<app_user_id>" is valid until the test marks tokens expired
    def verify_user_token(env_id, "ok:" <> rest) do
      with false <- Application.get_env(:ket, :cmp_stream_test_expired, false),
           [^env_id, sub] <- String.split(rest, ":", parts: 2) do
        {:ok, sub}
      else
        _ -> {:error, :malformed}
      end
    end

    def verify_user_token(_env_id, _token), do: {:error, :malformed}
  end

  @script %Actor{kind: :script, id: "scv_test"}

  setup do
    Application.put_env(:ket, Ket.Computed.Auth, verifier: Verifier)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Computed.Auth)
      Application.delete_env(:ket, ComputedStream)
      Application.delete_env(:ket, :cmp_stream_test_expired)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    for {key, scope, vis} <- [
          {"g_pub", "global", "public"},
          {"g_sec", "global", "secret"},
          {"g_ver", "global", "public_verified"},
          {"u_pub", "user", "public"},
          {"u_ver", "user", "public_verified"}
        ] do
      {:ok, _} = Computed.define(prj.id, %{key: key, scope: scope, visibility: vis})
    end

    {:ok, _} = Computed.put(@script, env.id, "g_pub", "one")

    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    %{env: env.id, pk: pk, sk: sk, port: port, alice: user(env.id, "alice")}
  end

  defp user(env, app_user), do: Ket.ID.derive_user(env, :app_user, app_user)

  defp put(c, key, value, opts \\ []),
    do: {:ok, _} = Computed.put(@script, c.env, key, value, opts)

  defp config(opts), do: Application.put_env(:ket, ComputedStream, opts)
  defp token(c, app_user), do: {"ket-user-token", "ok:#{c.env}:#{app_user}"}

  # --- SSE client (Mint, passive) ------------------------------------------------------------------------------

  defp sse(c, query, key, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, _ref} =
      Mint.HTTP.request(
        conn,
        "GET",
        "/c/v1/stream?" <> query,
        [{"authorization", "Bearer " <> key}, {"accept", "text/event-stream"} | headers],
        nil
      )

    %{conn: conn, buf: "", status: nil, done: false}
  end

  # the next SSE block (:retry | :ping | %{"event", "id", "data"}), or {:done, status, body} at the response's end
  defp next(s) do
    case String.split(s.buf, "\n\n", parts: 2) do
      [block, rest] ->
        {parse(block), %{s | buf: rest}}

      [_] when s.done ->
        {{:done, s.status, s.buf}, s}

      [_] ->
        {:ok, conn, responses} = Mint.HTTP.recv(s.conn, 0, 5_000)

        responses
        |> Enum.reduce(%{s | conn: conn}, fn
          {:status, _, status}, s -> %{s | status: status}
          {:data, _, data}, s -> %{s | buf: s.buf <> data}
          {:done, _}, s -> %{s | done: true}
          _, s -> s
        end)
        |> next()
    end
  end

  defp parse(": ping"), do: :ping
  defp parse("retry: " <> _), do: :retry

  defp parse(block) do
    block
    |> String.split("\n")
    |> Map.new(fn line ->
      [k, v] = String.split(line, ": ", parts: 2)
      {k, if(k == "data", do: Jason.decode!(v), else: v)}
    end)
  end

  defp open!(c, query, key, headers \\ []) do
    s = sse(c, query, key, headers)
    {:retry, s} = next(s)
    s
  end

  # skips heartbeats
  defp event!(s) do
    case next(s) do
      {%{"event" => _} = e, s} -> {e, s}
      {:ping, s} -> event!(s)
      other -> flunk("expected an event, got #{inspect(elem(other, 0))}")
    end
  end

  defp status(c, query, key, headers \\ []) do
    {{:done, status, body}, s} = next(sse(c, query, key, headers))
    Mint.HTTP.close(s.conn)
    {status, Jason.decode!(body)["code"]}
  end

  # the pid of the next stream process to start
  defp watch_start do
    test = self()
    id = make_ref()

    :telemetry.attach(
      id,
      [:ket, :computed, :stream, :start],
      fn _, _, meta, _ -> send(test, {:stream_started, meta.pid}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # --- SSE -----------------------------------------------------------------------------------------------------

  test "SSE: the current values first, then each change with its value", c do
    s = open!(c, "keys=g_pub,nope", c.pk)

    {%{"event" => "value", "id" => "1", "data" => d1}, s} = event!(s)
    assert %{"key" => "g_pub", "user" => nil, "value" => "one", "version" => 1} = d1
    {%{"event" => "value", "data" => d2} = e2, s} = event!(s)
    assert %{"key" => "nope", "value" => nil, "version" => nil} = d2
    refute Map.has_key?(e2, "id")

    put(c, "g_pub", %{"n" => 2})
    {%{"id" => "2", "data" => %{"value" => %{"n" => 2}, "version" => 2}}, s} = event!(s)

    {:ok, true} = Computed.delete(@script, c.env, "g_pub")
    {%{"id" => "3", "data" => %{"key" => "g_pub", "value" => nil, "version" => 3}}, _} = event!(s)
  end

  test "SSE: the auth matrix at subscribe; a pk sees only its own token's user", c do
    assert {403, "forbidden"} == status(c, "keys=g_sec", c.pk)
    assert {403, "identity_unverified"} == status(c, "keys=g_ver", c.pk)
    assert {403, "identity_unverified"} == status(c, "keys=u_pub&user=alice", c.pk)

    assert {403, "identity_unverified"} ==
             status(c, "keys=u_pub&user=bob", c.pk, [token(c, "alice")])

    assert {401, "unauthenticated"} == status(c, "keys=g_pub", "ket_pk_nope")
    assert {400, "invalid_input"} == status(c, "keys=", c.pk)

    s = open!(c, "keys=u_pub,u_ver&user=alice", c.pk, [token(c, "alice")])
    {%{"data" => %{"key" => "u_pub", "user" => "alice", "value" => nil}}, s} = event!(s)
    {%{"data" => %{"key" => "u_ver", "value" => nil}}, s} = event!(s)

    # bob's value never reaches alice's stream; hers arrives next
    put(c, "u_pub", "bob's", user_id: user(c.env, "bob"))
    put(c, "u_pub", "alice's", user_id: c.alice)

    {%{"data" => %{"key" => "u_pub", "user" => "alice", "value" => "alice's"}}, _} = event!(s)

    # sk may read any user, secret included
    s = open!(c, "keys=g_sec,u_pub&user=bob", c.sk)
    {%{"data" => %{"key" => "g_sec"}}, s} = event!(s)
    {%{"data" => %{"key" => "u_pub", "value" => "bob's"}}, _} = event!(s)
  end

  test "SSE: a reconnect gets the latest versions only, Last-Event-ID or not", c do
    config(heartbeat_ms: 200)
    s = open!(c, "keys=g_pub", c.pk)
    {%{"id" => "1"}, s} = event!(s)
    Mint.HTTP.close(s.conn)

    for n <- 2..4, do: put(c, "g_pub", n)

    s = open!(c, "keys=g_pub", c.pk, [{"last-event-id", "1"}])
    {%{"id" => "4", "data" => %{"value" => 4}}, s} = event!(s)
    # nothing replayed: the heartbeat comes next
    {:ping, _} = next(s)
  end

  test "SSE: a slow consumer gets the latest version once, not every change", c do
    watch_start()
    s = open!(c, "keys=g_pub", c.pk)
    {%{"id" => "1"}, s} = event!(s)
    assert_receive {:stream_started, pid}

    :erlang.suspend_process(pid)
    for n <- 2..6, do: put(c, "g_pub", n)
    {:message_queue_len, queued} = Process.info(pid, :message_queue_len)
    assert queued >= 5
    :erlang.resume_process(pid)

    {%{"id" => "6", "data" => %{"value" => 6}}, s} = event!(s)
    put(c, "g_pub", 7)
    {%{"id" => "7"}, _} = event!(s)
  end

  test "SSE: heartbeat comments", c do
    config(heartbeat_ms: 50)
    s = open!(c, "keys=g_pub", c.pk)
    {%{"id" => "1"}, s} = event!(s)
    {:ping, s} = next(s)
    {:ping, _} = next(s)
  end

  test "SSE: an expiring ket-user-token ends the stream with token_expired", c do
    config(heartbeat_ms: 50)
    s = open!(c, "keys=u_pub&user=alice", c.pk, [token(c, "alice")])
    {%{"data" => %{"key" => "u_pub"}}, s} = event!(s)
    {:ping, s} = next(s)

    Application.put_env(:ket, :cmp_stream_test_expired, true)

    {%{"event" => "error", "data" => %{"code" => "token_expired", "key" => "u_pub"}}, s} =
      event!(s)

    {{:done, 200, ""}, _} = next(s)
  end

  test "SSE: caps per IP and pk key, per env, and per connection", c do
    config(max_per_ip: 1)
    s = open!(c, "keys=g_pub", c.pk)
    assert {429, "rate_limited"} == status(c, "keys=g_pub", c.pk)
    # the per-IP cap is for pk keys only
    _ = open!(c, "keys=g_pub", c.sk)

    config(env_max: 2)
    assert {503, "unavailable"} == status(c, "keys=g_pub", c.sk)
    Mint.HTTP.close(s.conn)

    keys = Enum.map_join(1..101, ",", &"k#{&1}")
    config([])
    assert {400, "invalid_input"} == status(c, "keys=" <> keys, c.sk)
  end

  # --- WebSocket -----------------------------------------------------------------------------------------------

  defp ws(c) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", c.port, [:binary, active: false])
    key = Base.encode64(:crypto.strong_rand_bytes(16))

    :ok =
      :gen_tcp.send(
        sock,
        "GET /c/v1/socket HTTP/1.1\r\nhost: x\r\nupgrade: websocket\r\nconnection: Upgrade\r\n" <>
          "sec-websocket-key: #{key}\r\nsec-websocket-version: 13\r\n\r\n"
      )

    {head, rest} = read_head(sock, "")
    assert head =~ "HTTP/1.1 101"
    %{sock: sock, buf: rest}
  end

  defp read_head(sock, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        {head, rest}

      [_] ->
        {:ok, data} = :gen_tcp.recv(sock, 0, 5_000)
        read_head(sock, acc <> data)
    end
  end

  defp send_json(w, map) do
    payload = Jason.encode!(map)
    mask = :crypto.strong_rand_bytes(4)
    len = byte_size(payload)
    len_bits = if len < 126, do: <<1::1, len::7>>, else: <<1::1, 126::7, len::16>>

    :ok =
      :gen_tcp.send(w.sock, [<<0x81>>, len_bits, mask, :crypto.exor(payload, mask(mask, len))])
  end

  defp mask(mask, len), do: binary_part(:binary.copy(mask, div(len, 4) + 1), 0, len)

  # the next frame: {:text, map} | :ping | {:close, code}
  defp frame(w) do
    case w.buf do
      <<_::4, op::4, 0::1, len::7, rest::binary>> when len < 126 and byte_size(rest) >= len ->
        decode(op, rest, len, w)

      <<_::4, op::4, 0::1, 126::7, len::16, rest::binary>> when byte_size(rest) >= len ->
        decode(op, rest, len, w)

      _ ->
        {:ok, data} = :gen_tcp.recv(w.sock, 0, 5_000)
        frame(%{w | buf: w.buf <> data})
    end
  end

  defp decode(op, rest, len, w) do
    <<payload::binary-size(^len), rest::binary>> = rest
    w = %{w | buf: rest}

    case op do
      1 -> {{:text, Jason.decode!(payload)}, w}
      8 -> {{:close, binary_part(payload, 0, 2) |> :binary.decode_unsigned()}, w}
      9 -> {:ping, w}
    end
  end

  defp text!(w) do
    case frame(w) do
      {{:text, map}, w} -> {map, w}
      {:ping, w} -> text!(w)
      other -> flunk("expected a text frame, got #{inspect(elem(other, 0))}")
    end
  end

  test "WS: auth, sub with current values, changes, unsub", c do
    w = ws(c)
    send_json(w, %{op: "auth", key: c.pk, token: "ok:#{c.env}:alice"})
    send_json(w, %{op: "sub", keys: ["g_pub", "g_ver"]})
    {%{"op" => "value", "key" => "g_pub", "value" => "one", "version" => 1}, w} = text!(w)
    {%{"op" => "value", "key" => "g_ver", "value" => nil}, w} = text!(w)

    send_json(w, %{op: "sub", keys: ["u_pub"], user: "alice"})
    {%{"op" => "value", "key" => "u_pub", "user" => "alice"}, w} = text!(w)

    put(c, "g_pub", "two")
    {%{"op" => "value", "key" => "g_pub", "value" => "two", "version" => 2}, w} = text!(w)

    send_json(w, %{op: "unsub", keys: ["g_pub"]})
    # the unsub is handled before the next sub's reply, so the change after it is not pushed
    send_json(w, %{op: "sub", keys: ["g_ver"]})
    {%{"key" => "g_ver"}, w} = text!(w)
    put(c, "g_pub", "three")
    put(c, "u_pub", "hi", user_id: c.alice)
    {%{"key" => "u_pub", "value" => "hi"}, _} = text!(w)
  end

  test "WS: auth must come first; access and subscription limits", c do
    w = ws(c)
    send_json(w, %{op: "sub", keys: ["g_pub"]})
    {{:text, %{"op" => "error", "code" => "unauthenticated"}}, w} = frame(w)
    {{:close, 1008}, _} = frame(w)

    w = ws(c)
    send_json(w, %{op: "auth", key: "ket_pk_nope"})
    {{:text, %{"code" => "unauthenticated"}}, _} = frame(w)

    w = ws(c)
    send_json(w, %{op: "auth", key: c.pk})
    send_json(w, %{op: "sub", keys: ["g_sec"]})
    {%{"op" => "error", "code" => "forbidden"}, w} = text!(w)
    send_json(w, %{op: "sub", keys: ["u_pub"], user: "alice"})
    {%{"op" => "error", "code" => "identity_unverified"}, w} = text!(w)
    send_json(w, %{op: "sub", keys: Enum.map(1..101, &"k#{&1}")})
    {%{"op" => "error", "code" => "invalid_input"}, w} = text!(w)
    send_json(w, %{op: "sub", keys: Enum.map(1..100, &"k#{&1}")})
    w = Enum.reduce(1..100, w, fn _, w -> w |> text!() |> elem(1) end)
    send_json(w, %{op: "sub", keys: ["g_pub"]})
    {%{"op" => "error", "code" => "invalid_input"}, _} = text!(w)
  end

  test "WS: an expired token drops the user subscriptions until a new auth; pings", c do
    config(heartbeat_ms: 50)
    w = ws(c)
    send_json(w, %{op: "auth", key: c.pk, token: "ok:#{c.env}:alice"})
    send_json(w, %{op: "sub", keys: ["u_pub"], user: "alice"})
    {%{"key" => "u_pub"}, w} = text!(w)
    {:ping, w} = frame(w)

    Application.put_env(:ket, :cmp_stream_test_expired, true)
    {%{"op" => "error", "code" => "token_expired", "key" => "u_pub"}, w} = text!(w)

    Application.put_env(:ket, :cmp_stream_test_expired, false)
    send_json(w, %{op: "auth", key: c.pk, token: "ok:#{c.env}:alice"})
    send_json(w, %{op: "sub", keys: ["u_pub"], user: "alice"})
    {%{"op" => "value", "key" => "u_pub"}, _} = text!(w)
  end
end
