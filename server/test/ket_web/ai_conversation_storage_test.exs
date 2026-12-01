Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIConversationStorageTest do
  # Owner item 3i (04 §9 as built): a conversation is a routing and caching key whether or not it is stored. Through
  # a real listener against bench/mock-provider and a throwaway ClickHouse: a continuing conversation (same opening
  # messages, or the same cache key) stays on its previous target after the alias order changed while new ones
  # follow the new order; "Store conversations" off (env setting, request header) writes no ai_conversations row and
  # no bodies, and ai_conversations.list / get derive the conversation from the request log; a virtual key's bound
  # user reaches the stored conversation. Shares the AI snapshot, the shard and the writers: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Keys, Ops, Tenancy}

  alias Ket.AI.{
    Aliases,
    Budgets,
    Catalog,
    Conversation,
    Conversations,
    Providers,
    Snapshot
  }

  alias Ket.AI.Conversations.Writer, as: ConvWriter
  alias Ket.AI.Observe.Writer
  alias Ket.QueryFixture, as: F
  alias Ket.Shard.Store.DB.Row, as: ShardRow
  alias Ket.Tenancy.{Member, Membership}

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], conversation_timeout_ms: 2_000)
    Catalog.invalidate()
    {:ok, ch} = Ch.start_link(F.conn() ++ [database: fx.db])
    start_supervised!({Writer, conn: ch, read_conn: ch, flush_ms: 3_600_000})

    test_pid = self()
    handler = "ai-conv-storage-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward/4, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)
      Catalog.invalidate()

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    mock = start_supervised!({KetMock.Provider, notify: test_pid})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    {:ok, %{row: p}} =
      Providers.create(
        %{org_id: org.id, project_id: prj.id},
        %{
          slug: "oai",
          api_type: :openai,
          base_url: up <> "/v1",
          api_key: "k",
          settings: %{
            "prices" => %{
              "*" => %{
                "price_input" => 1_000_000,
                "price_output" => 2_000_000,
                "price_cache_read" => 100_000
              }
            }
          }
        },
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
    owner = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    c = %{
      org: org,
      prj: prj,
      env: env.id,
      sk: sk,
      port: port,
      provider: p.id,
      ch: ch,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }

    {:ok, _} = Aliases.create(prj.id, %{slug: "duo"})
    order!(c, "m-a", "m-b")
    c
  end

  @doc false
  def forward(_event, _m, meta, pid), do: send(pid, {:ai, meta})

  # the alias' first tier is `first`; `second` stays a candidate one tier below
  defp order!(c, first, second) do
    {:ok, _} =
      Aliases.set_targets(c.env, "duo", %{
        targets: [
          %{provider_id: c.provider, upstream_model: first, priority: 0},
          %{provider_id: c.provider, upstream_model: second, priority: 1}
        ]
      })

    Snapshot.flush(c.env, nil)
  end

  defp chat(c, messages, headers, key \\ nil) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    body = JSON.encode!(%{model: "duo", messages: messages})

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        "/ai/v1/chat/completions",
        [
          {"content-type", "application/json"},
          {"authorization", "Bearer " <> (key || c.sk)} | headers
        ],
        body
      )

    r = collect(conn, ref, %{status: nil, headers: [], body: ""})
    assert r.status == 200, r.body
    assert_receive {:mock_request, up}, 5_000
    assert_receive {:ai, meta}, 10_000
    Map.merge(r, %{model: JSON.decode!(up.body)["model"], meta: meta})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, s}, a -> %{a | status: s}
        {:headers, ^ref, h}, a -> %{a | headers: a.headers ++ h}
        {:data, ^ref, d}, a -> %{a | body: a.body <> d}
        {:done, ^ref}, a -> Map.put(a, :done, true)
        _, a -> a
      end)

    if acc[:done] do
      Mint.HTTP.close(conn)
      acc
    else
      collect(conn, ref, acc)
    end
  end

  defp h(r, name), do: r.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  # the counters after a response are a cast (stored) or a memory write after the bytes went out: wait for them
  defp turns!(c, cnv, n, stored \\ true) do
    eventually(fn ->
      if stored do
        match?({:ok, %{turns: ^n}}, Conversations.get(c.env, cnv))
      else
        match?(
          %{entry: %{turns: ^n}},
          Conversations.open(
            %{env_id: c.env, id: cnv, key_hash: "", external_id: nil, user_id: nil},
            store: false,
            now: System.system_time(:millisecond)
          )
        )
      end
    end)
  end

  defp eventually(fun, stop \\ System.monotonic_time(:millisecond) + 3_000) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > stop -> flunk("condition not met in time")
      true -> Process.sleep(5) && eventually(fun, stop)
    end
  end

  defp op(c, name, input), do: Ops.run(name, c.owner, Map.put(input, "env_id", c.env), conn: c.ch)

  @sys %{role: "system", content: "be brief"}

  test "a continuing conversation keeps its target; new ones follow the alias order", c do
    u = [{"ket-user-id", "u1"}]
    t1 = [@sys, %{role: "user", content: "hi"}]
    r1 = chat(c, t1, u)
    assert r1.model == "m-a"
    assert "cnv_" <> _ = cnv = h(r1, "ket-conversation-id")
    turns!(c, cnv, 1)

    # the alias now prefers m-b: a new conversation goes there
    order!(c, "m-b", "m-a")
    other = chat(c, [@sys, %{role: "user", content: "another"}], u)
    assert other.model == "m-b"
    refute h(other, "ket-conversation-id") == cnv

    # the same history (opening messages) continues on m-a, where its prompt cache is
    t2 = t1 ++ [%{role: "assistant", content: "yo"}, %{role: "user", content: "more"}]
    r2 = chat(c, t2, u)
    assert h(r2, "ket-conversation-id") == cnv
    assert r2.model == "m-a"
    assert r2.meta.sticky == true
    turns!(c, cnv, 2)

    r3 = chat(c, t2 ++ [%{role: "assistant", content: "ok"}, %{role: "user", content: "end"}], u)
    assert r3.model == "m-a"

    assert {:ok,
            %{identified_by: "history", provider_id: prv, upstream_model: "m-a", stored: true}} =
             eventually_get(c, cnv, 3)

    assert prv == c.provider

    # the stored row carries the identification and the pinned target
    :ok = ConvWriter.flush()

    assert %Conversation{
             identified_by: "history",
             provider_id: ^prv,
             provider: "oai",
             cache_hits: 0
           } =
             Repo.get(Conversation, cnv)
  end

  test "a cache key names the conversation and keeps it on one target", c do
    k = [{"ket-cache-key", "support-bot"}, {"ket-user-id", "u2"}]
    r1 = chat(c, [%{role: "user", content: "first"}], k)
    assert r1.model == "m-a"
    cnv = h(r1, "ket-conversation-id")
    turns!(c, cnv, 1)
    order!(c, "m-b", "m-a")

    # different messages, same key: the same conversation, still on m-a
    r2 = chat(c, [%{role: "user", content: "unrelated"}], k)
    assert h(r2, "ket-conversation-id") == cnv
    assert r2.model == "m-a"
    assert {:ok, %{identified_by: "cache_key"}} = eventually_get(c, cnv, 2)

    # the same key of another user is another conversation (keys are scoped like the history hash)
    r3 = chat(c, [%{role: "user", content: "first"}], [{"ket-cache-key", "support-bot"}])
    refute h(r3, "ket-conversation-id") == cnv
  end

  test "Store conversations off: no rows or bodies, sticky routing and the derived list still work",
       c do
    assert {:ok, %{effective: false, env: false}} =
             Ops.run(
               "ai_conversations.set_storage",
               c.owner,
               %{"project_id" => c.prj.id, "env_id" => c.env, "enabled" => false},
               []
             )

    assert {:ok, %{project: true, effective: false}} =
             Ops.run(
               "ai_conversations.get_storage",
               c.owner,
               %{"project_id" => c.prj.id, "env_id" => c.env},
               []
             )

    {:ok, _} = op(c, "ai_settings.update", %{"log_level" => "full"})
    u = [{"ket-user-id", "u3"}]
    t1 = [@sys, %{role: "user", content: "hi"}]
    r1 = chat(c, t1, u)
    cnv = h(r1, "ket-conversation-id")
    assert "cnv_" <> _ = cnv
    turns!(c, cnv, 1, false)

    order!(c, "m-b", "m-a")
    r2 = chat(c, t1 ++ [%{role: "assistant", content: "yo"}, %{role: "user", content: "?"}], u)
    assert h(r2, "ket-conversation-id") == cnv
    assert r2.model == "m-a"
    turns!(c, cnv, 2, false)

    :ok = ConvWriter.flush()
    refute Repo.exists?(from x in Conversation, where: x.env_id == ^c.env)
    # the entry is volatile state at the shard owner: never flushed
    :ok = Ket.Shard.flush()
    refute Repo.exists?(from x in ShardRow, where: x.env_id == ^c.env)

    # the request log holds the turns, at metadata level (no conversation bodies)
    :ok = Writer.flush()

    assert {:ok, %{source: "requests", conversations: [row]}} =
             op(c, "ai_conversations.list", %{})

    assert %{
             id: ^cnv,
             stored: false,
             turns: 2,
             identified_by: "history",
             upstream_model: "m-a",
             messages: nil
           } = row

    assert row.user_id == Ket.ID.derive_user(c.env, :app_user, "u3")

    assert {:ok, %{source: "requests", conversations: [_]}} =
             op(c, "ai_conversations.list", %{"user_id" => row.user_id})

    assert {:ok, %{conversations: []}} =
             op(c, "ai_conversations.list", %{
               "user_id" => Ket.ID.derive_user(c.env, :app_user, "x")
             })

    assert {:ok, %{id: ^cnv, stored: false}} =
             op(c, "ai_conversations.get", %{"conversation" => cnv})

    assert {:ok, %{requests: reqs}} = op(c, "ai_requests.list", %{"conversation_id" => cnv})
    assert length(reqs) == 2 and Enum.all?(reqs, &(&1.log_level == "metadata"))

    # overrides are durable state: refused while nothing is stored
    assert {:error, %{code: :conflict}} =
             op(c, "ai_conversations.set_override", %{"conversation" => cnv, "model" => "duo"})
  end

  test "the ket-store-conversation header turns storage off for one request; a vk's bound user is the row's user",
       c do
    r = chat(c, [%{role: "user", content: "secret"}], [{"ket-store-conversation", "false"}])
    cnv = h(r, "ket-conversation-id")
    turns!(c, cnv, 1, false)
    :ok = ConvWriter.flush()
    refute Repo.exists?(from x in Conversation, where: x.id == ^cnv)

    {:ok, vk, _, _} =
      Budgets.create_virtual_key(
        %{id: c.env},
        c.org.id,
        %{name: "vk", allowed_aliases: ["duo"], bound_user_id: "bound-1"},
        nil
      )

    r = chat(c, [%{role: "user", content: "hello"}], [{"ket-conversation-id", "vk-chat"}], vk)
    cnv = h(r, "ket-conversation-id")

    assert {:ok, %{user_id: user}} = eventually_get(c, cnv, 1)
    assert user == Ket.ID.derive_user(c.env, :app_user, "bound-1")
  end

  test "ai_spend.cache: prompt-cache hits and savings per provider and alias", c do
    order!(c, "m-a;cached=4", "m-b")
    for i <- 1..3, do: chat(c, [%{role: "user", content: "q#{i}"}], [])
    # the request row is pushed after the request telemetry: wait for the third
    eventually(fn ->
      :ok = Writer.flush()
      match?({:ok, %{rows: [%{requests: 3}]}}, op(c, "ai_spend.cache", %{}))
    end)

    assert {:ok, %{group_by: "provider", rows: [row]}} = op(c, "ai_spend.cache", %{})
    assert %{group: prv, requests: 3, cache_hits: 3, cache_read_tokens: 12} = row
    assert prv == c.provider
    # each request: 4 cached tokens at 0.1 instead of 1.0 USD per million, 3.6 µUSD rounded to 4
    assert row.savings_micros == 12

    assert {:ok, %{rows: [%{group: "mdl_" <> _, requests: 3}]}} =
             op(c, "ai_spend.cache", %{"group_by" => "alias"})

    assert {:error, %{code: :invalid_input}} =
             op(c, "ai_spend.cache", %{
               "from" => "2026-01-01T00:00:00Z",
               "to" => "2026-12-01T00:00:00Z"
             })
  end

  defp eventually_get(c, cnv, turns) do
    turns!(c, cnv, turns)
    Conversations.get(c.env, cnv)
  end
end
