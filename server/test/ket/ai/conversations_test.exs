defmodule Ket.AI.ConversationsTest do
  # Conversation state (04 §9): identity, effects as override changes, the owner-held entry and its ai_conversations
  # copy, the ai_conversations.* Ops and the idle sweep. Shares the shard, the writer and the AI snapshot: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.AI.{Aliases, Catalog, Conversations, Providers}
  alias Ket.AI.Conversations.Writer
  alias Ket.Shard.Flusher
  alias Ket.Shard.Store.DB
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    # the node-global shard flusher may still back off (up to 5 s) on writes an earlier test left while no sandbox
    # owner existed; a first read here syncs it with a 2 s deadline, so let it settle against this test's owner first
    :ok = Flusher.sync(15_000)
    Catalog.invalidate()
    previous = Application.get_env(:ket, Ket.AI)
    # the first read of a key loads it from the store: give it more than the request path's 5 ms
    Application.put_env(:ket, Ket.AI, conversation_timeout_ms: 2_000)

    on_exit(fn ->
      Catalog.invalidate()

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    {:ok, %{row: p}} =
      Providers.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "oai", api_type: :openai, base_url: "https://llm.example/v1", api_key: "k"},
        "t"
      )

    {:ok, a} = Aliases.create(prj.id, %{slug: "cheaper"})

    {:ok, _} =
      Aliases.set_targets(env.id, "cheaper", %{
        targets: [%{provider_id: p.id, upstream_model: "gpt-4o-mini"}]
      })

    mem = Repo.insert!(%Member{email: "c#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: mem.id, role: "developer"})
    dev = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}

    %{env: env.id, alias_id: a.alias.id, dev: dev}
  end

  defp msgs(n), do: for(i <- 1..n, do: %{"role" => "user", "content" => "m#{i}"})

  test "identity: explicit keys first, a derived hash stable across turns and scoped by user",
       c do
    sys = %{"role" => "system", "content" => "be brief"}
    body = %{"messages" => [sys | msgs(1)]}
    id = fn b, h, scope -> Conversations.identify(c.env, :oa_chat, b, h, scope) end

    a = id.(body, [], {"usr_a", "key_1"})
    # a later turn keeps its first messages: same conversation
    assert id.(%{"messages" => [sys | msgs(3)]}, [], {"usr_a", "key_1"}).id == a.id
    assert "cnv_" <> _ = a.id
    # another user, or another first message, is another conversation
    refute id.(body, [], {"usr_b", "key_1"}).id == a.id

    refute id.(%{"messages" => [sys, %{"role" => "user", "content" => "x"}]}, [], {"usr_a", "k"}).id ==
             a.id

    # key order inside a message does not matter (canonical JSON)
    flipped = %{"messages" => [%{"content" => "be brief", "role" => "system"} | msgs(1)]}
    assert id.(flipped, [], {"usr_a", "key_1"}).id == a.id

    # body session_id > x-session-id > ket-conversation-id; explicit ids are env-scoped, not user-scoped
    h = [{"x-session-id", "xs"}, {"ket-conversation-id", "kc"}]
    assert %{external_id: "s1"} = id.(Map.put(body, "session_id", "s1"), h, {"usr_a", nil})
    assert %{external_id: "xs"} = id.(body, h, {"usr_a", nil})
    kc = id.(body, [{"ket-conversation-id", "kc"}], {"usr_a", nil})
    assert kc.id == id.(body, [{"ket-conversation-id", "kc"}], {"usr_b", nil}).id
    # the cnv_ id sent back names the same conversation
    assert id.(body, [{"ket-conversation-id", kc.id}], {nil, nil}).id == kc.id

    # Gemini needs an explicit key; nothing to hash is no conversation
    assert id.(nil, [], {nil, "k"}) == nil
    assert Conversations.identify(c.env, :gm_gen, nil, [], {nil, "k"}) == nil

    assert %{external_id: "g"} =
             Conversations.identify(c.env, :gm_gen, nil, [{"x-session-id", "g"}], {nil, nil})

    assert id.(%{"messages" => []}, [], {nil, "k"}) == nil
  end

  test "conversation effects become override changes", c do
    aliases = %{"cheaper" => %{id: c.alias_id}}

    assert %{model_override: id, auto_pin: nil} =
             Conversations.changes(
               [%{"t" => "ai.conversation.set_model", "model" => "cheaper"}],
               aliases
             )

    assert id == c.alias_id

    # a ModelRef keeps its placeholder (R-27): the router resolves it on each request
    assert %{model_override: "$$ket:alias=cheaper"} =
             Conversations.changes(
               [
                 %{
                   "t" => "ai.conversation.set_model",
                   "model" => %{"alias" => "cheaper", "id" => "$$ket:alias=cheaper"}
                 }
               ],
               aliases
             )

    assert %{model_override: "oai/gpt-4o"} =
             Conversations.changes([
               %{"t" => "ai.conversation.set_model", "model" => %{"id" => "raw:oai/gpt-4o"}}
             ])

    assert %{model_override: nil} =
             Conversations.changes([%{"t" => "ai.conversation.set_model", "model" => nil}])

    assert %{effort_override: "low"} =
             Conversations.changes([
               %{"t" => "ai.conversation.set_model_reasoning_effort", "v" => "low"}
             ])

    assert Conversations.changes([
             %{"t" => "ai.conversation.set_model_reasoning_effort", "v" => "huge"}
           ]) == %{}

    assert %{metadata: %{"topic" => "billing"}} =
             Conversations.changes([
               %{"t" => "ai.conversation.set_metadata", "key" => "topic", "value" => "billing"}
             ])

    assert %{model_override: nil, effort_override: nil, params_override: %{}} =
             Conversations.changes([
               %{"t" => "ai.conversation.set_model", "model" => "cheaper"},
               %{"t" => "ai.conversation.clear_overrides"}
             ])

    # request effects are not conversation changes
    assert Conversations.changes([%{"t" => "ai.tag", "key" => "a", "value" => "b"}]) == %{}

    # a non-scalar metadata value is ignored instead of raising on the request path
    assert Conversations.changes([
             %{"t" => "ai.conversation.set_metadata", "key" => "k", "value" => %{"a" => 1}},
             %{"t" => "ai.conversation.set_metadata", "key" => "n", "value" => 3}
           ]) == %{metadata: %{"n" => "3"}}
  end

  test "identity hardening: invalid header keys are ignored, cache_control does not split", c do
    first = %{"role" => "user", "content" => "hi"}
    body = %{"messages" => [first]}
    derived = Conversations.identify(c.env, :oa_chat, body, [], {"usr_a", nil})

    for bad <- [<<0xFF, 0xFE>>, "a" <> <<0>> <> "b"] do
      assert Conversations.identify(
               c.env,
               :oa_chat,
               body,
               [{"x-session-id", bad}],
               {"usr_a", nil}
             ) ==
               derived
    end

    marked = %{"messages" => [Map.put(first, "cache_control", %{"type" => "ephemeral"})]}
    assert Conversations.identify(c.env, :oa_chat, marked, [], {"usr_a", nil}).id == derived.id
  end

  test "a cnv_ id sent from another env never overwrites this env's row", c do
    env = Repo.get!(Ket.Tenancy.Environment, c.env)

    {:ok, other} =
      Tenancy.create_environment(%{
        project_id: env.project_id,
        slug: "stg",
        name: "S",
        kind: :staging
      })

    ident = Conversations.explicit(c.env, "mine")
    Conversations.record(Conversations.open(ident), %{usage: %{input: 1, output: 1}, messages: 1})
    eventually(fn -> match?(%{entry: %{turns: 1}}, Conversations.open(ident)) end)
    :ok = Writer.flush()

    # env `other` names the same cnv_ id (it leaked through a response header)
    foreign = Conversations.explicit(other.id, ident.id, "usr_x")
    assert foreign.id == ident.id
    fc = Conversations.open(foreign)
    Conversations.record(fc, %{usage: %{input: 9, output: 9}, messages: 5})
    Conversations.record(fc, %{usage: %{input: 9, output: 9}, messages: 5})
    eventually(fn -> match?(%{entry: %{turns: 2}}, Conversations.open(foreign)) end)
    :ok = Writer.flush()

    assert %{env_id: env_id, turns: 1, user_id: nil} = Repo.get(Ket.AI.Conversation, ident.id)
    assert env_id == c.env
  end

  test "retention: conversations ended past it are deleted, shard rows too", c do
    ident = Conversations.explicit(c.env, "old-1", nil)
    Conversations.record(Conversations.open(ident), %{usage: %{input: 1, output: 1}, messages: 1})
    eventually(fn -> match?(%{state: "ok"}, Conversations.open(ident)) end)
    :ok = Writer.flush()

    assert {:ok, 0} = Conversations.purge(retention_ms: -60_000)
    assert {:ok, 1} = Conversations.end_idle(idle_ms: -60_000)
    :ok = Writer.flush()
    assert {:ok, 0} = Conversations.purge()
    assert {:ok, 1} = Conversations.purge(retention_ms: -60_000)
    assert Repo.get(Ket.AI.Conversation, ident.id) == nil

    key = {c.env, {:cnv, "cnv_retention_probe"}}
    {:ok, []} = DB.write(nil, [{key, %{a: 1}, 0, 1}])
    assert {:ok, {%{a: 1}, 1}} = DB.load(nil, key)
    :ok = DB.delete([key])
    assert {:ok, {%{}, 0}} = DB.load(nil, key)
  end

  test "the owner counts every request; the row follows; Ops read and override", c do
    ident = Conversations.explicit(c.env, "chat-1", nil)
    conv = Conversations.open(ident)
    assert conv.state == "new"

    usage = %{input: 100, output: 20, cache_read: 30, cache_write_5m: 5, cache_write_1h: 0}

    for _ <- 1..2,
        do:
          Conversations.record(conv, %{
            usage: usage,
            cost_micros: 7,
            messages: 4,
            target: {"prv_x", "m"},
            message_id: "msg_1"
          })

    eventually(fn -> match?(%{state: "ok", entry: %{turns: 2}}, Conversations.open(ident)) end)
    %{entry: e} = Conversations.open(ident)

    assert {e.tokens_in, e.tokens_out, e.cache_read, e.cache_write, e.cost_micros} ==
             {200, 40, 60, 10, 14}

    assert e.last_target == {"prv_x", "m"}

    # ctx.conversation: turns includes this request, usage is up to the previous one (plus this one in .background)
    v = Conversations.view(Map.put(conv |> Map.put(:entry, e), :length, 5), [])
    assert %{"id" => id, "externalId" => "chat-1", "length" => 5, "turns" => 3} = v

    assert v["usage"] == %{
             "tokens" => 310,
             "inputTokens" => 200,
             "outputTokens" => 40,
             "cacheReadTokens" => 60,
             "cacheWriteTokens" => 10,
             "costMicros" => 14,
             "requests" => 2
           }

    assert Conversations.view(Map.put(conv, :entry, e), [], %{output: 5})["usage"]["requests"] ==
             3

    :ok = Writer.flush()
    run = fn op, params -> Ops.run(op, c.dev, params) end

    assert {:ok, %{conversations: [%{id: ^id, turns: 2, usage: %{tokens: 310}}], next: nil}} =
             run.("ai_conversations.list", %{"env_id" => c.env})

    assert {:ok, %{conversations: []}} =
             run.("ai_conversations.list", %{
               "env_id" => c.env,
               "user_id" => Ket.ID.generate("usr")
             })

    # by the app's id or the cnv_ id
    assert {:ok, %{id: ^id, turns: 2}} =
             run.("ai_conversations.get", %{"env_id" => c.env, "conversation" => "chat-1"})

    assert {:ok, %{id: ^id}} =
             run.("ai_conversations.get", %{"env_id" => c.env, "conversation" => id})

    assert {:ok,
            %{
              model_override: alias_id,
              effort_override: "low",
              params_override: %{"temperature" => 0.2}
            }} =
             run.("ai_conversations.set_override", %{
               "env_id" => c.env,
               "conversation" => "chat-1",
               "model" => "cheaper",
               "effort" => "low",
               "params" => %{"temperature" => 0.2}
             })

    assert alias_id == c.alias_id
    assert %{entry: %{model_override: ^alias_id, turns: 2}} = Conversations.open(ident)

    assert {:error, %{code: :unknown_model}} =
             run.("ai_conversations.set_override", %{
               "env_id" => c.env,
               "conversation" => "chat-1",
               "model" => "nope"
             })

    assert {:error, %{code: :invalid_input}} =
             run.("ai_conversations.set_override", %{
               "env_id" => c.env,
               "conversation" => "chat-1",
               "effort" => "huge"
             })

    assert {:ok, %{model_override: nil, effort_override: nil, params_override: %{}}} =
             run.("ai_conversations.clear_override", %{"env_id" => c.env, "conversation" => id})

    # an app may pre-set a conversation that has not started
    assert {:ok, %{turns: 0, model_override: ^alias_id}} =
             run.("ai_conversations.set_override", %{
               "env_id" => c.env,
               "conversation" => "later",
               "model" => "cheaper"
             })

    assert %{state: "ok", entry: %{model_override: ^alias_id}} =
             Conversations.open(Conversations.explicit(c.env, "later"))

    assert {:error, %{code: :not_found}} =
             run.("ai_conversations.get", %{"env_id" => c.env, "conversation" => "never"})
  end

  test "idle conversations end once; a new request reopens them", c do
    ident = Conversations.explicit(c.env, "idle-1", nil)
    conv = Conversations.open(ident)
    Conversations.record(conv, %{usage: %{input: 1, output: 1}, messages: 1})
    eventually(fn -> match?(%{state: "ok"}, Conversations.open(ident)) end)
    :ok = Writer.flush()

    # idle_ms < 0: everything counts as idle
    assert {:ok, 1} = Conversations.end_idle(idle_ms: -60_000)
    :ok = Writer.flush()
    assert %{ended_at: %DateTime{}} = Repo.get(Ket.AI.Conversation, ident.id)
    assert {:ok, 0} = Conversations.end_idle(idle_ms: -60_000)

    Conversations.record(conv, %{usage: %{input: 1, output: 1}, messages: 2})
    eventually(fn -> match?(%{entry: %{turns: 2}}, Conversations.open(ident)) end)
    :ok = Writer.flush()
    assert %{ended_at: nil, turns: 2} = Repo.get(Ket.AI.Conversation, ident.id)
  end

  test "identified by explicit id, cache key or history (owner item 3i)", c do
    body = %{"messages" => [%{"role" => "user", "content" => "hi"}]}
    id = fn b, h, who -> Conversations.identify(c.env, :oa_chat, b, h, who) end

    assert %{source: "explicit"} = id.(body, [{"ket-conversation-id", "x"}], {nil, "k"})
    assert %{source: "history"} = h = id.(body, [], {"usr_a", "k"})

    # ket-cache-key outranks the history; the body's prompt_cache_key only stands in for missing history
    assert %{source: "cache_key"} = ck = id.(body, [{"ket-cache-key", "bot"}], {"usr_a", "k"})
    refute ck.id == h.id
    other = %{"messages" => [%{"role" => "user", "content" => "other"}]}
    assert id.(other, [{"ket-cache-key", "bot"}], {"usr_a", "k"}).id == ck.id
    refute id.(body, [{"ket-cache-key", "bot"}], {"usr_b", "k"}).id == ck.id
    assert %{source: "history"} = id.(Map.put(body, "prompt_cache_key", "pk"), [], {"usr_a", "k"})
    assert %{source: "cache_key"} = id.(%{"prompt_cache_key" => "pk"}, [], {"usr_a", "k"})
  end

  test "storage off: the entry is volatile state at the owner, no row and no shard state (owner item 3i)",
       c do
    ident = Conversations.explicit(c.env, "mem-1", nil)
    conv = Conversations.open(ident, store: false)
    assert %{state: "new", store: false} = conv

    Conversations.record(conv, %{
      usage: %{input: 10, output: 2, cache_read: 5},
      messages: 2,
      target: {"prv_x", "m"},
      user_id: "usr_v"
    })

    fx = [%{"t" => "ai.conversation.set_model", "model" => "cheaper"}]
    conv = Conversations.persist(conv, Conversations.changes(fx))
    # both are casts to the owner
    eventually(fn ->
      match?(
        %{entry: %{turns: 1, model_override: m}} when m != nil,
        Conversations.open(ident, store: false)
      )
    end)

    again = Conversations.open(ident, store: false)

    assert %{
             state: "ok",
             entry: %{turns: 1, cache_hits: 1, last_target: {"prv_x", "m"}, user_id: "usr_v"}
           } = again

    assert again.entry.model_override == conv.entry.model_override
    assert Conversations.view(again, [])["stored"] == false

    :ok = Writer.flush()
    refute Repo.get(Ket.AI.Conversation, ident.id)
    :ok = Ket.Shard.flush()
    assert {:ok, {%{}, 0}} = DB.load(nil, Conversations.key(ident))
    # nothing reached the owner either: the stored side starts fresh
    assert %{state: "new"} = Conversations.open(ident)
  end

  defp eventually(fun, stop \\ System.monotonic_time(:millisecond) + 2_000) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > stop -> flunk("condition not met in time")
      true -> Process.sleep(5) && eventually(fun, stop)
    end
  end
end
