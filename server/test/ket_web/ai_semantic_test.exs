Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AISemanticTest do
  # #167 semantic cache (04 §8.8, §25.8) through the real AI listener against bench/mock-provider (bag-of-words
  # embeddings, echo chat) and a throwaway ClickHouse database migrated with the real migrations: the golden
  # near-duplicate fixtures hit above the threshold and miss below, user / shared scope, the opt-out and bypass
  # rules, stream replay, telemetry and the stats / purge Ops. The AI snapshot and app env are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.AI.{Aliases, Budgets, Providers}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  @fixtures Path.expand("../../../bench/fixtures/ai", __DIR__)
  @golden @fixtures
          |> Path.join("semantic/near_duplicates.json")
          |> File.read!()
          |> JSON.decode!()

  setup_all do
    fx = F.setup_db()
    ch = F.db_conn(fx)
    Application.put_env(:ket, Ket.AI.SemanticCache, read: ch, write: ch)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.AI.SemanticCache)
      F.drop(fx)
    end)

    :ok
  end

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    test_pid = self()

    on_exit(fn ->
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

    # the handlers are global and a store runs in the background: only this test's env reaches this test (a
    # previous test's late store once satisfied the next test's `stored/1` before its own store committed)
    handler = "ai-semantic-test-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:ket, :ai, :request], [:ket, :ai, :semantic_cache, :store]],
      &__MODULE__.forward_event/4,
      {test_pid, env.id}
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    {:ok, %{row: oai}} =
      Providers.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "oai", api_type: :openai, base_url: up <> "/v1", api_key: "up-oai"},
        "t"
      )

    {:ok, _} = Aliases.create(prj.id, %{slug: "ket-embedder", kind: "embedding"})

    {:ok, _} =
      Aliases.set_targets(env.id, "ket-embedder", %{
        targets: [%{provider_id: oai.id, upstream_model: "emb;embed=bow"}]
      })

    {:ok, _} = Aliases.create(prj.id, %{slug: "chat", kind: "chat"})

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

    mem = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    c = %{
      env: env.id,
      prj: prj.id,
      oai: oai.id,
      port: port,
      sk: sk,
      actor: %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    }

    semantic(c, %{"threshold" => @golden["threshold"]})
    c
  end

  @doc false
  def forward_event(_event, _m, %{env_id: other}, {_pid, env}) when other not in [nil, env],
    do: :ok

  def forward_event([:ket, :ai, :semantic_cache, :store], _m, meta, {pid, _env}),
    do: send(pid, {:stored, meta.result})

  def forward_event(_event, measurements, meta, {pid, _env}),
    do: send(pid, {:ai, measurements, meta})

  # the `chat` alias with semantic settings (a long lookup deadline: the test database is not the hot path)
  defp semantic(c, settings, extra \\ %{}) do
    {:ok, _} =
      Aliases.set_targets(
        c.env,
        "chat",
        Map.merge(
          %{
            targets: [%{provider_id: c.oai, upstream_model: "gpt;echo=1"}],
            response_cache: %{
              semantic: Map.merge(%{"enabled" => true, "lookup_timeout_ms" => 5000}, settings)
            }
          },
          extra
        )
      )
  end

  # --- HTTP -------------------------------------------------------------------------------------------------------

  defp request(c, path, headers, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    {:ok, conn, ref} = Mint.HTTP.request(conn, "POST", path, headers, body)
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

  defp ask(c, prompt, opts \\ []) do
    headers =
      [
        {"content-type", "application/json"},
        {"authorization", "Bearer " <> Keyword.get(opts, :key, c.sk)}
      ] ++
        case Keyword.get(opts, :user, "u1") do
          nil -> []
          u -> [{"ket-user-id", u}]
        end ++ Keyword.get(opts, :headers, [])

    body =
      Map.merge(
        # an explicit cold temperature: an absent one is the provider default and bypasses
        %{model: "chat", messages: [%{role: "user", content: prompt}], temperature: 0},
        Keyword.get(opts, :body, %{})
      )

    resp = request(c, "/ai/v1/chat/completions", headers, JSON.encode!(body))
    Map.put(resp, :chat_calls, chat_calls())
  end

  # every mock request of the call has arrived before its response (the mock notifies before answering)
  defp chat_calls(n \\ 0) do
    receive do
      {:mock_request, %{path: p}} ->
        chat_calls(if String.ends_with?(p, "/chat/completions"), do: n + 1, else: n)
    after
      0 -> n
    end
  end

  defp h(resp, name), do: resp.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  defp content(resp),
    do: JSON.decode!(resp.body)["choices"] |> hd() |> get_in(["message", "content"])

  defp stored, do: assert_receive({:stored, :ok}, 10_000)

  defp app_event do
    assert_receive {:ai, _m, %{origin: :app} = meta}, 10_000
    meta
  end

  # a miss that is stored: the answer is the prompt (echo)
  defp seed(c, prompt, opts \\ []) do
    r = ask(c, prompt, opts)
    assert r.status == 200
    assert h(r, "ket-cache-semantic") == "miss"
    assert r.chat_calls == 1
    stored()
    r
  end

  # --- golden near-duplicates -------------------------------------------------------------------------------------

  test "near-duplicate fixture prompts hit above the threshold and miss below", c do
    seed(c, @golden["seed"])

    for %{"prompt" => p, "expect" => expect} <- @golden["cases"] do
      r = ask(c, p)
      assert r.status == 200

      case expect do
        "hit" ->
          assert h(r, "ket-cache") == "hit", p
          assert h(r, "ket-cache-semantic") == "hit"
          assert String.to_float(h(r, "ket-cache-similarity")) >= @golden["threshold"]
          assert r.chat_calls == 0
          # the stored answer of the seed, not an answer to this prompt
          assert content(r) == @golden["seed"]

        "miss" ->
          assert h(r, "ket-cache-semantic") == "miss", p
          assert r.chat_calls == 1
          assert content(r) == p
          stored()
      end
    end
  end

  test "a higher threshold turns the farther near-duplicate into a miss", c do
    semantic(c, %{"threshold" => @golden["strict"]["threshold"]})
    seed(c, @golden["seed"], user: "strict")

    for %{"prompt" => p, "expect" => expect} <- @golden["strict"]["cases"] do
      r = ask(c, p, user: "strict")
      assert h(r, "ket-cache-semantic") == expect, p
      if expect == "miss", do: stored()
    end
  end

  test "a hit is reported in telemetry with zero usage and the saved usage", c do
    seed(c, @golden["seed"])
    assert %{cache_status: :miss, semantic_cache: :miss} = app_event()

    ask(c, @golden["seed"])

    assert %{
             cache_status: :hit,
             semantic_cache: :hit,
             cache_similarity: sim,
             usage: %{input: 0, output: 0},
             saved_usage: %{input: i}
           } = app_event()

    assert sim >= 0.99 and i > 0
    # the embedding calls count as Ket's own requests
    assert_received {:ai, _,
                     %{origin: :ket_feature, purpose: "semantic_cache", model_kind: :embedding}}
  end

  # --- scope ------------------------------------------------------------------------------------------------------

  test "scope user keeps users apart and bypasses without a user id; shared is env-wide", c do
    seed(c, @golden["seed"], user: "alice")
    assert h(ask(c, @golden["seed"], user: "alice"), "ket-cache-semantic") == "hit"

    r = ask(c, @golden["seed"], user: "bob")
    assert h(r, "ket-cache-semantic") == "miss"
    stored()

    # the user may also come from the body
    assert h(ask(c, @golden["seed"], user: nil, body: %{user: "bob"}), "ket-cache-semantic") ==
             "hit"

    r = ask(c, @golden["seed"], user: nil)
    assert h(r, "ket-cache-semantic") == "bypass"
    assert h(r, "ket-warning") =~ "no end-user id"
    assert r.chat_calls == 1

    semantic(c, %{"scope" => "shared"})
    seed(c, "a question everyone asks about the opening hours of the museum", user: "carol")

    assert h(
             ask(c, "a question everyone asks about the opening hours of the museum",
               user: "dave"
             ),
             "ket-cache-semantic"
           ) == "hit"

    assert h(
             ask(c, "a question everyone asks about the opening hours of the museum", user: nil),
             "ket-cache-semantic"
           ) == "hit"
  end

  # review D #167-2: an end-user key cannot claim another user's id
  test "scope user of an end-user key is the key, not the claimed id", c do
    seed(c, @golden["seed"], user: "alice")

    {:ok, vk, _, _} =
      Budgets.create_virtual_key(
        %{id: c.env},
        c.actor.org_id,
        %{name: "vk", allowed_aliases: ["chat"]},
        nil
      )

    r = ask(c, @golden["seed"], user: "alice", key: vk)
    assert r.status == 200
    assert h(r, "ket-cache-semantic") == "miss"
    stored()

    # its own partition, whatever id it sends (or none)
    assert h(ask(c, @golden["seed"], user: nil, key: vk), "ket-cache-semantic") == "hit"
  end

  # review D #167-5: refresh never answers from the semantic cache, but still writes
  test "ket-cache: refresh skips the semantic lookup", c do
    seed(c, @golden["seed"])
    r = ask(c, @golden["seed"], headers: [{"ket-cache", "refresh"}])
    assert h(r, "ket-cache-semantic") == "miss"
    assert r.chat_calls == 1
    stored()
  end

  # --- opt-out and bypass rules -----------------------------------------------------------------------------------

  test "opt-out headers, tools, temperature, multi-turn and their alias opt-ins", c do
    seed(c, @golden["seed"])

    r = ask(c, @golden["seed"], headers: [{"ket-cache", "off"}])
    assert h(r, "ket-cache-semantic") == nil and h(r, "ket-cache") == nil
    assert r.chat_calls == 1

    r = ask(c, @golden["seed"], headers: [{"ket-cache", "on;semantic=off"}])
    assert h(r, "ket-cache-semantic") == nil
    assert h(r, "ket-cache") == "miss"
    assert r.chat_calls == 1

    tools = %{tools: [%{type: "function", function: %{name: "f", parameters: %{type: "object"}}}]}

    for {body, why} <- [
          {tools, "tools"},
          {%{temperature: 0.9}, "temperature"},
          # review D #167-7: no temperature is the provider default 1.0
          {%{temperature: nil}, "temperature"},
          # review D #167-1: an image is invisible to the text vector
          {%{
             messages: [
               %{
                 role: "user",
                 content: [
                   %{type: "text", text: @golden["seed"]},
                   %{type: "image_url", image_url: %{url: "https://img.example/b.png"}}
                 ]
               }
             ]
           }, "non-text"},
          {%{
             messages: [
               %{role: "user", content: "first"},
               %{role: "assistant", content: "ok"},
               %{role: "user", content: @golden["seed"]}
             ]
           }, "user turn"}
        ] do
      r = ask(c, @golden["seed"], body: body)
      assert h(r, "ket-cache-semantic") == "bypass"
      assert h(r, "ket-warning") =~ why
      assert r.chat_calls == 1
    end

    semantic(c, %{"allow_high_temperature" => true})
    seed(c, @golden["seed"], body: %{temperature: 0.9})
    assert h(ask(c, @golden["seed"], body: %{temperature: 0.9}), "ket-cache-semantic") == "hit"
  end

  test "an alias without semantic settings, or with them disabled, never looks up", c do
    semantic(c, %{"enabled" => false})
    r = ask(c, @golden["seed"])
    assert h(r, "ket-cache-semantic") == nil
    refute_received {:ai, _, %{purpose: "semantic_cache"}}

    assert {:error, %{message: m}} =
             Aliases.set_targets(c.env, "chat", %{
               targets: [%{provider_id: c.oai, upstream_model: "gpt;echo=1"}],
               response_cache: %{semantic: %{enabled: true, threshold: 3}}
             })

    assert m =~ "threshold"
  end

  test "streamed answers are stored as SSE and replayed", c do
    stream = %{stream: true}
    r = ask(c, @golden["seed"], body: stream)
    assert h(r, "ket-cache-semantic") == "miss"
    stored()
    assert r.body =~ "capital of France"

    hit = ask(c, @golden["seed"] <> "!", body: stream)
    assert h(hit, "ket-cache-semantic") == "hit"
    assert hit.chat_calls == 0
    assert hit.body =~ "capital of France"
    assert hit.body =~ "[DONE]"

    # a non-streamed request is another partition
    assert h(ask(c, @golden["seed"]), "ket-cache-semantic") == "miss"
    stored()
  end

  # --- Ops --------------------------------------------------------------------------------------------------------

  test "stats count semantic results; purge deletes the stored rows", c do
    seed(c, @golden["seed"])
    ask(c, @golden["seed"])

    assert {:ok, s} = Ops.run("ai_cache.stats", c.actor, %{"env_id" => c.env})
    assert %{semantic_hits: 1, semantic_misses: 1, semantic_hit_rate: 0.5} = s

    assert {:ok, %{semantic_purged: true}} =
             Ops.run("ai_cache.purge", c.actor, %{"env_id" => c.env, "model" => "chat"})

    r = ask(c, @golden["seed"])
    assert h(r, "ket-cache-semantic") == "miss"
    assert r.chat_calls == 1
    stored()
  end
end
