Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIConversationsTest do
  # Conversations through the proxy (04 §9) over a real listener against bench/mock-provider: owner example 4
  # (03 §8: a sync ai.conversation.newMessage hook switches long conversations to a cheaper model on the message that
  # crosses the threshold, and the switch sticks) as a deployed Elixir hook, the .background and ended hooks, the
  # ket.auto pin, and overrides set through the app API. Shares the key cache, the AI snapshot, the shard and the
  # hook registry: not async.
  use Ket.RepoCase, async: false

  alias Ket.AI.{Aliases, Catalog, Conversations, Providers, Snapshot}
  alias Ket.AI.Conversations.Writer
  alias Ket.{Keys, Tenancy}
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:ket, Ket.AI)
    storage = Application.get_env(:ket, Ket.Storage)
    # the first read of a conversation loads it from the store: more than the request path's 5 ms
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], conversation_timeout_ms: 2_000)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))
    Catalog.invalidate()
    Ket.IngestWALMemory.reset()

    test_pid = self()
    handler = "ai-conv-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward/4, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)
      Catalog.invalidate()

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)

      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)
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
    target = %{org_id: org.id, project_id: prj.id}

    {:ok, %{row: p}} =
      Providers.create(
        target,
        %{slug: "oai", api_type: :openai, base_url: up <> "/v1", api_key: "k"},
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
    c = %{org: org, prj: prj, env: env.id, sk: sk, port: port, provider: p.id, target: target}

    map!(c, "default", "gpt")
    alias!(c, "cheaper", "cheap", %{usage_description: "cheap and fast"})
    c
  end

  @doc false
  def forward(_event, m, meta, pid), do: send(pid, {:ai, m, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp chat(c, model, messages, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    body = JSON.encode!(%{model: model, messages: messages})

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        "/ai/v1/chat/completions",
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk} | headers],
        body
      )

    collect(conn, ref, %{status: nil, headers: [], body: ""})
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

  defp msgs(n),
    do:
      for(
        i <- 1..n,
        do: %{role: if(rem(i, 2) == 1, do: "user", else: "assistant"), content: "m#{i}"}
      )

  defp h(r, name), do: r.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    Map.put(r, :json, JSON.decode!(r.body))
  end

  defp event do
    assert_receive {:ai, m, meta}, 10_000
    if meta[:purpose] == "decision", do: event(), else: {m, meta}
  end

  defp alias!(c, slug, model, attrs) do
    {:ok, _} = Aliases.create(c.prj.id, Map.put(attrs, :slug, slug))
    map!(c, slug, model)
  end

  defp map!(c, slug, model) do
    {:ok, _} =
      Aliases.set_targets(c.env, slug, %{
        targets: [%{provider_id: c.provider, upstream_model: model}]
      })
  end

  defp decider!(c, model) do
    {:ok, _} =
      Catalog.override(c.prj.id, c.provider, model, %{
        "kind" => "chat",
        "capabilities" => ["json_schema"]
      })

    map!(c, "ket.decider", model)
  end

  # the update path is a cast after the response: wait until the owner has counted `turns`
  defp turns!(c, ref, turns) do
    eventually(fn -> match?({:ok, %{turns: ^turns}}, Conversations.get(c.env, ref)) end)
  end

  defp eventually(fun, stop \\ System.monotonic_time(:millisecond) + 3_000) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > stop -> flunk("condition not met in time")
      true -> Process.sleep(5) && eventually(fun, stop)
    end
  end

  # --- owner example 4 ----------------------------------------------------------------------------------------------

  @owner_example_4 """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks,
      do: [
        # the family max (500 ms): its events.trigger goes through ingest, slow on a loaded test machine
        {"ai.conversation.newMessage", timeout_ms: 500},
        {"ai.conversation.newMessage.background", []},
        {"ai.conversation.ended", []}
      ]

    @impl true
    def capabilities, do: ["events:write"]

    # 03 §8 example 4. tokenSpendingWarn is -1 so that "env month tokens above it" holds while ctx.spending reads
    # zeros (the spend counters are #79).
    @token_spending_warn -1

    @impl true
    def handle("ai.conversation.newMessage", ctx, api) do
      c = ctx["conversation"]

      if c["length"] > 10 or c["usage"]["tokens"] > 50_000 do
        {:ok, _} =
          API.call(api, "events.trigger", %{
            "name" => "long_conversation",
            "user" => %{"app_id" => ctx["user"]["appId"]},
            "data" => ctx
          })

        effort =
          if get_in(ctx, ["spending", "month", "tokens"]) > @token_spending_warn,
            do: [%{"t" => "ai.conversation.set_model_reasoning_effort", "v" => "low"}],
            else: []

        {:ok, nil, [%{"t" => "ai.conversation.set_model", "model" => "cheaper"} | effort]}
      else
        {:ok, nil, []}
      end
    end

    def handle("ai.conversation.newMessage.background", ctx, _api) do
      send(:ket_conv_test, {:background, ctx})
      {:ok, nil, []}
    end

    def handle("ai.conversation.ended", ctx, _api) do
      send(:ket_conv_test, {:ended, ctx})
      {:ok, nil, []}
    end
  end
  """

  # CI job owner-examples (01 §3.4) runs the tests with this tag
  @tag :owner_example
  test "owner example 4: the message that crosses the threshold and every later one route to cheaper",
       c do
    Process.register(self(), :ket_conv_test)
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})

    {:ok, v} =
      ElixirHooks.create(
        c.target,
        %{slug: "long-chats", files: %{"hooks.ex" => @owner_example_4}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(c.prj.id, v.id)
    {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_example4"})

    :ok =
      Dispatch.install(c.env, %{version: 1, project_id: c.prj.id, org_id: c.org.id, hooks: hooks})

    headers = [{"ket-conversation-id", "chat-1"}, {"ket-user-id", "u1"}]

    # 3 messages: the default model; the conversation and message ids come back
    r = chat(c, "default", msgs(3), headers)
    assert r.status == 200
    assert h(r, "ket-model") == "default"
    assert "cnv_" <> _ = cnv = h(r, "ket-conversation-id")
    assert "msg_" <> _ = msg1 = h(r, "ket-message-id")
    assert upstream().json["model"] == "gpt"
    {_, meta} = event()
    assert {meta.conversation_id, meta.message_id, meta.conv_state} == {cnv, msg1, "new"}
    assert meta.conversation_hook_status == "ok"

    # .background: after the response, this request's usage counted
    assert_receive {:background, bg}, 5_000
    assert %{"id" => ^cnv, "turns" => 1, "length" => 3} = bg["conversation"]
    assert %{"requests" => 1, "outputTokens" => 5} = bg["conversation"]["usage"]
    turns!(c, "chat-1", 1)

    # 11 messages: the sync hook switches this very request (OD-05), effort low on the same request
    r = chat(c, "default", msgs(11), headers)
    assert r.status == 200
    assert h(r, "ket-model") == "cheaper"
    assert h(r, "ket-route-reason") == "conversation"
    assert %{"model" => "cheap", "reasoning_effort" => "low"} = upstream().json
    {_, meta} = event()
    assert meta.cache_reset_reason == "conversation_set_model"
    assert meta.parent_message_id == msg1
    assert Enum.any?(meta.route_trace, &(&1.stage == "conversation"))

    # the long_conversation event carries the ctx as data, conversation included
    appended =
      for {env, events} <- Ket.IngestWALMemory.appended(),
          env == c.env,
          e <- events,
          do: if(is_tuple(elem(e, 0)), do: elem(e, 0), else: e)

    assert [ev] = Enum.filter(appended, &(elem(&1, 0) == "long_conversation"))

    props = Jason.decode!(elem(ev, 8))
    assert %{"conversation" => %{"id" => ^cnv, "length" => 11}} = props["$script_data"]
    turns!(c, "chat-1", 2)

    # request 12 routes to cheaper too, with no cache reset (same target as the last turn)
    r = chat(c, "default", msgs(12), headers)
    assert h(r, "ket-model") == "cheaper"
    assert upstream().json["model"] == "cheap"
    {_, meta} = event()
    assert meta.cache_reset_reason == nil
    turns!(c, "chat-1", 3)

    # the override sticks even when a later request is short (the hook sets nothing then)
    r = chat(c, "default", msgs(1), headers)
    assert h(r, "ket-model") == "cheaper"
    assert %{"model" => "cheap", "reasoning_effort" => "low"} = upstream().json
    turns!(c, "chat-1", 4)

    assert {:ok, %{turns: 4, messages: 12, effort_override: "low", model_override: m}} =
             Conversations.get(c.env, cnv)

    assert m == Snapshot.get(c.env).aliases["cheaper"].id

    # idle → ai.conversation.ended
    :ok = Writer.flush()
    assert {:ok, n} = Conversations.end_idle(idle_ms: -60_000)
    assert n >= 1
    assert_receive {:ended, ended}, 5_000
    assert %{"id" => ^cnv, "turns" => 4} = ended["conversation"]
  end

  test "the effort override is clamped to the overriding model's levels, not the requested one's",
       c do
    {:ok, _} =
      Catalog.override(c.prj.id, c.provider, "cheap", %{
        "kind" => "chat",
        "effort_levels" => ["medium", "high"]
      })

    assert {:ok, _} =
             Conversations.set_override(c.env, "c-eff", %{model: "cheaper", effort: "low"})

    r = chat(c, "default", [%{role: "user", content: "x"}], [{"ket-conversation-id", "c-eff"}])
    assert h(r, "ket-model") == "cheaper"
    assert %{"model" => "cheap", "reasoning_effort" => "medium"} = upstream().json
  end

  # --- ket.auto pin and app-API overrides ---------------------------------------------------------------------------

  test "ket.auto is pinned per conversation; set_override and clear_override route the next requests",
       c do
    alias!(c, "smart", "smart", %{usage_description: "strong reasoning"})
    decider!(c, "dec;choice=smart")

    a = [{"ket-conversation-id", "c-auto"}]
    r = chat(c, "ket.auto", [%{role: "user", content: "prove it"}], a)
    assert h(r, "ket-model") == "smart"
    event()
    turns!(c, "c-auto", 1)

    # the decider now answers cheaper: the pinned conversation keeps smart, another one decides again
    decider!(c, "dec;choice=cheaper")
    r = chat(c, "ket.auto", [%{role: "user", content: "and now?"}], a)
    assert h(r, "ket-model") == "smart"
    {_, meta} = event()

    assert Enum.any?(
             meta.route_trace,
             &(&1.stage == "resolve" and &1.decision =~ "pinned")
           )

    r = chat(c, "ket.auto", [%{role: "user", content: "fresh"}], [{"ket-conversation-id", "c-2"}])
    assert h(r, "ket-model") == "cheaper"

    # the app API's equivalent of setModel, then clearOverrides
    assert {:ok, %{model_override: _}} =
             Conversations.set_override(c.env, "c-3", %{model: "smart"})

    r = chat(c, "default", [%{role: "user", content: "x"}], [{"ket-conversation-id", "c-3"}])
    assert h(r, "ket-model") == "smart"
    assert h(r, "ket-route-reason") == "conversation"

    assert {:ok, %{model_override: nil}} = Conversations.clear_override(c.env, "c-3")
    r = chat(c, "default", [%{role: "user", content: "x"}], [{"ket-conversation-id", "c-3"}])
    assert h(r, "ket-model") == "default"

    # no explicit id: the derived key keeps one user's turns together
    u = [{"ket-user-id", "u9"}]
    first = [%{role: "system", content: "be brief"}, %{role: "user", content: "hi"}]
    r1 = chat(c, "default", first, u)

    r2 =
      chat(
        c,
        "default",
        first ++ [%{role: "assistant", content: "yo"}, %{role: "user", content: "?"}],
        u
      )

    assert h(r1, "ket-conversation-id") == h(r2, "ket-conversation-id")

    refute h(chat(c, "default", first, [{"ket-user-id", "u10"}]), "ket-conversation-id") ==
             h(r1, "ket-conversation-id")
  end
end
