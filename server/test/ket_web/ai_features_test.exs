Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIFeaturesTest do
  # #83 through the real AI listener against bench/mock-provider: the exact-match response cache (04 §8.7, L1 and
  # the Valkey L2 on a fake RESP server), guardrails (§14), managed prompts on every chat ingress and the SDK prompt
  # endpoint (§15.1), and the playground Op (§15.2). Shares the AI snapshot and cache: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.AI.{Cache, Guardrails, Playground, Prompts, Providers}
  alias Ket.AI.Cache.Valkey
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeRedis

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    test_pid = self()
    handler = "ai-features-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward_event/4, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)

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
    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base} <- [
            {"oai", :openai, up <> "/v1"},
            {"or", :openrouter, up <> "/api/v1"},
            {"ant", :anthropic, up},
            {"gem", :google, up}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{slug: slug, api_type: type, base_url: base, api_key: "up-#{slug}"},
            "t"
          )

        {slug, row.id}
      end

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
      project: prj.id,
      org: org.id,
      port: port,
      providers: providers,
      sk: sk,
      actor: %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    }

    for {slug, model} <- [
          {"oai", "gpt"},
          {"oai", "gpt;chunks=2"},
          {"oai", "gpt;echo=1"},
          {"or", "m"},
          {"ant", "claude"},
          {"ant", "claude;echo=1"},
          {"gem", "gemini"},
          {"gem", "gemini;echo=1"}
        ],
        do: {:ok, _} = Providers.set_direct(env.id, providers[slug], model, true, :cancel)

    c
  end

  @doc false
  def forward_event(_event, measurements, meta, pid), do: send(pid, {:ai, measurements, meta})

  # --- HTTP client --------------------------------------------------------------------------------------------------

  defp request(c, method, path, headers, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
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

  defp post(c, path, body, headers \\ []),
    do:
      request(
        c,
        "POST",
        path,
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk} | headers],
        JSON.encode!(body)
      )

  defp chat(c, model, extra \\ %{}, headers \\ []),
    do:
      post(
        c,
        "/ai/v1/chat/completions",
        Map.merge(%{model: model, messages: [%{role: "user", content: "hi"}]}, extra),
        headers
      )

  defp h(resp, name), do: resp.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))
  defp json(resp), do: JSON.decode!(resp.body)
  defp content(resp), do: json(resp)["choices"] |> hd() |> get_in(["message", "content"])

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    r
  end

  defp no_upstream, do: refute_received({:mock_request, _})

  defp event do
    assert_receive {:ai, m, meta}, 10_000
    {m, meta}
  end

  @cache [{"ket-cache", "on"}]

  defp guard(c, attrs) do
    {:ok, g} =
      Guardrails.create(
        c.env,
        Map.merge(%{name: "g", stage: "pre", action: "block", config: %{}}, attrs)
      )

    g
  end

  # --- response cache -------------------------------------------------------------------------------------------------

  test "a non-streamed hit replays the stored body without an upstream call", c do
    r = chat(c, "oai/gpt", %{}, @cache)
    assert r.status == 200 and h(r, "ket-cache") == "miss"
    upstream()
    {_, meta} = event()
    assert meta.cache_status == :miss

    r2 = chat(c, "oai/gpt", %{user: "someone-else", temperature: nil}, @cache)
    # `user` is not in the key; an explicit null temperature is a different body
    assert h(r2, "ket-cache") == "miss"
    upstream()
    event()

    r3 = chat(c, "oai/gpt", %{user: "u-9"}, @cache)
    assert r3.status == 200 and h(r3, "ket-cache") == "hit"
    assert r3.body == r.body
    assert h(r3, "ket-attempts") == "0"
    no_upstream()
    {_, meta} = event()
    assert %{cache_status: :hit, attempts: 0, status: :ok} = meta
    assert meta.usage.input == 0 and meta.usage.output == 0
    assert meta.saved_usage.output == 5

    # another target (provider + upstream model in the key) misses
    r4 = chat(c, "oai/gpt;chunks=2", %{}, @cache)
    assert h(r4, "ket-cache") == "miss"
    upstream()
    event()

    # no header: no cache, no ket-cache header
    r5 = chat(c, "oai/gpt")
    assert h(r5, "ket-cache") == nil
    upstream()
    {_, meta} = event()
    assert meta.cache_status == :none
  end

  test "n > 1 bypasses, refresh rewrites, the TTL is honoured", c do
    r = chat(c, "oai/gpt", %{n: 2}, @cache)
    assert h(r, "ket-cache") == "bypass"
    assert h(r, "ket-warning") =~ "n > 1"
    upstream()
    event()

    chat(c, "oai/gpt", %{}, [{"ket-cache", "refresh"}])
    upstream()
    {_, meta} = event()
    assert meta.cache_status == :bypass

    r = chat(c, "oai/gpt", %{}, @cache)
    assert h(r, "ket-cache") == "hit"
    no_upstream()
    event()

    assert Cache.options("on;ttl=600") == %{
             read: true,
             write: true,
             ttl_ms: 600_000,
             semantic: true
           }

    assert Cache.options("on;semantic=off").semantic == false
    assert Cache.options("on;ttl=bogus").ttl_ms == 3_600_000
    assert Cache.options("on;ttl=99999999").ttl_ms == 7 * 86_400_000
    assert Cache.options("off") == :off
    assert Cache.options("bogus") == nil
    assert Cache.options(nil) == nil
  end

  test "a streamed hit replays the SSE bytes", c do
    r = chat(c, "or/m", %{stream: true}, @cache)
    assert r.status == 200 and h(r, "ket-cache") == "miss"
    upstream()
    {_, meta} = event()
    assert meta.usage.output == 5

    r2 = chat(c, "or/m", %{stream: true}, @cache)
    assert r2.status == 200 and h(r2, "ket-cache") == "hit"
    assert h(r2, "content-type") =~ "text/event-stream"

    # the miss ended with Ket's own usage chunk (sk callers, 04 §25.4); a hit costs nothing and has none
    ket_usage? = &(&1 =~ ~s("id":"air_))

    assert r2.body ==
             r.body |> String.split("\n\n") |> Enum.reject(ket_usage?) |> Enum.join("\n\n")

    refute r2.body =~ ~s("id":"air_)
    no_upstream()
    {_, meta} = event()
    assert %{cache_status: :hit, stream: true, status: :ok} = meta
    assert meta.saved_usage.output == 5 and meta.usage.output == 0

    # the non-streamed request is another key
    r3 = chat(c, "or/m", %{}, @cache)
    assert h(r3, "ket-cache") == "miss"
    upstream()
    event()
  end

  test "stats and purge Ops", c do
    chat(c, "oai/gpt", %{}, @cache)
    upstream()
    event()
    chat(c, "oai/gpt", %{}, @cache)
    event()
    chat(c, "oai/gpt;chunks=2", %{}, @cache)
    upstream()
    event()

    assert {:ok, s} = Ops.run("ai_cache.stats", c.actor, %{"env_id" => c.env})
    assert %{entries: 2, hits: 1, misses: 2, hit_rate: rate} = s
    assert_in_delta rate, 1 / 3, 0.001
    assert s.bytes > 0

    assert {:ok, %{purged: 1}} =
             Ops.run("ai_cache.purge", c.actor, %{"env_id" => c.env, "model" => "oai/gpt"})

    assert h(chat(c, "oai/gpt", %{}, @cache), "ket-cache") == "miss"
    upstream()
    event()
    assert h(chat(c, "oai/gpt;chunks=2", %{}, @cache), "ket-cache") == "hit"
    event()

    assert {:ok, %{purged: 2}} = Ops.run("ai_cache.purge", c.actor, %{"env_id" => c.env})
    assert {:ok, %{entries: 0}} = Ops.run("ai_cache.stats", c.actor, %{"env_id" => c.env})
  end

  test "the Valkey L2 serves a node whose L1 lost the entry, and purge clears it", c do
    redis = FakeRedis.start()
    on_exit(fn -> FakeRedis.stop(redis) end)

    start_supervised!(
      {Redix, host: "127.0.0.1", port: redis.port, name: Valkey, sync_connect: true}
    )

    key = Cache.key(c.env, "prv_x", "m", :oa_chat, :chat, false, %{"a" => 1})
    value = %{status: 200, content_type: "application/json", body: "{}", usage: nil}
    :ok = Cache.put(key, c.env, "x/m", value, 60_000)
    assert wait_for(fn -> Enum.any?(FakeRedis.commands(redis), &(hd(&1) == "SET")) end)

    assert Cache.purge_local(c.env, nil, nil) == 1
    assert Cache.get(key, c.env, "x/m") == value
    # back in L1
    assert Cache.stats(c.env).entries == 1

    # another model's purge leaves it; a key-prefix purge drops it everywhere
    assert Cache.purge(c.env, "y/m", nil) == 0
    assert Cache.purge(c.env, nil, binary_part(key, 0, 6)) == 2
    assert Cache.get(key, c.env, "x/m") == nil
  end

  defp wait_for(fun, n \\ 200) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> receive(after: (10 -> wait_for(fun, n - 1)))
    end
  end

  test "key canonicalization ignores key order and the per-user fields" do
    a =
      Cache.key("env_1", "prv_1", "m", :oa_chat, :chat, false, %{
        "x" => %{"b" => 1, "a" => 2},
        "user" => "u"
      })

    b =
      Cache.key("env_1", "prv_1", "m", :oa_chat, :chat, false, %{
        "x" => %{"a" => 2, "b" => 1},
        "metadata" => %{}
      })

    assert a == b

    refute a ==
             Cache.key("env_1", "prv_1", "m", :oa_chat, :chat, true, %{
               "x" => %{"a" => 2, "b" => 1}
             })

    refute a ==
             Cache.key("env_1", "prv_2", "m", :oa_chat, :chat, false, %{
               "x" => %{"a" => 2, "b" => 1}
             })
  end

  test "key keeps include_usage and the forwarded anthropic headers" do
    k = &Cache.key("env_1", "prv_1", "m", :oa_chat, :chat, true, &1, &2)
    base = k.(%{"stream_options" => %{"include_usage" => false}}, [])
    assert base == k.(%{}, [])
    refute base == k.(%{"stream_options" => %{"include_usage" => true}}, [])
    refute base == k.(%{}, [{"anthropic-beta", "x"}])

    refute Cache.key("env_1", "p", "m", :oa_chat, :chat, false, %{}) ==
             Cache.key("env_2", "p", "m", :oa_chat, :chat, false, %{})
  end

  # --- guardrails ---------------------------------------------------------------------------------------------------

  test "pre: block before the provider, only for the models it applies to", c do
    g = guard(c, %{check_kind: "pii", applies_to: %{"models" => ["oai/gpt"]}})

    r = chat(c, "oai/gpt", %{messages: [%{role: "user", content: "mail a@b.io"}]})
    assert r.status == 400
    assert %{"error" => %{"code" => "guardrail_blocked"}} = json(r)
    no_upstream()

    r = chat(c, "oai/gpt;chunks=2", %{messages: [%{role: "user", content: "mail a@b.io"}]})
    assert r.status == 200
    upstream()
    {_, meta} = event()
    assert meta.guardrail_flags == []
    assert g.position == 0
  end

  test "pre: redact sends placeholders upstream and puts the values back", c do
    guard(c, %{check_kind: "pii", action: "redact", config: %{"detectors" => ["email", "card"]}})

    flag =
      guard(c, %{check_kind: "regex_deny", action: "flag", config: %{"patterns" => ["refund"]}})

    text = "refund to a@b.io, card 4111 1111 1111 1111, cc a@b.io"
    r = chat(c, "oai/gpt;echo=1", %{messages: [%{role: "user", content: text}]})
    assert r.status == 200
    sent = JSON.decode!(upstream().body)
    assert hd(sent["messages"])["content"] == "refund to [EMAIL_1], card [CARD_1], cc [EMAIL_1]"
    assert content(r) == text
    {_, meta} = event()
    assert meta.guardrail_flags == [flag.id]

    # Anthropic ingress too
    r =
      post(c, "/ai/v1/messages", %{
        model: "ant/claude;echo=1",
        max_tokens: 5,
        messages: [%{role: "user", content: [%{type: "text", text: "me: z@y.dev"}]}]
      })

    assert r.status == 200
    assert upstream().body =~ "[EMAIL_1]"
    assert [%{"text" => "me: z@y.dev"}] = json(r)["content"]
    event()
  end

  test "pre: route sends the request to another model", c do
    guard(c, %{check_kind: "max_input_tokens", config: %{"max" => 1}, action: "route:or/m"})
    r = chat(c, "oai/gpt")
    assert r.status == 200
    assert h(r, "ket-route-reason") == "guardrail"
    assert h(r, "ket-provider") == c.providers["or"]
    assert h(r, "ket-model") == "or/m"
    assert upstream().path == "/api/v1/chat/completions"
    {_, meta} = event()
    assert meta.upstream_model == "m" and length(meta.guardrail_flags) == 1
  end

  test "post: json_schema blocks a non-streamed answer that does not match", c do
    guard(c, %{
      stage: "post",
      check_kind: "json_schema",
      config: %{"schema" => %{"type" => "object", "required" => ["ok"]}}
    })

    r = chat(c, "oai/gpt;echo=1", %{messages: [%{role: "user", content: "not json"}]})
    assert r.status == 400
    assert %{"error" => %{"code" => "guardrail_blocked"}} = json(r)
    upstream()
    {_, meta} = event()
    assert meta.status == :guardrail_blocked and meta.usage.output > 0

    r = chat(c, "oai/gpt;echo=1", %{messages: [%{role: "user", content: ~s({"ok": true})}]})
    assert r.status == 200 and content(r) == ~s({"ok": true})
    upstream()
    event()
  end

  test "post on streams: buffered holds and checks first, flag tags afterwards", c do
    g =
      guard(c, %{
        stage: "post",
        check_kind: "json_schema",
        config: %{"schema" => %{"type" => "object"}},
        stream_mode: "buffered"
      })

    r = chat(c, "oai/gpt;echo=1", %{stream: true, messages: [%{role: "user", content: "nope"}]})
    assert r.status == 400
    assert h(r, "content-type") =~ "application/json"
    upstream()
    {_, meta} = event()
    assert meta.status == :guardrail_blocked and meta.guardrail_flags == [g.id]

    r =
      chat(c, "oai/gpt;echo=1", %{stream: true, messages: [%{role: "user", content: ~s({"a":1})}]})

    assert r.status == 200 and h(r, "content-type") =~ "text/event-stream"
    assert r.body =~ "[DONE]"
    upstream()
    {_, meta} = event()
    assert meta.status == :ok and meta.guardrail_flags == []

    {:ok, _} = Guardrails.update(c.env, g.id, %{stream_mode: "flag"})
    r = chat(c, "oai/gpt;echo=1", %{stream: true, messages: [%{role: "user", content: "nope"}]})
    assert r.status == 200 and r.body =~ "nope"
    upstream()
    {_, meta} = event()
    assert meta.status == :ok and meta.guardrail_flags == [g.id]
  end

  # --- prompts ------------------------------------------------------------------------------------------------------

  defp prompt(c) do
    template = [
      %{"role" => "system", "content" => "Be brief."},
      %{"role" => "user", "content" => "Hello {{name}}"}
    ]

    schema = %{"type" => "object", "required" => ["name"]}

    {:ok, {_p, _v1, _}} =
      Prompts.create(
        c.project,
        %{
          slug: "greet",
          template: template,
          variables_schema: schema,
          model: "oai/gpt;echo=1",
          params: %{"temperature" => 0.3}
        },
        "t"
      )

    {:ok, _} =
      Prompts.create_version(
        c.project,
        "greet",
        %{
          template: template,
          variables_schema: schema,
          model: "ant/claude;echo=1",
          cache_breakpoints: [0]
        },
        "t"
      )

    {:ok, _} =
      Prompts.create_version(
        c.project,
        "greet",
        %{template: template, variables_schema: schema, model: "gem/gemini;echo=1"},
        "t"
      )

    for {label, n} <- [{"production", 1}, {"staging", 2}, {"gm", 3}],
        do: {:ok, _} = Prompts.set_label(c.env, c.project, "greet", label, n)
  end

  test "ket/prompt:<slug>@<label> renders on every chat ingress", c do
    prompt(c)

    r =
      chat(c, "ket/prompt:greet", %{
        ket_prompt_variables: %{name: "Ann"},
        messages: [],
        temperature: 0.9
      })

    assert r.status == 200
    assert content(r) == "Hello Ann"
    assert h(r, "ket-model") == "ket/prompt:greet"
    assert h(r, "ket-route-reason") == "prompt"
    sent = JSON.decode!(upstream().body)
    assert sent["model"] == "gpt;echo=1" and sent["temperature"] == 0.9
    assert Enum.map(sent["messages"], & &1["content"]) == ["Be brief.", "Hello Ann"]
    refute Map.has_key?(sent, "ket_prompt_variables")
    {_, meta} = event()
    assert "pmv_" <> _ = meta.prompt_version_id

    r =
      post(c, "/ai/v1/messages", %{
        model: "ket/prompt:greet@staging",
        ket_prompt_variables: %{name: "Bea"}
      })

    assert r.status == 200
    assert [%{"text" => "Hello Bea"}] = json(r)["content"]
    sent = JSON.decode!(upstream().body)

    assert [%{"text" => "Be brief.", "cache_control" => %{"type" => "ephemeral"}}] =
             sent["system"]

    assert sent["max_tokens"] == 1024
    event()

    raw = ~s({"ket_prompt_variables":{"name":"Bo"}})

    r =
      request(
        c,
        "POST",
        "/ai/v1beta/models/ket/prompt:greet@gm:generateContent",
        [{"x-goog-api-key", c.sk}, {"content-type", "application/json"}],
        raw
      )

    assert r.status == 200
    assert %{"candidates" => [%{"content" => %{"parts" => [%{"text" => "Hello Bo"}]}}]} = json(r)
    u = upstream()
    assert u.path == "/v1beta/models/gemini;echo=1:generateContent"
    assert %{"systemInstruction" => _, "contents" => [_]} = JSON.decode!(u.body)
    event()

    assert chat(c, "ket/prompt:greet@nope").status == 404
    r = chat(c, "ket/prompt:greet", %{ket_prompt_variables: %{}})
    assert r.status == 400 and json(r)["error"]["code"] == "invalid_input"
    no_upstream()
  end

  test "basic prompts: %{ket:prompts:} in system text per the templating mode (04 §15.1)", c do
    {:ok, _} = Prompts.create(c.project, %{slug: "tone", type: "basic", content: "Be kind."}, "t")
    {:ok, _} = Prompts.set_label(c.env, c.project, "tone", "production", 1)

    body = fn sys ->
      %{
        messages: [
          %{role: "system", content: sys},
          %{role: "user", content: "%{ket:prompts:tone}"}
        ]
      }
    end

    # off (default): sent as written
    r =
      post(
        c,
        "/ai/v1/chat/completions",
        Map.put(body.("S %{ket:prompts:tone}"), :model, "oai/gpt;echo=1")
      )

    assert r.status == 200
    sent = JSON.decode!(upstream().body)

    assert Enum.map(sent["messages"], & &1["content"]) == [
             "S %{ket:prompts:tone}",
             "%{ket:prompts:tone}"
           ]

    event()

    {:ok, _} =
      Ops.run("ai_prompts.set_templating", c.actor, %{"project_id" => c.project, "mode" => "on"})

    r =
      post(
        c,
        "/ai/v1/chat/completions",
        Map.put(body.("S %{ket:prompts:tone}"), :model, "oai/gpt;echo=1")
      )

    assert r.status == 200
    sent = JSON.decode!(upstream().body)
    assert Enum.map(sent["messages"], & &1["content"]) == ["S Be kind.", "%{ket:prompts:tone}"]
    {_, meta} = event()
    assert %{decision: "tone@v1"} = Enum.find(meta.route_trace, &(&1.stage == "prompts"))

    r =
      post(c, "/ai/v1/messages", %{
        model: "ant/claude;echo=1",
        max_tokens: 10,
        system: "%{ket:prompts:tone}",
        messages: [%{role: "user", content: "hi"}]
      })

    assert r.status == 200
    assert JSON.decode!(upstream().body)["system"] == "Be kind."
    event()

    r =
      post(
        c,
        "/ai/v1/chat/completions",
        Map.put(body.("%{ket:prompts:nope}"), :model, "oai/gpt;echo=1")
      )

    assert r.status == 400 and json(r)["error"]["code"] == "invalid_input"

    # ket-templating: off leaves this request's placeholders as written
    r =
      post(
        c,
        "/ai/v1/chat/completions",
        Map.put(body.("S %{ket:prompts:tone}"), :model, "oai/gpt;echo=1"),
        [{"ket-templating", "off"}]
      )

    assert r.status == 200
    assert hd(JSON.decode!(upstream().body)["messages"])["content"] == "S %{ket:prompts:tone}"
    event()

    # a basic prompt has no model
    r = chat(c, "ket/prompt:tone")
    assert r.status == 400 and json(r)["error"]["message"] =~ "basic prompt"

    {:ok, _} =
      Ops.run("ai_prompts.set_templating", c.actor, %{
        "project_id" => c.project,
        "env_id" => c.env,
        "mode" => "reject"
      })

    r =
      post(
        c,
        "/ai/v1/chat/completions",
        Map.put(body.("%{ket:prompts:tone}"), :model, "oai/gpt;echo=1")
      )

    assert r.status == 400
    no_upstream()

    auth = [{"authorization", "Bearer " <> c.sk}]

    assert %{"type" => "basic", "content" => "Be kind."} =
             json(request(c, "GET", "/ai/v1/prompts/tone", auth, ""))
  end

  test "GET /ai/v1/prompts/<slug> with ETag", c do
    prompt(c)
    auth = [{"authorization", "Bearer " <> c.sk}]

    r = request(c, "GET", "/ai/v1/prompts/greet", auth, "")
    assert r.status == 200

    assert %{
             "version" => 1,
             "label" => "production",
             "model" => "oai/gpt;echo=1",
             "template" => [_, _]
           } = json(r)

    etag = h(r, "etag")
    assert etag == ~s("#{json(r)["version_id"]}")

    assert request(c, "GET", "/ai/v1/prompts/greet", [{"if-none-match", etag} | auth], "").status ==
             304

    assert %{"version" => 2} =
             json(request(c, "GET", "/ai/v1/prompts/greet?label=staging", auth, ""))

    assert request(c, "GET", "/ai/v1/prompts/other", auth, "").status == 404
    assert request(c, "GET", "/ai/v1/prompts/greet", [], "").status == 401
  end

  # --- playground ---------------------------------------------------------------------------------------------------

  test "ai_playground.run compares models side by side", c do
    Phoenix.PubSub.subscribe(Ket.PubSub, Playground.topic(c.env, "run-0001"))
    me = self()
    handler = "ai-features-recorded-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ket, :ai, :observe, :recorded],
      fn _, _, meta, pid -> send(pid, {:recorded, meta}) end,
      me
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, %{run_id: "run-0001", results: [oa, an, gm, bad]}} =
             Ops.run("ai_playground.run", c.actor, %{
               "env_id" => c.env,
               "run_id" => "run-0001",
               "targets" => ["oai/gpt", "ant/claude", "gem/gemini;echo=1", "nope/x"],
               "messages" => [%{"role" => "user", "content" => "Say hi"}],
               "params" => %{"max_tokens" => 10}
             })

    assert %{ok: true, format: "oa_chat", text: "tok tok tok tok tok ", status: 200} = oa
    assert oa.usage.output == 5 and is_integer(oa.latency_ms)
    assert %{ok: true, format: "an_msg", finish_reason: "end_turn"} = an
    assert %{ok: true, format: "gm_gen", text: "Say hi"} = gm
    assert %{ok: false, error: %{code: "unknown_model"}} = bad

    for _ <- 1..4, do: assert_receive({:ai_playground, "run-0001", _}, 5_000)
    assert_receive {:ai_playground_done, "run-0001"}

    paths = for _ <- 1..3, do: upstream().path
    assert "/v1/chat/completions" in paths and "/v1/messages" in paths

    metas = for _ <- 1..4, do: elem(event(), 1)
    assert Enum.all?(metas, &(&1.origin == :ket_feature and &1.purpose == "playground"))
    # the proxy's usage shape (with upstream_cost_micros); no usage is estimated
    assert Enum.all?(metas, &(&1.usage == nil or Map.has_key?(&1.usage, :upstream_cost_micros)))
    assert Enum.all?(metas, &(&1.usage_estimated == (&1.usage == nil)))

    # every result's request_id is a row of the AI request log (the playground's "Open in request log" link)
    for r <- [oa, an, gm, bad] do
      rid = r.request_id
      assert "air_" <> _ = rid
      assert_receive {:recorded, %{request_id: ^rid, env_id: env_id, log_level: level}}
      assert env_id == c.env and level != :none
    end

    assert {:error, %{code: :invalid_input}} =
             Ops.run("ai_playground.run", c.actor, %{"env_id" => c.env, "targets" => ["oai/gpt"]})

    # run ids follow the stream's pattern
    assert {:error, %{code: :invalid_input}} =
             Ops.run("ai_playground.run", c.actor, %{
               "env_id" => c.env,
               "run_id" => "run:1",
               "targets" => ["oai/gpt"],
               "messages" => [%{"role" => "user", "content" => "Say hi"}]
             })
  end

  test "ai_playground.stream needs ai:write on the run's environment, and a run is followed only there",
       c do
    {:ok, other} =
      Tenancy.create_environment(%{project_id: c.project, slug: "stg", name: "S", kind: :staging})

    viewer = Repo.insert!(%Member{email: "v#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org, member_id: viewer.id, role: "viewer"})
    v = %Actor{kind: :member, id: viewer.id, org_id: c.org, request_id: "req-v"}

    assert {:error, %{code: :forbidden}} =
             Ops.run("ai_playground.stream", v, %{"env_id" => c.env, "run_id" => "run-0002"})

    # following the same id in another environment sees nothing of this run
    assert {:ok, _} =
             Ops.run(
               "ai_playground.stream",
               c.actor,
               %{"env_id" => other.id, "run_id" => "run-0002"},
               subscribe: true
             )

    assert {:ok, _} =
             Ops.run("ai_playground.run", c.actor, %{
               "env_id" => c.env,
               "run_id" => "run-0002",
               "targets" => ["oai/gpt"],
               "messages" => [%{"role" => "user", "content" => "Say hi"}]
             })

    refute_received {:ai_playground, "run-0002", _}
    refute_received {:ai_playground_done, "run-0002"}
  end

  test "ai_playground.run with stream true publishes each model's text as it arrives", c do
    Phoenix.PubSub.subscribe(Ket.PubSub, Playground.topic(c.env, "run-s0001"))

    assert {:ok, %{results: [oa, an, gm]}} =
             Ops.run("ai_playground.run", c.actor, %{
               "env_id" => c.env,
               "run_id" => "run-s0001",
               "stream" => true,
               "targets" => ["oai/gpt;chunks=2", "ant/claude", "gem/gemini"],
               "messages" => [%{"role" => "user", "content" => "Say hi"}],
               "params" => %{"max_tokens" => 10}
             })

    deltas = collect_deltas("run-s0001", %{})

    for {r, i} <- Enum.with_index([oa, an, gm]) do
      assert %{index: ^i, ok: true, status: 200} = r
      assert r.text != "" and r.text == IO.iodata_to_binary(Enum.reverse(deltas[i] || []))
      assert is_integer(r.ttft_ms) and is_integer(r.usage.output)
      assert "air_" <> _ = r.request_id
    end

    assert %{format: "oa_chat"} = oa
    assert %{format: "an_msg", finish_reason: "end_turn"} = an
    assert %{format: "gm_gen"} = gm

    metas = for _ <- 1..3, do: elem(event(), 1)
    assert Enum.all?(metas, & &1.stream)

    assert Enum.sort(Enum.map(metas, & &1.request_id)) ==
             Enum.sort(Enum.map([oa, an, gm], & &1.request_id))
  end

  test "ai_playground.stream follows a run over SSE", c do
    exp = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    {:ok, pat, _} =
      Keys.issue(%{kind: :pat, org_id: c.org, member_id: c.actor.id, name: "p", expires_at: exp})

    path = "/api/v1/environments/#{c.env}/ai/playground/runs/run-sse-1/stream"
    auth = {"authorization", "Bearer " <> pat}
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, _} =
      Mint.HTTP.request(conn, "GET", path, [{"accept", "text/event-stream"}, auth], nil)

    # the run starts once the stream is ready, so no event is missed
    {conn, body} = recv_until(conn, "event: ready", "")

    assert {:ok, %{results: [r]}} =
             Ops.run("ai_playground.run", c.actor, %{
               "env_id" => c.env,
               "run_id" => "run-sse-1",
               "stream" => true,
               "targets" => ["oai/gpt"],
               "messages" => [%{"role" => "user", "content" => "Say hi"}]
             })

    {conn, body} = recv_until(conn, "event: done", body)
    Mint.HTTP.close(conn)
    events = sse_events(body)
    assert hd(events)["event"] == "ready"
    texts = for %{"event" => "delta", "data" => d} <- events, do: d["text"]
    assert texts != [] and Enum.join(texts) == r.text

    assert [%{"index" => 0, "ok" => true}] =
             for(%{"event" => "result", "data" => d} <- events, do: d)

    assert List.last(events)["event"] == "done"

    # without accept: text/event-stream the route answers the run id as JSON
    assert %{status: 200, body: json} = request(c, "GET", path, [auth], nil)
    assert %{"run_id" => "run-sse-1"} = Jason.decode!(json)
  end

  defp collect_deltas(run, acc) do
    receive do
      {:ai_playground_delta, ^run, i, text} ->
        collect_deltas(run, Map.update(acc, i, [text], &[text | &1]))
    after
      0 -> acc
    end
  end

  defp recv_until(conn, marker, buf) do
    if String.contains?(buf, marker) do
      {conn, buf}
    else
      {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

      buf =
        Enum.reduce(responses, buf, fn
          {:data, _, d}, b -> b <> d
          _, b -> b
        end)

      recv_until(conn, marker, buf)
    end
  end

  defp sse_events(body) do
    body
    |> String.split("

",
      trim: true
    )
    |> Enum.flat_map(fn block ->
      lines = String.split(block, "
")

      case {Enum.find(lines, &String.starts_with?(&1, "event: ")),
            Enum.find(lines, &String.starts_with?(&1, "data: "))} do
        {"event: " <> e, "data: " <> d} -> [%{"event" => e, "data" => Jason.decode!(d)}]
        _ -> []
      end
    end)
  end
end
