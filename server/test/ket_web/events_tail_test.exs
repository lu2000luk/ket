defmodule KetWeb.EventsTailTest do
  # 02 §6.9, 08 §2.7: the live tail end to end over a real Bandit listener (ingest through the edge router, the stream
  # through `/api/v1`). Shares the key cache, the tail process and the in-memory WAL of the node: not async.
  use Ket.RepoCase, async: false

  alias Ket.Accounts.Limiter
  alias Ket.Ingest.{RateLimit, Tail}
  alias Ket.{IngestWALMemory, Keys, Repo, Tenancy}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    on_exit(fn ->
      Application.delete_env(:ket, Tail)
      Application.delete_env(:ket, KetWeb.EventsTail)
    end)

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

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    viewer = member(org, prj, "viewer")
    nobody = member(org, nil, nil)

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)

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
    %{env: env.id, pk: pk, sk: sk, viewer: pat(org, viewer), nobody: pat(org, nobody), port: port}
  end

  defp member(org, prj, role) do
    m = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "member"})
    if prj, do: Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: role})
    m
  end

  defp pat(org, m) do
    exp = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    {:ok, token, _} =
      Keys.issue(%{kind: :pat, org_id: org.id, member_id: m.id, name: "p", expires_at: exp})

    token
  end

  # --- ingest through the edge router ---------------------------------------------------------------------------

  defp ingest(c, events) do
    conn =
      Plug.Test.conn(:post, "/i/v1/batch", Jason.encode!(%{"events" => events}))
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> c.pk)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert conn.status == 200, conn.resp_body
  end

  defp ev(name, user, props \\ %{}),
    do: %{"event" => name, "anonymous_id" => user, "properties" => props}

  # --- SSE client (Mint, passive) -------------------------------------------------------------------------------

  defp sse(c, query, token) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    headers =
      case token do
        nil -> []
        {:cookie, t} -> [{"cookie", "ket_session=" <> t}]
        t -> [{"authorization", "Bearer " <> t}]
      end

    {:ok, conn, _ref} =
      Mint.HTTP.request(
        conn,
        "GET",
        "/api/v1/environments/#{c.env}/events/tail?" <> query,
        headers,
        nil
      )

    %{conn: conn, buf: "", status: nil, done: false}
  end

  defp next(s, timeout) do
    case String.split(s.buf, "\n\n", parts: 2) do
      [block, rest] ->
        {parse(block), %{s | buf: rest}}

      [_] when s.done ->
        {{:done, s.status, s.buf}, s}

      [_] ->
        {:ok, conn, responses} = Mint.HTTP.recv(s.conn, 0, timeout)

        responses
        |> Enum.reduce(%{s | conn: conn}, fn
          {:status, _, status}, s -> %{s | status: status}
          {:data, _, data}, s -> %{s | buf: s.buf <> data}
          {:done, _}, s -> %{s | done: true}
          _, s -> s
        end)
        |> next(timeout)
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

  # the stream is admitted (and the tail subscribed) once the `retry` line arrives
  defp open!(c, query \\ "", token \\ nil) do
    s = sse(c, query, token || c.viewer)
    {:retry, s} = next(s, 5_000)
    s
  end

  defp frame!(s, timeout \\ 5_000) do
    case next(s, timeout) do
      {%{"event" => "rows", "data" => d}, s} -> {d, s}
      {:ping, s} -> frame!(s, timeout)
      other -> flunk("expected a rows frame, got #{inspect(elem(other, 0))}")
    end
  end

  defp status(c, query, token) do
    {{:done, status, body}, s} = next(sse(c, query, token), 5_000)
    Mint.HTTP.close(s.conn)
    {status, Jason.decode!(body)["code"]}
  end

  # --- the stream -----------------------------------------------------------------------------------------------

  test "tail shows events within 1 s", c do
    s = open!(c)
    ingest(c, [ev("checkout", "anon-1", %{"plan" => "pro"})])

    # within 1 s of the 200, without sleeping: the frame must already be on the socket
    {frame, _} = frame!(s, 1_000)

    assert %{"rows" => [row], "dropped" => 0, "sampled_out" => 0, "seq" => 0} = frame

    assert %{
             "event" => "checkout",
             "distinct_id" => "anon-1",
             "anonymous_id" => "anon-1",
             "app_user_id" => nil,
             "verified" => false,
             "properties" => %{"plan" => "pro"},
             "truncated" => false
           } = row

    refute Map.has_key?(row, "ip")
  end

  test "a grouped event shows its groups", c do
    s = open!(c)
    # secret key: a public-key event cannot register the new group types (Ket.Groups)
    ingest(%{c | pk: c.sk}, [
      Map.put(ev("buy", "anon-1"), "groups", %{"company" => "acme", "team" => "t1"})
    ])

    {%{"rows" => [row]}, _} = frame!(s, 1_000)
    assert %{"event" => "buy", "groups" => %{"company" => "acme", "team" => "t1"}} = row
    # the WAL got the group-column form of the same event
    assert [{_, [{_, %{group_0: _}}]}] = IngestWALMemory.appended()
  end

  test "rows accept the WAL's group-column form" do
    ev = put_elem(event("a"), 12, [{"company", "acme"}])
    assert Tail.row({ev, %{group_0: "acme"}}) == Tail.row(ev)
    assert %{groups: %{"company" => "acme"}} = Tail.row(ev)
  end

  test "server-side filters by event name and by user", c do
    s = open!(c, "event[]=buy&event[]=view&user=bob")

    ingest(c, [ev("buy", "alice"), ev("buy", "bob"), ev("other", "bob"), ev("view", "bob")])

    {%{"rows" => rows}, _} = frame!(s)
    assert Enum.map(rows, &{&1["event"], &1["distinct_id"]}) == [{"buy", "bob"}, {"view", "bob"}]

    s = open!(c, "event=buy")
    ingest(c, [ev("view", "x"), ev("buy", "y")])
    {%{"rows" => [%{"event" => "buy"}]}, _} = frame!(s)
  end

  test "props filters read properties and promoted columns; user matches a usr_ id; rows carry set",
       c do
    props =
      URI.encode_www_form(
        Jason.encode!([["plan", "eq", "pro"], ["$browser", "is_not_set"], ["n", "gte", 2]])
      )

    s = open!(c, "props=" <> props)

    ingest(c, [
      ev("a", "u", %{"plan" => "pro", "n" => 3}),
      ev("b", "u", %{"plan" => "free", "n" => 3}),
      ev("c", "u", %{"plan" => "pro", "n" => 1}),
      ev("d", "u", %{"plan" => "pro", "n" => 2, "$browser" => "Firefox"})
    ])

    {%{"rows" => rows}, _} = frame!(s)
    assert Enum.map(rows, & &1["event"]) == ["a"]

    usr = Ket.ID.derive_user(c.env, :anonymous, "bob")
    s = open!(c, "user=" <> usr)
    ingest(c, [ev("x", "alice"), Map.put(ev("y", "bob"), "set", %{"plan" => "pro"})])
    {%{"rows" => [row]}, _} = frame!(s)

    assert %{"event" => "y", "user_id" => ^usr, "set" => %{"plan" => "pro"}, "set_once" => nil} =
             row

    s = open!(c, "props=" <> URI.encode_www_form(Jason.encode!([["$os", "eq", "Linux"]])))
    ingest(c, [ev("z", "u", %{"$os" => "Linux"}), ev("w", "u", %{"$os" => "iOS"})])
    {%{"rows" => [%{"event" => "z", "columns" => %{"os" => "Linux"}}]}, _} = frame!(s)

    # an object value never matches `contains` and keeps the stream alive (it used to crash it)
    obj = Jason.encode!([["plan", "contains", %{"a" => 1}], ["plan", "contains", "PR"]])
    s = open!(c, "props=" <> URI.encode_www_form(obj))
    probe = open!(c, "event=p")
    ingest(c, [ev("o", "u", %{"plan" => "pro"}), ev("p", "u", %{"plan" => "pro"})])
    {%{"rows" => [%{"event" => "p"}]}, _} = frame!(probe)

    assert {:error, _, %Mint.TransportError{reason: :timeout}, []} =
             Mint.HTTP.recv(s.conn, 0, 300)

    assert {400, "invalid_input"} ==
             status(c, "props=" <> URI.encode_www_form(~s([["k","like","x"]])), c.viewer)
  end

  test "the warnings stream shows ingestion warnings as they are counted", c do
    s = open!(c, "stream=warnings")
    ingest(c, [ev("$bogus", "u")])
    {%{"rows" => [row]}, _} = frame!(s)
    assert %{"code" => "unknown_builtin", "event" => "$bogus", "count" => 1} = row
  end

  test "the per-connection rate cap drops and counts the excess", c do
    # 100 rows/s in 50 ms windows: 5 rows per frame
    Application.put_env(:ket, KetWeb.EventsTail, rate: 100, flush_ms: 50)
    s = open!(c)
    ingest(c, for(i <- 1..8, do: ev("e#{i}", "u")))

    {%{"rows" => rows, "dropped" => 3}, _} = frame!(s)
    assert Enum.map(rows, & &1["event"]) == ~w(e1 e2 e3 e4 e5)
  end

  test "large properties are elided", c do
    s = open!(c)
    ingest(c, [ev("big", "u", %{"blob" => String.duplicate("x", 4000)})])
    {%{"rows" => [row]}, _} = frame!(s)
    assert %{"properties" => nil, "truncated" => true} = row
  end

  test "authz: a token, events:read through the roles, the env's sk", c do
    assert {401, "unauthenticated"} == status(c, "", nil)
    assert {401, "unauthenticated"} == status(c, "", "ket_pat_nope")
    assert {403, "forbidden"} == status(c, "", c.nobody)
    assert {403, "forbidden"} == status(c, "", c.pk)
    assert {400, "invalid_input"} == status(c, "bogus=1", c.viewer)

    s = open!(c, "", c.sk)
    ingest(c, [ev("checkout", "a")])
    {%{"rows" => [_]}, _} = frame!(s)
  end

  test "the dashboard's session cookie opens the stream (EventSource cannot send a bearer header)",
       c do
    Limiter.reset()

    m =
      Repo.get_by!(Member, id: Repo.one!(from(g in ProjectGrant, select: g.member_id, limit: 1)))

    m
    |> Ecto.Changeset.change(password_hash: Argon2.hash_pwd_salt("correct horse battery"))
    |> Repo.update!()

    {:ok, token, _, _} =
      Ket.Accounts.login(m.email, "correct horse battery", %{ip: nil, user_agent: nil})

    assert {401, "unauthenticated"} == status(c, "", {:cookie, String.duplicate("x", 43)})
    s = open!(c, "", {:cookie, token})
    ingest(c, [ev("checkout", "a")])
    {%{"rows" => [_]}, _} = frame!(s)
  end

  test "connection caps answer tail_limit", c do
    Application.put_env(:ket, Tail, per_credential: 1)
    _s = open!(c)
    assert {429, "tail_limit"} == status(c, "", c.viewer)
    # another credential still gets in
    _s = open!(c, "", c.sk)
  end

  # --- publishing (edge side) -----------------------------------------------------------------------------------

  defp event(name) do
    {name, 1_700_000_000_000, "anon", nil, nil, nil, 0, :crypto.strong_rand_bytes(16), "{}", nil,
     nil, [], [], false}
  end

  test "nothing is published while nobody is subscribed; sampled to the env budget", c do
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, Tail.topic(c.env))

    # broadcast delivery to local subscribers is synchronous: nothing sent means nothing received now
    :ok = Tail.publish(c.env, [event("a")])
    refute_received {:ket_tail, _, _, _}

    Application.put_env(:ket, Tail, sample_rate: 2)
    :ok = Tail.admit(c.env, :test)
    :ok = Tail.publish(c.env, Enum.map(~w(a b c d e), &event/1))
    assert_received {:ket_tail, _, [%{event: "a"}, %{event: "b"}], 3}
    :ok = Tail.publish(c.env, [event("f")])
    assert_received {:ket_tail, _, [], 1}

    :ok = Tail.release()
    :ok = Tail.publish(c.env, [event("g")])
    refute_received {:ket_tail, _, [%{event: "g"}], _}
  end

  test "a connection that does not read is killed", c do
    Application.put_env(:ket, Tail, max_queue: 1)
    test = self()

    pid =
      spawn(fn ->
        :ok = Tail.admit(c.env, :slow)
        send(test, :admitted)
        receive do: (:never -> :ok)
      end)

    ref = Process.monitor(pid)
    assert_receive :admitted
    :ok = Tail.publish(c.env, [event("a")])
    :ok = Tail.publish(c.env, [event("b")])
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    # the tail process saw the exit: the env's group is empty again
    :sys.get_state(Tail)
    assert :pg.get_members(Ket.Ingest.TailScope, c.env) == []
  end
end
