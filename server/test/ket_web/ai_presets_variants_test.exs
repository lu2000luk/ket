Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIPresetsVariantsTest do
  # Model variants and request presets (04 §25.1, #162): each variant's target selection through Ket.AI.Router, and
  # presets through the proxy over a real listener against bench/mock-provider (request overrides, non-removable
  # guardrails, versions and env labels), plus the ai_presets.* Ops. Shares the key cache, the AI snapshot and the
  # health table: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Keys, Tenancy}
  alias Ket.AI.{Aliases, Catalog, Formats, Providers, RequestPresets, Router, Snapshot}
  alias Ket.AI.Router.Health

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])
    Catalog.invalidate()

    test_pid = self()
    handler = "ai-presets-test-#{System.unique_integer([:positive])}"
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
    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base} <- [
            {"oai", :openai, up <> "/v1"},
            {"or", :openrouter, up <> "/api/v1"}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{slug: slug, api_type: type, base_url: base, api_key: "k"},
            "t"
          )

        {slug, row.id}
      end

    for {p, model, data} <- [
          {"oai", "dear",
           %{
             "price_input" => 5_000_000,
             "price_output" => 10_000_000,
             "context_window" => 8000,
             "capabilities" => ["reasoning"],
             "effort_levels" => ["low", "high"]
           }},
          {"or", "cheap",
           %{"price_input" => 1_000_000, "price_output" => 2_000_000, "context_window" => 200_000}},
          {"oai", "free", %{"price_input" => 0, "price_output" => 0, "context_window" => 4000}}
        ] do
      {:ok, _} = Catalog.override(prj.id, providers[p], model, Map.put(data, "kind", "chat"))
    end

    {:ok, _} = Aliases.create(prj.id, %{slug: "m"})

    {:ok, _} =
      Aliases.set_targets(env.id, "m", %{
        targets: [
          %{provider_id: providers["oai"], upstream_model: "dear", weight: 1000},
          %{provider_id: providers["or"], upstream_model: "cheap", weight: 0},
          %{provider_id: providers["oai"], upstream_model: "free", weight: 0}
        ]
      })

    Snapshot.flush(:all, org.id)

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
    %{org: org, prj: prj, env: env.id, sk: sk, port: port, providers: providers}
  end

  @doc false
  def forward(_event, m, meta, pid), do: send(pid, {:ai, m, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp plan(c, model, extra \\ %{}, format \\ :oa_chat) do
    body =
      Map.merge(
        %{"model" => model, "messages" => [%{"role" => "user", "content" => "hi"}]},
        extra
      )

    {:ok, req} = Formats.parse(format, JSON.encode!(body), [])

    Router.plan(Snapshot.get(c.env), %{
      env_id: c.env,
      rid: "air_test",
      req: req,
      headers: [],
      auth: %{kind: :sk, key_id: nil}
    })
  end

  defp names(c, model, extra \\ %{}) do
    {:ok, p} = plan(c, model, extra)
    for t <- p.targets, do: "#{t.provider.slug}/#{t.upstream_model}"
  end

  defp request(c, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        "/ai/v1/chat/completions",
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk}],
        JSON.encode!(body)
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

  defp chat(c, model, extra \\ %{}),
    do: request(c, Map.merge(%{model: model, messages: [%{role: "user", content: "hi"}]}, extra))

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    Map.put(r, :json, JSON.decode!(r.body))
  end

  defp event do
    assert_receive {:ai, _m, meta}, 10_000
    meta
  end

  defp h(r, name), do: r.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  # --- variants -----------------------------------------------------------------------------------------------------

  test "each variant changes target selection (04 §25.1)", c do
    assert names(c, "m") == ["oai/dear", "or/cheap", "oai/free"]

    # :floor sorts by effective price, :free keeps price-0 targets, :extended puts larger windows first
    assert names(c, "m:floor") == ["oai/free", "or/cheap", "oai/dear"]
    assert names(c, "m:free") == ["oai/free"]
    assert names(c, "m:extended") == ["or/cheap", "oai/dear", "oai/free"]
    # variants compose: an explicit sort stays primary over :extended
    assert names(c, "m:extended:floor") == ["oai/free", "or/cheap", "oai/dear"]

    # :nitro sorts by throughput (TTFT until #165)
    {:ok, p} = plan(c, "m")
    cheap = Enum.find(p.targets, &(&1.upstream_model == "cheap"))
    Health.record(Health.key(c.env, cheap), :ok, ttft_ms: 5)
    assert hd(names(c, "m:nitro")) == "or/cheap"

    # :thinking keeps reasoning targets and turns reasoning on at the model's default effort
    {:ok, p} = plan(c, "m:thinking")
    assert [%{upstream_model: "dear", variant_params: %{"reasoning_effort" => "low"}}] = p.targets
    assert p.variant == "thinking"

    # :online adds the web plugin; variants compose and are recorded in order
    {:ok, p} = plan(c, "m:online:free")
    assert p.body["plugins"] == [%{"id" => "web"}]
    assert p.variant == "online:free"
    assert [%{upstream_model: "free"}] = p.targets
    assert p.model == "m"
    assert [%{stage: "preset", decision: "variant online:free"} | _] = p.trace

    {:ok, p} = plan(c, "m:nitro", %{"provider" => %{"sort" => "price"}})
    assert p.body["provider"] == %{"sort" => "throughput"}

    # unknown suffixes after a resolvable name; unknown base names stay unknown_model
    assert {:error, %{code: :invalid_model_variant, status: 400, details: %{variant: "bogus"}}} =
             plan(c, "m:bogus")

    assert {:error, %{code: :invalid_model_variant}} = plan(c, "m:bogus:nitro")
    # a suffix that is no variant word keeps the resolve error
    assert {:error, %{code: :unknown_model}} = plan(c, "m:8b")
    assert {:error, %{code: :unknown_model}} = plan(c, "nope:nitro")

    # a name that resolves as written keeps its colons (upstream names like llama3:free)
    {:ok, _} = Providers.set_direct(c.env, c.providers["oai"], "llama3:free", true, :cancel)
    {:ok, p} = plan(c, "oai/llama3:free")
    assert [%{upstream_model: "llama3:free"}] = p.targets
    assert p.variant == nil
  end

  test "variant thinking fields per format and provider", c do
    t = fn api -> %{provider: %{api_type: api}} end
    d = %{"effort_levels" => ["low", "medium", "high"]}

    assert Ket.AI.Variants.thinking(:oa_chat, t.(:openrouter), d, %{}) ==
             %{"reasoning" => %{"enabled" => true}}

    assert Ket.AI.Variants.thinking(:oa_chat, t.(:openai), d, %{}) ==
             %{"reasoning_effort" => "medium"}

    assert Ket.AI.Variants.thinking(:oa_resp, t.(:openai), nil, %{}) ==
             %{"reasoning" => %{"effort" => "medium"}}

    assert Ket.AI.Variants.thinking(:an_msg, t.(:anthropic), d, %{"max_tokens" => 4000}) ==
             %{"thinking" => %{"type" => "enabled", "budget_tokens" => 3999}}

    assert Ket.AI.Variants.thinking(:an_msg, t.(:anthropic), d, %{"max_tokens" => 1000}) == %{}
    assert Ket.AI.Variants.split(":nitro") == {"", ["nitro"]}
    assert Ket.AI.Variants.split("nitro") == {"nitro", []}
    assert Ket.AI.Variants.split("a:b:nitro:nitro") == {"a:b", ["nitro"]}

    # through the proxy: the reasoning field reaches the provider, the client's own value wins
    r = chat(c, "m:thinking")
    assert r.status == 200
    assert %{"model" => "dear", "reasoning_effort" => "low"} = upstream().json
    assert event().variant == "thinking"

    chat(c, "m:thinking", %{reasoning_effort: "high"})
    assert %{"reasoning_effort" => "high"} = upstream().json
  end

  # --- presets ------------------------------------------------------------------------------------------------------

  test "presets apply with request overrides and non-removable guardrails", c do
    {:ok, %{preset: p}} =
      RequestPresets.create(c.prj.id, %{
        name: "support",
        model: "m:floor",
        params: %{"temperature" => 0.2, "max_tokens" => 50},
        system: "be terse",
        provider: %{"ignore" => ["or"]},
        plugins: [%{"id" => "web"}],
        guardrails: ["pii"],
        log_level: "metadata"
      })

    r = chat(c, "@preset/support")
    assert r.status == 200
    assert h(r, "ket-model") == "m"
    up = upstream().json
    assert up["model"] == "free"
    assert up["temperature"] == 0.2
    assert [%{"role" => "system", "content" => "be terse"}, %{"role" => "user"}] = up["messages"]
    # Ket-only fields and OpenRouter-only fields never reach an openai provider
    for k <- ~w(preset guardrails provider plugins), do: refute(Map.has_key?(up, k))

    meta = event()
    assert meta.variant == "floor"
    assert {meta.preset_id, meta.preset_version} == {p.id, 1}
    assert meta.guardrails == ["pii"]
    assert meta.log_mode == "metadata"

    # preset next to a model: the request's model, params, system and provider prefs win; guardrails only grow
    r =
      chat(c, "m", %{
        preset: "support",
        temperature: 0.9,
        guardrails: [],
        messages: [%{role: "system", content: "mine"}, %{role: "user", content: "hi"}]
      })

    assert r.status == 200
    up = upstream().json
    assert {up["model"], up["temperature"], up["max_tokens"]} == {"dear", 0.9, 50}
    assert [%{"content" => "mine"}, _] = up["messages"]
    meta = event()
    assert meta.guardrails == ["pii"]
    assert meta.variant == nil

    chat(c, "m", %{preset: "support", guardrails: ["regex"]})
    upstream()
    assert event().guardrails == ["pii", "regex"]

    # the template's provider{} merges under the request's keys
    {:ok, plan} = plan(c, "@preset/support", %{"provider" => %{"only" => ["oai"]}})
    assert plan.body["provider"] == %{"ignore" => ["or"], "only" => ["oai"], "sort" => "price"}
    assert plan.preset == %{id: p.id, name: "support", version: 1, label: nil}

    # other formats: Anthropic system and Responses instructions
    {:ok, plan} =
      plan(c, "@preset/support", %{"max_tokens" => 10}, :an_msg)

    assert {plan.body["system"], plan.body["max_tokens"]} == {"be terse", 10}
    {:ok, plan} = plan(c, "@preset/support", %{}, :oa_resp)
    assert plan.body["instructions"] == "be terse"

    assert {:error, %{code: :unknown_model}} = plan(c, "@preset/missing")
    assert {:error, %{code: :invalid_input}} = plan(c, "m", %{"preset" => 5})
  end

  test "preset versions and env labels", c do
    {:ok, _} = RequestPresets.create(c.prj.id, %{name: "s", model: "m", system: "v1"})

    assert {:error, %{code: :invalid_input}} =
             RequestPresets.create(c.prj.id, %{name: "x", params: %{"stream" => true}})

    assert {:error, %{code: :invalid_input}} =
             RequestPresets.create(c.prj.id, %{name: "x", model: "@preset/s"})

    assert {:error, %{code: :invalid_input}} =
             RequestPresets.create(c.prj.id, %{name: "x", log_level: "loud"})

    assert {:error, %{code: :conflict}} = RequestPresets.create(c.prj.id, %{name: "s"})

    {:ok, %{version: %{version: 2}}, %{template: [_, _]}} =
      RequestPresets.update(c.prj.id, "s", %{system: "v2"})

    # an unchanged template keeps the version
    {:ok, %{version: %{version: 2}}, changes} =
      RequestPresets.update(c.prj.id, "s", %{system: "v2", description: "d"})

    refute Map.has_key?(changes, :template)

    {:ok, {_, nil}} = RequestPresets.set_label(c.env, "s", "production", 1)
    assert {:error, %{code: :not_found}} = RequestPresets.set_label(c.env, "s", "production", 9)
    assert {:error, %{code: :invalid_input}} = RequestPresets.set_label(c.env, "s", "9x", 1)

    sys = fn model ->
      {:ok, p} = plan(c, model)
      hd(p.body["messages"])["content"]
    end

    assert sys.("@preset/s") == "v2"
    assert sys.("@preset/s@production") == "v1"
    assert sys.("@preset/s@1") == "v1"
    assert sys.("m") == "hi"
    assert {:error, %{code: :unknown_model}} = plan(c, "@preset/s@staging")
    assert {:error, %{code: :unknown_model}} = plan(c, "@preset/s@7")

    # moving the label is the rollback and reaches the snapshot at once
    {:ok, {_, 1}} = RequestPresets.set_label(c.env, "s", "production", 2)
    assert sys.("@preset/s@production") == "v2"

    {:ok, _} = RequestPresets.delete_label(c.env, "s", "production")
    assert {:error, %{code: :unknown_model}} = plan(c, "@preset/s@production")

    {:ok, _} = RequestPresets.delete(c.prj.id, "s")
    assert {:error, %{code: :unknown_model}} = plan(c, "@preset/s")
    # the name is free again
    {:ok, _} = RequestPresets.create(c.prj.id, %{name: "s"})
  end

  test "preset pins, nested nulls, request guardrails and the preset system in the token estimate",
       c do
    {:ok, _} =
      RequestPresets.create(c.prj.id, %{
        name: "s",
        model: "m",
        system: String.duplicate("x", 4000),
        params: %{"response_format" => %{"type" => "json_schema", "strict" => nil}}
      })

    {:ok, _, _} = RequestPresets.update(c.prj.id, "s", %{system: "v2"})
    snap = Snapshot.get(c.env)

    pre = fn model, kind, extra ->
      body =
        Map.merge(
          %{"model" => model, "messages" => [%{"role" => "user", "content" => "hi"}]},
          extra
        )

      {:ok, req} = Formats.parse(:oa_chat, JSON.encode!(body), [])
      Router.prelude(snap, %{env_id: c.env, req: req, auth: %{kind: kind, key_id: nil}})
    end

    # only secret keys pin a version; out-of-range pins never reach the DB
    assert {:error, %{code: :unknown_model}} = pre.("@preset/s@1", :pk, %{})
    assert {:ok, %{req: %{body: b}}, %{preset: %{version: 2}}} = pre.("@preset/s", :pk, %{})

    assert {:ok, %{req: %{est_input_tokens: est}}, %{preset: %{version: 1}}} =
             pre.("@preset/s@1", :sk, %{})

    assert {:error, %{code: :unknown_model}} = pre.("@preset/s@99999999999", :sk, %{})
    assert {:error, %{code: :unknown_model}} = pre.("@preset/s@3", :sk, %{})

    # a nested JSON null in the template stays a JSON null upstream (not the string "nil")
    assert b["response_format"] == %{"type" => "json_schema", "strict" => :null}

    # the preset's system prompt counts toward the context estimate
    {:ok, plain} =
      Formats.parse(
        :oa_chat,
        JSON.encode!(%{"model" => "m", "messages" => [%{"role" => "user", "content" => "hi"}]}),
        []
      )

    assert est >= plain.est_input_tokens + 1000

    # request guardrails are bounded like a template's
    many = Enum.map(1..60, &"g#{&1}") ++ ["", String.duplicate("y", 200), 7]
    {:ok, _, %{guardrails: g}} = pre.("m", :sk, %{"guardrails" => many})
    assert length(g) == 50 and Enum.all?(g, &(byte_size(&1) in 1..128))
  end

  test "ai_presets.* are Ops", c do
    actor = %Ket.Actor{kind: :system, id: "sys", org_id: c.org.id}

    assert {:ok, %{id: id, version: 1, template: %{"model" => "m:nitro"}}} =
             Ket.Ops.run("ai_presets.create", actor, %{
               "project_id" => c.prj.id,
               "name" => "support",
               "model" => "m:nitro",
               "system" => "be terse",
               "guardrails" => ["pii"]
             })

    assert {:ok, %{presets: [%{id: ^id}], next: nil}} =
             Ket.Ops.run("ai_presets.list", actor, %{"project_id" => c.prj.id})

    assert {:ok, %{version: 2, template: t}} =
             Ket.Ops.run("ai_presets.update", actor, %{
               "project_id" => c.prj.id,
               "preset" => "support",
               "unset" => ["system"],
               "log_level" => "none"
             })

    assert t == %{"model" => "m:nitro", "guardrails" => ["pii"], "log_level" => "none"}

    assert {:ok, %{versions: [%{version: 2}, %{version: 1}]}} =
             Ket.Ops.run("ai_presets.versions", actor, %{
               "project_id" => c.prj.id,
               "preset" => id
             })

    assert {:ok, %{version: 1, template: %{"system" => "be terse"}}} =
             Ket.Ops.run("ai_presets.get", actor, %{
               "project_id" => c.prj.id,
               "preset" => "support",
               "version" => 1
             })

    assert {:ok, %{version: 1, previous_version: nil}} =
             Ket.Ops.run("ai_presets.set_label", actor, %{
               "env_id" => c.env,
               "preset" => "support",
               "label" => "production",
               "version" => 1
             })

    assert {:ok, %{model: "m", variant: "nitro", guardrails: ["pii", "x"], log_level: nil} = out} =
             Ket.Ops.run("ai_presets.render", actor, %{
               "env_id" => c.env,
               "body" => %{
                 "model" => "@preset/support@production",
                 "guardrails" => ["x"],
                 "messages" => [%{"role" => "user", "content" => "hi"}]
               }
             })

    assert out.preset.version == 1
    assert %{"role" => "system", "content" => "be terse"} = hd(out.body["messages"])

    assert {:ok, %{label: "production"}} =
             Ket.Ops.run("ai_presets.delete_label", actor, %{
               "env_id" => c.env,
               "preset" => "support",
               "label" => "production"
             })

    assert {:ok, %{name: "support"}} =
             Ket.Ops.run("ai_presets.delete", actor, %{
               "project_id" => c.prj.id,
               "preset" => "support"
             })
  end
end
