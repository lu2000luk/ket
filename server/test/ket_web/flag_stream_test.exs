defmodule KetWeb.FlagStreamTest do
  # 05 §6.4: the server and client flag streams over a real Bandit listener. Shares the key cache and the node's
  # StreamHub: not async. Heartbeats are driven by sending the stream process its ping message.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, ID, Keys, Ops, Tenancy, UserKV}
  alias Ket.Fixtures.UserToken
  alias Ket.Flags.{Eval, Expr, Payload, Snapshot, StreamHub}
  alias Ket.Ingest.RateLimit
  alias Ket.Messaging.InApp

  setup do
    on_exit(fn -> Application.delete_env(:ket, StreamHub) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, pk, pk_row} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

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
    c = %{env: env.id, env_struct: env, pk: pk, pk_id: pk_row.id, sk: sk, port: port, org: org.id}
    snap(c, 1, [row("a"), row("b", %{targets: %{"on" => ["u1"]}})])
    c
  end

  defp row(key, over \\ %{}) do
    Map.merge(
      %{
        id: "flg_" <> key,
        key: key,
        value_type: "boolean",
        variants: [%{"key" => "off", "value" => false}, %{"key" => "on", "value" => true}],
        enum_values: nil,
        salt: "salt_" <> key,
        archived_at: nil,
        client_visible: true,
        version: 1,
        enabled: true,
        off_variant: "off",
        default_serve: %{"variant" => "off"},
        rules: [],
        targets: %{},
        prerequisites: [],
        bucket_by: "user",
        track_exposures: true,
        hook_enabled: false,
        allow_user_overrides: false,
        locality: "local"
      },
      over
    )
  end

  # puts the payloads of `rows` into the env's row of the real snapshot table (what a reload stores; the store-to-stream
  # path is covered end to end in f_v1_test.exs), announces it like a reload and waits until the hub has diffed it
  defp snap(c, version, rows) do
    opts = [env: c.env, version: version]
    %{payload: p, etag: etag} = Payload.build(rows, opts)
    %{payload: server} = Payload.build(rows, [server: true] ++ opts)
    sdk = %{version: version, etag: etag, payload: p, gzip: :zlib.gzip(Jason.encode!(p))}
    Snapshot.install({c.env, version, Eval.load(server), sdk})

    Phoenix.PubSub.local_broadcast(
      Ket.PubSub,
      Snapshot.topic(c.env),
      {:flags_snapshot, c.env, version}
    )

    :sys.get_state(StreamHub)
  end

  defp config(opts), do: Application.put_env(:ket, StreamHub, opts)

  # --- SSE client (Mint, passive) ------------------------------------------------------------------------------

  defp request(c, method, path, key, headers, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    auth = if key, do: [{"authorization", "Bearer " <> key}], else: []
    {:ok, conn, _} = Mint.HTTP.request(conn, method, path, auth ++ headers, body)
    %{conn: conn, buf: "", status: nil, done: false}
  end

  defp server(c, query \\ "", headers \\ [], key \\ nil),
    do: request(c, "GET", "/f/v1/stream" <> query, key || c.sk, headers, nil)

  defp client(c, ctx, headers \\ [], key \\ nil),
    do: request(c, "POST", "/f/v1/stream", key || c.pk, headers, Jason.encode!(%{context: ctx}))

  # the next SSE block (:retry | :ping | %{"event", "id", "data"}), or {:done, status, body}; skips the padding
  defp next(s) do
    case String.split(s.buf, "\n\n", parts: 2) do
      [":" <> pad, rest] when pad != " ping" ->
        next(%{s | buf: rest})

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
  defp parse("retry: 2000"), do: :retry

  defp parse(block) do
    block
    |> String.split("\n")
    |> Map.new(fn line ->
      [k, v] = String.split(line, ": ", parts: 2)
      {k, if(k == "data", do: Jason.decode!(v), else: v)}
    end)
  end

  defp open!(s) do
    {:retry, s} = next(s)
    s
  end

  # opens a stream and returns its process too (a closed client's stream may live on until its next write)
  defp open_pid!(c, req) do
    before = pids(c)
    s = open!(req.())
    [pid] = pids(c) -- before
    {s, pid}
  end

  defp status(s) do
    {{:done, status, body}, s} = next(s)
    Mint.HTTP.close(s.conn)
    {status, Jason.decode!(body)["code"]}
  end

  # the stream processes of the env, oldest first
  defp pids(c) do
    for {pid, {_, env, _}} <- :sys.get_state(StreamHub).conns, env == c.env, do: pid
  end

  # nothing else was sent: the next block after a forced heartbeat is the ping
  defp quiet!(s, pid) do
    send(pid, :ket_flag_ping)

    case next(s) do
      {:ping, s} -> s
      {%{"event" => "ping"}, s} -> s
      other -> flunk("expected only a ping, got #{inspect(elem(other, 0))}")
    end
  end

  defp keys(flags), do: Enum.map(flags, & &1["key"])

  # --- server stream -------------------------------------------------------------------------------------------

  test "GET: a put on connect, then one patch per change: upsert, delete, sets, setsDelete", c do
    {s, pid} = open_pid!(c, fn -> server(c) end)
    {%{"event" => "put", "id" => "1", "data" => put}, s} = next(s)
    {:ok, %{payload: p}} = Snapshot.payload(c.env)
    assert put == Jason.decode!(Jason.encode!(p))
    assert keys(put["flags"]) == ["a", "b"] and put["sets"] == %{"s0" => ["u1"]}

    # a changes, b goes, c comes with a new set under the same id, d is new and unchanged after
    snap(c, 2, [
      row("a", %{enabled: false, version: 2}),
      row("c", %{targets: %{"on" => ["u2", "u3"]}}),
      row("d")
    ])

    {%{"event" => "patch", "id" => "2", "data" => d}, s} = next(s)

    assert %{"version" => 2, "base" => 1, "delete" => ["b"], "setsDelete" => []} = d
    assert keys(d["upsert"]) == ["a", "c", "d"]
    assert d["sets"] == %{"s0" => ["u2", "u3"]}

    snap(c, 3, [row("a", %{enabled: false, version: 2}), row("d")])
    {%{"id" => "3", "data" => d}, s} = next(s)

    assert %{
             "base" => 2,
             "upsert" => [],
             "delete" => ["c"],
             "sets" => %{},
             "setsDelete" => ["s0"]
           } =
             d

    send(pid, :ket_flag_ping)
    {%{"event" => "ping", "data" => %{"t" => t}}, _} = next(s)
    assert is_integer(t)
  end

  test "GET: replay from Last-Event-ID or since; a put when the ring does not reach back", c do
    s = open!(server(c))
    {%{"event" => "put"}, _} = next(s)
    Mint.HTTP.close(s.conn)

    snap(c, 2, [row("a", %{enabled: false})])
    snap(c, 5, [row("a")])

    {s, pid} = open_pid!(c, fn -> server(c, "", [{"last-event-id", "1"}]) end)
    {%{"event" => "patch", "id" => "2", "data" => %{"base" => 1}}, s} = next(s)
    {%{"event" => "patch", "id" => "5", "data" => %{"base" => 2}}, s} = next(s)
    quiet!(s, pid)
    Mint.HTTP.close(s.conn)

    # current: nothing to send
    {s, pid} = open_pid!(c, fn -> server(c, "?since=5") end)
    quiet!(s, pid)
    Mint.HTTP.close(s.conn)

    # not a version of the ring (older, unknown or junk): a put
    for h <- ["0", "3", "x"] do
      s = open!(server(c, "", [{"last-event-id", h}]))
      {%{"event" => "put", "id" => "5"}, s} = next(s)
      Mint.HTTP.close(s.conn)
    end
  end

  test "GET: a regex change cannot be patched: listeners get a put", c do
    {:ok, rule} = Expr.compile(~s|user.props.email.matches("^a")|)
    r = %{"id" => "r1", "kir" => rule.kir, "regex" => rule.regex, "serve" => "on"}

    s = open!(server(c))
    {%{"event" => "put"}, s} = next(s)
    snap(c, 2, [row("a", %{rules: [r]})])
    {%{"event" => "put", "id" => "2", "data" => %{"regex" => %{"x0" => "^a"}}}, s} = next(s)
    snap(c, 3, [row("a", %{rules: [r], enabled: false})])
    {%{"event" => "patch", "id" => "3", "data" => %{"base" => 2}}, _} = next(s)
    assert [{3, 2, _}] = StreamHub.patches(c.env, 1)
  end

  test "the ring keeps the last 100 versions", c do
    :ok = StreamHub.admit(c.env, nil)
    for v <- 2..102, do: snap(c, v, [row("a", %{version: v})])
    ring = StreamHub.patches(c.env, 0)
    assert length(ring) == 100
    assert [{3, 2, _} | _] = ring
    assert {102, 101, _} = List.last(ring)
    StreamHub.release()
  end

  test "auth: GET needs an sk; bad keys, bodies and contexts fail before any stream", c do
    assert {403, "forbidden"} == status(server(c, "", [], c.pk))
    assert {401, "unauthenticated"} == status(server(c, "", [], "ket_sk_nope"))
    assert {401, "unauthenticated"} == status(request(c, "GET", "/f/v1/stream", nil, [], nil))
    assert {401, "unauthenticated"} == status(client(c, %{}, [], "ket_pk_nope"))

    post = &request(c, "POST", "/f/v1/stream", c.pk, [], &1)
    assert {400, "invalid_input"} == status(post.("nope"))
    assert {400, "invalid_input"} == status(post.(~s({"context": {"user": "x"}})))

    assert {413, "payload_too_large"} ==
             status(post.(Jason.encode!(%{context: %{pad: String.duplicate("x", 5000)}})))

    assert pids(c) == []
  end

  # --- client stream -------------------------------------------------------------------------------------------

  test "POST: values on connect; changed only for the contexts a change affects", c do
    {alice, pa} = open_pid!(c, fn -> client(c, %{user: %{appId: "u1"}}) end)
    {bob, pb} = open_pid!(c, fn -> client(c, %{user: %{appId: "u2"}}) end)

    {%{"event" => "values", "data" => %{"version" => 1, "flags" => fa}}, alice} = next(alice)

    assert %{
             "value" => true,
             "variant" => "on",
             "reason" => "TARGETING_MATCH",
             "fv" => 1,
             "id" => "flg_b"
           } = fa["b"]

    refute Map.has_key?(fa["b"], "errorCode")

    assert fa["a"]["value"] == false
    {%{"event" => "values", "data" => %{"flags" => fb}}, bob} = next(bob)
    assert fb["b"]["value"] == false

    # u2 joins b's targets: only bob's value changes
    snap(c, 2, [row("a"), row("b", %{targets: %{"on" => ["u1", "u2"]}})])

    {%{"event" => "changed", "data" => %{"version" => 2, "flags" => changed}}, bob} = next(bob)
    assert Map.keys(changed) == ["b"] and changed["b"]["value"] == true
    quiet!(alice, pa)

    # a new flag version changes fv for everyone
    snap(c, 3, [row("a", %{version: 2}), row("b", %{targets: %{"on" => ["u1", "u2"]}})])
    {%{"data" => %{"flags" => %{"a" => %{"fv" => 2}} = f}}, _} = next(alice)
    assert Map.keys(f) == ["a"]
    quiet!(bob |> next() |> elem(1), pb)
  end

  test "POST: a pk never sees a flag that is not client visible; an sk does", c do
    snap(c, 2, [row("a"), row("hidden", %{client_visible: false})])
    {pk, ppk} = open_pid!(c, fn -> client(c, %{}) end)
    {%{"data" => %{"flags" => f}}, pk} = next(pk)
    assert Map.keys(f) == ["a"]
    sk = open!(client(c, %{}, [], c.sk))
    {%{"data" => %{"flags" => f}}, sk} = next(sk)
    assert Map.keys(f) == ["a", "hidden"]

    # listeners are told in admission order: once the sk stream has its change, the pk stream has been told too
    snap(c, 3, [row("a"), row("hidden", %{client_visible: false, enabled: false, version: 2})])
    {%{"event" => "changed", "data" => %{"flags" => %{"hidden" => _}}}, _} = next(sk)
    pk = quiet!(pk, ppk)

    # a flag gone for the context is sent as not found
    snap(c, 4, [row("hidden", %{client_visible: false})])
    {%{"event" => "changed", "data" => %{"flags" => f}}, _} = next(pk)
    assert f == %{"a" => %{"value" => nil, "reason" => "ERROR", "errorCode" => "FLAG_NOT_FOUND"}}

    # an sk may ask for the client view; exposures is accepted
    body = Jason.encode!(%{context: %{}, client_only: true, exposures: "none"})
    s = open!(request(c, "POST", "/f/v1/stream", c.sk, [], body))
    {%{"event" => "values", "data" => %{"flags" => f}}, _} = next(s)
    assert f == %{}
  end

  test "POST: the user is verified only by a ket-user-token for context.user.appId", c do
    snap(c, 2, [row("o", %{allow_user_overrides: true})])

    reason = fn headers ->
      s = open!(client(c, %{user: %{appId: "alice"}}, headers))
      {%{"data" => %{"flags" => %{"o" => %{"reason" => r}}}}, s} = next(s)
      Mint.HTTP.close(s.conn)
      r
    end

    assert reason.([]) == "UNVERIFIED"
    assert reason.([{"ket-user-token", UserToken.mint(c.env_struct, "bob")}]) == "UNVERIFIED"
    refute reason.([{"ket-user-token", UserToken.mint(c.env_struct, "alice")}]) == "UNVERIFIED"
  end

  test "a revoked key ends the stream at the next heartbeat", c do
    {s, pid} = open_pid!(c, fn -> client(c, %{}) end)
    {%{"event" => "values"}, s} = next(s)
    :ok = Keys.revoke(c.pk_id)
    send(pid, :ket_flag_ping)
    {%{"event" => "error", "data" => %{"code" => "unauthenticated"}}, s} = next(s)
    {{:done, 200, ""}, _} = next(s)
  end

  test "POST: the stream evaluates with the edge's request facts, like /f/v1/evaluate", c do
    {:ok, rule} = Expr.compile(~s|request.userAgent == "KetTest/1"|)
    r = %{"id" => "r1", "kir" => rule.kir, "regex" => rule.regex, "serve" => "on"}
    snap(c, 2, [row("ua", %{rules: [r]})])

    s = open!(client(c, %{}, [{"user-agent", "KetTest/1"}]))
    {%{"event" => "values", "data" => %{"flags" => %{"ua" => ua}}}, _} = next(s)
    assert %{"value" => true, "ruleId" => "r1"} = ua
  end

  test "POST: an override for the stream's user reaches it without a config change", c do
    snap(c, 2, [row("o", %{allow_user_overrides: true})])
    usr = ID.derive_user(c.env, :app_user, "alice")
    # the shard owner must not need the (sandbox) DB while the stream holds it
    {:ok, _} = UserKV.list(c.env, usr)

    s = open!(client(c, %{user: %{appId: "alice"}}, [], c.sk))
    {%{"event" => "values", "data" => %{"flags" => %{"o" => %{"value" => false}}}}, s} = next(s)

    {:ok, _} = UserKV.put_reserved(c.env, usr, "$flags.o", %{"variant" => "on"})
    {%{"event" => "changed", "data" => %{"flags" => %{"o" => o}}}, _} = next(s)
    assert %{"value" => true, "reasonDetail" => "OVERRIDE"} = o
  end

  test "a connect takes a flag-bucket token", c do
    old = Application.get_env(:ket, :ingest)
    on_exit(fn -> Application.put_env(:ket, :ingest, old) end)
    rates = %{flags_pk: {1, 1}}
    Application.put_env(:ket, :ingest, Keyword.put(old || [], :rates, rates))
    :ets.delete_all_objects(RateLimit.table())

    s = open!(client(c, %{}))
    assert {429, "rate_limited"} == status(client(c, %{}))
    Mint.HTTP.close(s.conn)
  end

  test "target sets live in their own table: a flag row holds no set; a replaced set's rows go",
       c do
    {:ok, 1, %{targets: [{"on", {:ets, table, ref}}]}} = Snapshot.flag(c.env, "b")
    assert :ets.member(table, {ref, "u1"})

    assert {:ok, 1, %{"b" => %{variant: "on", reason: "TARGETING_MATCH"}}} =
             Snapshot.evaluate_all(c.env, %{"user" => %{"appId" => "u1"}}, keys: ["b"])

    snap(c, 2, [row("a"), row("b", %{targets: %{"on" => ["u2"]}})])
    {:ok, 2, %{targets: [{"on", {:ets, ^table, ref2}}]}} = Snapshot.flag(c.env, "b")
    assert ref2 != ref and :ets.member(table, {ref2, "u2"})
    assert :ets.select_count(table, [{{{ref, :_}}, [], [true]}]) == 0
  end

  # --- end to end ----------------------------------------------------------------------------------------------

  test "end to end: an Op creates a flag, evaluate serves it, a toggle reaches an open client stream",
       c do
    sys = %Actor{kind: :system, id: "system", org_id: c.org}

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: c.env_struct.project_id,
        slug: "e2e",
        name: "E",
        kind: :production
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: c.org, env_id: env.id, name: "pk"})

    {:ok, _} =
      Ops.run("flags.create", sys, %{
        "project_id" => c.env_struct.project_id,
        "key" => "e2e",
        "name" => "E",
        "value_type" => "boolean"
      })

    body = Jason.encode!(%{context: %{user: %{appId: "u1"}}})
    {{:done, 200, eval}, _} = next(request(c, "POST", "/f/v1/evaluate", pk, [], body))

    assert %{"flags" => %{"e2e" => %{"value" => false, "reason" => "DISABLED", "fv" => 1}}} =
             Jason.decode!(eval)

    s = open!(request(c, "POST", "/f/v1/stream", pk, [], body))
    {%{"event" => "values", "data" => %{"flags" => %{"e2e" => %{"fv" => 1}}}}, s} = next(s)

    {:ok, _} =
      Ops.run("flags.update", sys, %{
        "env_id" => env.id,
        "key" => "e2e",
        "default_serve" => %{"variant" => "on"}
      })

    {:ok, _} =
      Ops.run("flags.toggle", sys, %{"env_id" => env.id, "key" => "e2e", "enabled" => true})

    # the two writes may arrive as one change or two; the last one serves "on"
    s =
      case next(s) do
        {%{"event" => "changed", "data" => %{"flags" => %{"e2e" => %{"value" => true}}}}, s} -> s
        {%{"event" => "changed"}, s} -> s |> next() |> elem(1)
      end

    {:ok, _} =
      Ops.run("flags.toggle", sys, %{"env_id" => env.id, "key" => "e2e", "enabled" => false})

    {%{"event" => "changed", "data" => %{"flags" => %{"e2e" => e2e}}}, s} = next(s)
    assert %{"value" => false, "reason" => "DISABLED", "fv" => 4} = e2e
    Mint.HTTP.close(s.conn)
  end

  # 05 §4.4 / #65: the kill switch serves the off variant on every delivery path in under a second
  test "kill switch: client stream, server stream and evaluate serve off within 1 s of flags.toggle",
       c do
    sys = %Actor{kind: :system, id: "system", org_id: c.org}

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: c.env_struct.project_id,
        slug: "kill",
        name: "K",
        kind: :production
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: c.org, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org, env_id: env.id, name: "sk"})

    {:ok, _} =
      Ops.run("flags.create", sys, %{
        "project_id" => c.env_struct.project_id,
        "key" => "k",
        "name" => "K",
        "value_type" => "boolean"
      })

    {:ok, _} =
      Ops.run("flags.update", sys, %{
        "env_id" => env.id,
        "key" => "k",
        "rules" => [%{"expr" => "true", "rollout" => 100_000, "split" => [["on", 100_000]]}]
      })

    {:ok, _} =
      Ops.run("flags.toggle", sys, %{"env_id" => env.id, "key" => "k", "enabled" => true})

    body = Jason.encode!(%{context: %{user: %{appId: "u1"}}})
    client = until(open!(request(c, "POST", "/f/v1/stream", pk, [], body)), &client_k(&1, true))
    server = until(open!(request(c, "GET", "/f/v1/stream", sk, [], nil)), &server_k(&1, true))

    t0 = System.monotonic_time(:millisecond)

    {:ok, _} =
      Ops.run("flags.toggle", sys, %{"env_id" => env.id, "key" => "k", "enabled" => false})

    client = until(client, &client_k(&1, false))
    server = until(server, &server_k(&1, false))
    {{:done, 200, eval}, _} = next(request(c, "POST", "/f/v1/evaluate", pk, [], body))
    elapsed = System.monotonic_time(:millisecond) - t0

    assert %{"flags" => %{"k" => %{"value" => false, "variant" => "off", "reason" => "DISABLED"}}} =
             Jason.decode!(eval)

    assert elapsed < 1000, "kill switch took #{elapsed} ms"
    Mint.HTTP.close(client.conn)
    Mint.HTTP.close(server.conn)
  end

  # reads SSE blocks until one satisfies `pred`
  defp until(s, pred) do
    {block, s} = next(s)
    refute match?({:done, _, _}, block), "the stream ended"
    if pred.(block), do: s, else: until(s, pred)
  end

  defp client_k(%{"event" => e, "data" => %{"flags" => %{"k" => k}}}, on)
       when e in ~w(values changed),
       do: k["value"] == on and k["reason"] == if(on, do: "SPLIT", else: "DISABLED")

  defp client_k(_block, _on), do: false

  defp server_k(%{"event" => e, "data" => d}, on) when e in ~w(put patch),
    do: Enum.any?(d["flags"] || d["upsert"] || [], &(&1["key"] == "k" and &1["enabled"] == on))

  defp server_k(_block, _on), do: false

  # --- caps and slow consumers ---------------------------------------------------------------------------------

  test "caps per IP and pk key, and per env", c do
    config(max_per_ip: 1)
    s = open!(client(c, %{}))
    assert {503, "unavailable"} == status(client(c, %{}))
    # the per-IP cap is for pk keys only
    _ = open!(server(c))

    config(env_max: 2)
    assert {503, "unavailable"} == status(server(c))
    Mint.HTTP.close(s.conn)
  end

  test "a consumer whose mailbox passes max_queue is killed and leaves the hub", c do
    config(max_queue: 2)
    {s, pid} = open_pid!(c, fn -> server(c) end)
    {%{"event" => "put"}, _} = next(s)
    ref = Process.monitor(pid)

    :erlang.suspend_process(pid)
    for v <- 2..5, do: snap(c, v, [row("a", %{version: v})])
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert pids(c) == []
  end

  test "POST: include messages sends the eligible in-app messages, then a message event per change",
       c do
    live = fn key ->
      {:ok, _} =
        InApp.create(%{project_id: c.env_struct.project_id, env_id: c.env}, %{
          key: key,
          kind: "banner",
          spec: %{
            "trigger" => %{"manual" => true},
            "category" => "transactional",
            "content" => %{"title" => key}
          }
        })

      {:ok, _} = InApp.set_status(c.env, key, "live")
    end

    live.("one")
    body = %{context: %{user: %{anonymousId: "d1"}}, include: ["messages"]}

    {s, pid} =
      open_pid!(c, fn -> request(c, "POST", "/f/v1/stream", c.pk, [], Jason.encode!(body)) end)

    {%{"event" => "values"}, s} = next(s)
    {%{"event" => "message", "data" => %{"key" => "one", "eligible" => true} = m}, s} = next(s)
    assert m["content"]["title"] == "one"

    live.("two")
    {%{"event" => "message", "data" => %{"key" => "two", "eligible" => true}}, s} = next(s)

    {:ok, _} = InApp.set_status(c.env, "one", "paused")
    {%{"event" => "message", "data" => data}, s} = next(s)
    assert data == %{"id" => m["id"], "eligible" => false}
    quiet!(s, pid)

    # a stream that did not ask gets no message events
    {plain, pp} = open_pid!(c, fn -> client(c, %{user: %{anonymousId: "d2"}}) end)
    {%{"event" => "values"}, plain} = next(plain)
    live.("three")
    quiet!(plain, pp)
  end
end
