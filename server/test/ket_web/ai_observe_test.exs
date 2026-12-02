Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIObserveTest do
  # Logging modes and redaction end to end (04 §12): a real listener, bench/mock-provider, the ai_requests /
  # ai_bodies writer against a throwaway ClickHouse. The log level per request (env setting, ket-log from sk and
  # vk, none, consent header, the $ai_logging_opt_out property), redacted bodies for JSON and SSE, object storage
  # for large sides, the ai_requests.* and ai_settings.* Ops with masking, DSR erasure and the body lifecycle.
  # Shares the key cache, the AI snapshot and the spend counters: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.AI.{Internal, Observe, Playground, Providers, Spend}
  alias Ket.AI.Observe.Writer
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @moduletag :tmp_dir

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx, tmp_dir: dir} do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])
    Application.put_env(:ket, Ket.Storage, root: dir)
    {:ok, ch} = Ch.start_link(F.conn() ++ [database: fx.db])
    Application.put_env(:ket, Ket.AI.Spend, conn: ch)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      Application.delete_env(:ket, Ket.AI.Spend)

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    if Process.whereis(Spend) == nil, do: start_supervised!(Spend)
    :ok = Spend.reset()
    start_supervised!({Writer, conn: ch, read_conn: ch, flush_ms: 3_600_000})

    test_pid = self()
    handler = "ai-observe-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ket, :ai, :observe, :recorded],
      fn _, _, meta, pid -> send(pid, {:recorded, meta}) end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    mock = start_supervised!({KetMock.Provider, []})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    key = fn kind ->
      {:ok, k, _} = Keys.issue(%{kind: kind, org_id: org.id, env_id: env.id, name: "#{kind}"})
      k
    end

    {:ok, %{row: p}} =
      Providers.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "oai", api_type: :openai, base_url: up <> "/v1", api_key: "up"},
        "t"
      )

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

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: viewer.id, role: "viewer"})

    %{
      ch: ch,
      env: env.id,
      provider: p.id,
      port: port,
      sk: key.(:sk),
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r2"},
      o: [conn: ch]
    }
  end

  @reply "write to ana@example.com"

  defp allow(c, model),
    do: {:ok, _} = Providers.set_direct(c.env, c.provider, model, true, :cancel)

  # --- HTTP ---------------------------------------------------------------------------------------------------------

  defp post(c, body, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    hs = [{"content-type", "application/json"} | headers]

    {:ok, conn, ref} =
      Mint.HTTP.request(conn, "POST", "/ai/v1/chat/completions", hs, JSON.encode!(body))

    collect(conn, ref, %{status: nil, headers: [], body: "", done: false})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, s}, a -> %{a | status: s}
        {:headers, ^ref, h}, a -> %{a | headers: a.headers ++ h}
        {:data, ^ref, d}, a -> %{a | body: a.body <> d}
        {:done, ^ref}, a -> %{a | done: true}
        _, a -> a
      end)

    if acc.done do
      Mint.HTTP.close(conn)
      acc
    else
      collect(conn, ref, acc)
    end
  end

  defp h(resp, name), do: resp.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  # one request; waits until Ket.AI.Observe recorded it and the writer flushed. `{rid, level, source}`
  defp chat(c, opts \\ []) do
    model = Keyword.get(opts, :model, "gpt;chunks=1;reply=" <> @reply)
    allow(c, model)
    key = Keyword.get(opts, :key, c.sk)

    content =
      Keyword.get(opts, :content, "my card is 4111 1111 1111 1111, mail me at ana@example.com")

    body =
      Map.merge(
        %{model: "oai/" <> model, messages: [%{role: "user", content: content}]},
        Keyword.get(opts, :body, %{})
      )

    r = post(c, body, [{"authorization", "Bearer " <> key} | Keyword.get(opts, :headers, [])])
    assert r.status == 200
    rid = h(r, "ket-request-id")
    assert "msg_" <> _ = h(r, "ket-message-id")
    assert_receive {:recorded, %{request_id: ^rid} = meta}, 10_000
    :ok = Writer.flush()
    {rid, meta.log_level, meta.log_level_source, r}
  end

  defp get(c, rid, actor \\ nil),
    do:
      Ops.run("ai_requests.get", actor || c.owner, %{"env_id" => c.env, "request_id" => rid}, c.o)

  defp body(c, rid, actor \\ nil),
    do:
      Ops.run(
        "ai_requests.get_body",
        actor || c.owner,
        %{"env_id" => c.env, "request_id" => rid},
        c.o
      )

  # --- tests --------------------------------------------------------------------------------------------------------

  test "the log level is respected per request", c do
    # env default metadata: the row, no bodies
    {rid, :metadata, :env, _} = chat(c, headers: [{"ket-user-id", "u-1"}])
    assert {:ok, row} = get(c, rid)
    assert %{log_level: "metadata", log_level_source: "env", has_body: false, status: "ok"} = row
    assert row.user_id == Ket.ID.derive_user(c.env, :app_user, "u-1")
    assert row.app_user_id == "u-1" and row.provider_id == c.provider and row.usage.output == 1
    assert {:error, %{code: :not_found}} = body(c, rid)

    # an sk caller raises it to full
    {rid, :full, :header, _} = chat(c, headers: [{"ket-log", "full"}])
    assert {:ok, %{has_body: true, log_level: "full"}} = get(c, rid)
    assert {:ok, b} = body(c, rid)
    [msg] = b.request["messages"]
    assert msg["content"] == "my card is [CARD_1], mail me at [EMAIL_1]"

    assert get_in(b.response, ["choices", Access.at(0), "message", "content"]) ==
             "write to [EMAIL_1]"

    assert b.redactions == %{"CARD" => 1, "EMAIL" => 1} and b.response_kind == "json"
    refute b.masked

    # an sk caller may switch it off: no row, still counted (vk callers may only lower it: Ket.AI.RedactTest; a vk
    # key reaches no model before aliases, #75/#82)
    before = Spend.current(c.env, :env, nil).day.requests
    {rid, :none, :header, _} = chat(c, headers: [{"ket-log", "none"}])
    assert {:error, %{code: :not_found}} = get(c, rid)
    assert Spend.current(c.env, :env, nil).day.requests == before + 1

    # a consent bitmask with ai_logging denied caps at metadata
    {rid, :metadata, :opt_out, _} =
      chat(c, headers: [{"ket-log", "full"}, {"ket-consent", Integer.to_string(0x4001)}])

    assert {:ok, %{has_body: false, log_level_source: "opt_out"}} = get(c, rid)

    # the env setting raises the default; a header lowers it again
    assert {:ok, %{log_level: "full"}} =
             Ops.run("ai_settings.update", c.owner, %{"env_id" => c.env, "log_level" => "full"})

    {rid, :full, :env, _} = chat(c)
    assert {:ok, %{has_body: true}} = get(c, rid)
    {_rid, :metadata, :header, _} = chat(c, headers: [{"ket-log", "metadata"}])

    assert {:ok, %{log_level: "full", body_retention_days: 30, redact_patterns: []}} =
             Ops.run("ai_settings.get", c.viewer, %{"env_id" => c.env})

    assert {:error, %{code: :forbidden}} =
             Ops.run("ai_settings.update", c.viewer, %{"env_id" => c.env, "log_level" => "none"})
  end

  test "an end user's $ai_logging_opt_out property keeps the bodies out", c do
    user = Ket.ID.derive_user(c.env, :app_user, "opted")
    {:ok, env_bin} = Ket.ID.decode(c.env, "env")
    {:ok, user_bin} = Ket.ID.decode(user, "usr")

    Ch.query!(
      c.ch,
      """
      INSERT INTO user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
      VALUES ({env:UUID}, {user:UUID}, '$ai_logging_opt_out', 'true', 'bool', 1, 0, now64(3), generateUUIDv4())
      """,
      %{"env" => Ecto.UUID.cast!(env_bin), "user" => Ecto.UUID.cast!(user_bin)}
    )

    # the body field form of the user id (OA `user`) counts too
    {rid, :full, :header, _} = chat(c, headers: [{"ket-log", "full"}], body: %{user: "opted"})

    assert {:ok, %{has_body: false, log_level: "metadata", log_level_source: "opt_out"}} =
             get(c, rid)

    assert {:error, %{code: :not_found}} = body(c, rid)

    {rid, :full, :header, _} = chat(c, headers: [{"ket-log", "full"}, {"ket-user-id", "other"}])
    assert {:ok, %{has_body: true}} = get(c, rid)
  end

  test "streams are captured and stored as redacted SSE; custom patterns apply", c do
    assert {:ok, %{redact_patterns: [%{name: "ORDER"}]}} =
             Ops.run("ai_settings.update", c.owner, %{
               "env_id" => c.env,
               "redact_patterns" => [%{"name" => "ORDER", "pattern" => "ORD-\\d{6}"}]
             })

    {rid, :full, :header, r} =
      chat(c,
        headers: [{"ket-log", "full"}],
        content: "order ORD-123456",
        body: %{stream: true, stream_options: %{include_usage: true}}
      )

    assert r.body =~ "ana@example.com"
    assert {:ok, %{stream: true, usage_estimated: false}} = get(c, rid)
    assert {:ok, b} = body(c, rid)
    assert b.response_kind == "sse"
    assert b.response =~ "write to [EMAIL_1]"
    refute b.response =~ "ana@example.com"
    assert b.response =~ "data: [DONE]"
    assert hd(b.request["messages"])["content"] == "order [ORDER_1]"

    # without pii:read every string is masked, the structure stays
    assert {:ok, m} = body(c, rid, c.viewer)

    assert m.masked and
             hd(m.request["messages"]) == %{"role" => "user", "content" => "[MASKED 15 chars]"}

    assert m.response =~ ~s("content":"[MASKED 18 chars]")
    refute m.response =~ ~s("content":"write to)
  end

  test "requests list and get: filters, paging, masking without pii:read", c do
    {r1, _, _, _} =
      chat(c, headers: [{"ket-user-id", "ana"}, {"ket-properties", ~s({"plan":"pro"})}])

    {r2, _, _, _} = chat(c, headers: [{"ket-user-id", "bob"}, {"ket-trace-id", "t-1"}])
    {r3, _, _, _} = chat(c, headers: [{"ket-client", "web"}])

    list = fn params, actor ->
      Ops.run("ai_requests.list", actor || c.owner, Map.put(params, "env_id", c.env), c.o)
    end

    assert {:ok, %{requests: [a, b], next: next}} = list.(%{"limit" => 2}, nil)
    assert [a.id, b.id] == [r3, r2] and next != nil
    assert {:ok, %{requests: [x], next: nil}} = list.(%{"limit" => 2, "after" => next}, nil)
    assert x.id == r1 and x.properties == %{"plan" => "pro"} and x.app_user_id == "ana"
    assert a.client == "web" and a.key_kind == "sk" and b.trace_id == "t-1"

    ana = Ket.ID.derive_user(c.env, :app_user, "ana")
    assert {:ok, %{requests: [%{id: ^r1}]}} = list.(%{"user_id" => ana}, nil)
    assert {:ok, %{requests: [_, _, _]}} = list.(%{"provider_id" => c.provider}, nil)
    assert {:ok, %{requests: []}} = list.(%{"status" => "error"}, nil)
    assert {:error, %{code: :invalid_input}} = list.(%{"user_id" => "nope"}, nil)

    # viewer: ai:read but no pii:read
    assert {:ok, %{requests: rows}} = list.(%{}, c.viewer)
    assert Enum.all?(rows, &(&1.app_user_id == nil))
    assert {:ok, %{app_user_id: nil, id: ^r1}} = get(c, r1, c.viewer)
    assert {:error, %{code: :not_found}} = get(c, Ket.ID.generate("air"))
  end

  test "large sides go to object storage; DSR erasure and the body lifecycle", c do
    big = for _ <- 1..200_000, into: "", do: <<Enum.random(?a..?z)>>

    {rid, :full, :header, _} =
      chat(c, headers: [{"ket-log", "full"}, {"ket-user-id", "erase-me"}], content: big)

    {:ok, rid_bin} = Ket.ID.decode(rid, "air")

    [[ref, inline]] =
      Ch.query!(
        c.ch,
        "SELECT request_ref, length(request) FROM ai_bodies WHERE request_id = {id:UUID}",
        %{"id" => Ecto.UUID.cast!(rid_bin)}
      ).rows

    assert ref =~ "/ai-bodies/" and inline == 0
    assert {:ok, _} = Ket.Storage.get(ref)
    assert {:ok, b} = body(c, rid)
    assert hd(b.request["messages"])["content"] == big

    user = Ket.ID.derive_user(c.env, :app_user, "erase-me")

    # an object that cannot be deleted keeps every row (the only record of its key), and the DSR fails
    path = Path.join(c.tmp_dir, ref)
    saved = File.read!(path)
    File.rm!(path)
    File.mkdir_p!(Path.join(path, "x"))
    assert {:error, %{code: :unavailable}} = Observe.forget_user(c.env, user, conn: c.ch)
    assert {:ok, _} = get(c, rid)
    File.rm_rf!(path)
    File.write!(path, saved)

    assert {:ok, 1} = Observe.forget_user(c.env, user, conn: c.ch)
    assert {:error, _} = Ket.Storage.get(ref)
    assert {:error, %{code: :not_found}} = get(c, rid)

    # a body past its retention: the object and the row go, a fresh one stays
    row = fn ts ->
      {:ok, r} = get_row(c)
      %{r | request_id: Ket.ID.generate("air"), ts: ts}
    end

    old = row.(DateTime.add(DateTime.utc_now(), -31 * 86_400))
    fresh = row.(DateTime.utc_now())

    for r <- [old, fresh] do
      Writer.push(r, %{
        request: JSON.encode!(%{"messages" => [%{"content" => big}]}),
        response: nil,
        kind: :json,
        org_id: c.owner.org_id,
        project_id: Ket.Tenancy.get_environment(c.env).project_id,
        retention_days: 30,
        redact: []
      })
    end

    :ok = Writer.flush()
    assert {:ok, 1} = Observe.prune_bodies(conn: c.ch)
    assert {:error, %{code: :not_found}} = body(c, old.request_id)
    assert {:ok, _} = body(c, fresh.request_id)
  end

  test "a body side over 8 MB is stored as a truncation marker", c do
    huge = String.duplicate("a", 9 * 1_048_576)
    {rid, :full, :header, _} = chat(c, headers: [{"ket-log", "full"}], content: huge)
    assert {:ok, b} = body(c, rid)
    assert %{"$truncated" => %{"bytes" => n}} = b.request
    assert n > 9 * 1_048_576
  end

  defp full!(c),
    do:
      {:ok, %{log_level: "full"}} =
        Ops.run("ai_settings.update", c.owner, %{"env_id" => c.env, "log_level" => "full"})

  test "a Ket call recorded without bodies at level full stores none", c do
    full!(c)
    rid = Ket.ID.generate("air")

    assert :full =
             Internal.record(%{
               request_id: rid,
               org_id: c.owner.org_id,
               env_id: c.env,
               model: "oai/gpt",
               ingress_format: :oa_chat,
               egress_format: :oa_chat,
               attempts: 0,
               usage: nil,
               usage_estimated: false,
               status: :error,
               error: :upstream_error,
               purpose: "decision"
             })

    :ok = Writer.flush()
    assert {:ok, %{has_body: false, log_level: "full"}} = get(c, rid)
  end

  test "playground calls at level full store their request and response", c do
    full!(c)
    model = "gpt;chunks=1;reply=" <> @reply
    allow(c, model)
    msgs = [%{"role" => "user", "content" => "hi ana@example.com"}]
    target = %{env_id: c.env, org_id: c.owner.org_id}

    for {stream?, kind} <- [{false, "json"}, {true, "sse"}] do
      run = "run-b#{stream?}"

      assert {:ok, %{results: [%{ok: true, request_id: "air_" <> _ = rid}]}} =
               Playground.run(target, run, ["oai/" <> model], msgs, %{}, stream: stream?)

      :ok = Writer.flush()
      assert {:ok, %{has_body: true}} = get(c, rid)
      assert {:ok, b} = body(c, rid)
      assert b.response_kind == kind
      assert hd(b.request["messages"])["content"] == "hi [EMAIL_1]"
      # JSON comes back decoded, SSE as text
      assert JSON.encode!(b.response) =~ "write to [EMAIL_1]"
    end
  end

  # a template request row (the shape Ket.AI.Observe hands the writer)
  defp get_row(c) do
    {:ok,
     %{
       env_id: c.env,
       ts: DateTime.utc_now(),
       request_id: nil,
       conversation_id: "",
       message_id: "",
       user_id: nil,
       app_user_id: "",
       key_id: nil,
       key_kind: "sk",
       provider_slug: "oai",
       provider_id: c.provider,
       model: "oai/gpt",
       alias: "",
       alias_id: nil,
       upstream_model: "gpt",
       route_reason: "direct",
       status: "ok",
       http_status: 200,
       error: "",
       stream: false,
       input: 1,
       output: 1,
       cache_read: 0,
       cache_write_5m: 0,
       cache_write_1h: 0,
       reasoning: 0,
       cost_micros: 0,
       upstream_cost_micros: nil,
       usage_estimated: false,
       latency_ms: 1,
       ttft_ms: 0,
       upstream_ms: 0,
       overhead_us: 0,
       retention_days: 365,
       api_type: "openai",
       ingress_format: "oa_chat",
       egress_format: "oa_chat",
       translated: false,
       attempts: 1,
       abort_action: "",
       finish_reason: "",
       client: "",
       trace_id: "",
       properties: %{},
       log_level: "full",
       log_level_source: "env",
       body_key: ""
     }}
  end
end
