Code.require_file("../../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.AI.RouterTest do
  # Smart routing (04 §7): routing rules (validation, order, KEX variables), target filter and order (§7.6, the
  # OpenRouter provider{} object), breakers (§7.8) and smartDecide (§7.5) against bench/mock-provider. Shares the AI
  # snapshot, health table and decision cache: not async.
  use Ket.RepoCase, async: false

  alias Ket.AI.{
    Aliases,
    Catalog,
    Decide,
    Formats,
    Hooks,
    Providers,
    Router,
    RoutingRules,
    Snapshot
  }

  alias Ket.AI.Router.Health
  alias Ket.Flags.Expr
  alias Ket.Tenancy

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])
    Catalog.invalidate()

    on_exit(fn ->
      Catalog.invalidate()

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    mock = start_supervised!({KetMock.Provider, notify: self()})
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

    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base, settings} <- [
            {"oai", :openai, up <> "/v1", %{"zdr" => true}},
            {"or", :openrouter, up <> "/api/v1", %{}},
            {"ant", :anthropic, up, %{}},
            {"gem", :google, up, %{}}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{slug: slug, api_type: type, base_url: base, settings: settings, api_key: "k"},
            "t"
          )

        {slug, row.id}
      end

    %{org: org, prj: prj, env: env.id, providers: providers}
  end

  defp alias!(c, slug, targets, def_attrs \\ %{}, map_attrs \\ %{}) do
    {:ok, _} = Aliases.create(c.prj.id, Map.put(def_attrs, :slug, slug))

    {:ok, _} =
      Aliases.set_targets(
        c.env,
        slug,
        Map.put(map_attrs, :targets, for({p, m, x} <- targets, do: target(c, p, m, x)))
      )
  end

  defp target(c, p, m, extra),
    do: Map.merge(%{provider_id: c.providers[p], upstream_model: m}, extra)

  defp needs(extra \\ %{}),
    do:
      Map.merge(
        %{tools: false, vision: false, json_schema: false, sampling: false, est_tokens: 10},
        extra
      )

  defp picks(c, model, prefs, needs \\ needs()) do
    snap = Snapshot.get(c.env)
    {:ok, ts} = Snapshot.resolve(snap, model, :sk)

    for t <- Router.select(snap, c.env, ts, prefs, needs),
        do: "#{t.provider.slug}/#{t.upstream_model}"
  end

  # --- KEX custom schema --------------------------------------------------------------------------------------------

  test "the KEX compiler takes a custom variable schema and flag()" do
    vars = RoutingRules.vars()

    assert {:ok, %{flags: ["beta"]}} =
             Expr.compile(~s|request.est_input_tokens > 100 && flag("beta") == true|,
               vars: vars,
               flag_fn: true
             )

    assert {:ok, _} = Expr.compile(~s|request.properties.tier == "free"|, vars: vars)
    assert {:ok, _} = Expr.compile(~s|spending.day.cost_micros > 5|, vars: vars)
    assert {:error, %{message: m}} = Expr.compile("request.nope > 1", vars: vars)
    assert m =~ "unknown variable"
    # without the option, flag() is not a function and request.model is not a variable
    assert {:error, _} = Expr.compile(~s|flag("beta")|)
    assert {:error, _} = Expr.compile(~s|request.model == "x"|)
    # a declared type is checked
    assert {:error, %{message: m}} = Expr.compile(~s|request.has_tools > 1|, vars: vars)
    assert m =~ "number"
  end

  # --- routing rules ------------------------------------------------------------------------------------------------

  test "routing rules: validation, positions, reorder, delete, compiled order", c do
    alias!(c, "smart", [{"oai", "gpt", %{}}])

    assert {:error, %{code: :invalid_input, details: %{field: "when", line: 1}}} =
             RoutingRules.create(c.env, %{
               name: "x",
               when: "request.model ==",
               then: %{route: "smart"}
             })

    assert {:error, %{details: %{field: "then"}}} =
             RoutingRules.create(c.env, %{name: "x", when: "true", then: %{route: "nope"}})

    assert {:error, %{details: %{field: "then"}}} =
             RoutingRules.create(c.env, %{name: "x", when: "true", then: %{deny: "teapot"}})

    assert {:error, %{details: %{field: "then"}}} =
             RoutingRules.create(c.env, %{
               name: "x",
               when: "true",
               then: %{deny: "forbidden", route: "smart"}
             })

    assert {:error, %{details: %{field: "then"}}} =
             RoutingRules.create(c.env, %{name: "x", when: "true", then: %{params: %{model: "m"}}})

    {:ok, a} = RoutingRules.create(c.env, %{name: "a", when: "true", then: %{route: "smart"}})
    {:ok, b} = RoutingRules.create(c.env, %{name: "b", when: "true", then: %{route: "ket.auto"}})

    {:ok, z} =
      RoutingRules.create(c.env, %{
        name: "z",
        when: "true",
        then: %{params: %{temperature: 0}},
        position: 0
      })

    assert {:ok, {[%{name: "z"}, %{name: "a"}, %{name: "b"}], nil}} =
             RoutingRules.list(c.env, limit: 10)

    {:ok, _} = RoutingRules.reorder(c.env, [b.id, a.id, z.id])
    assert {:error, %{code: :invalid_input}} = RoutingRules.reorder(c.env, [a.id])

    {:ok, _, %{enabled: [true, false]}} = RoutingRules.update(c.env, a.id, %{enabled: false})
    assert [%{name: "b"}, %{name: "z"}] = RoutingRules.compiled(c.env)

    {:ok, _} = RoutingRules.delete(c.env, b.id)

    assert {:ok, {[%{name: "a", position: 0}, %{name: "z", position: 1}], nil}} =
             RoutingRules.list(c.env, limit: 10)

    assert {:error, %{code: :not_found}} = RoutingRules.get(c.env, b.id)
    # the snapshot holds the compiled rules, flushed on every change
    assert [%{name: "z"}] = Snapshot.get(c.env).rules
  end

  test "rules match on request facts, user props, cohorts and flags; first match wins", c do
    {:ok, _} =
      RoutingRules.create(c.env, %{
        name: "pro",
        when: ~s|user.props.plan == "pro" && inCohort("vip")|,
        then: %{params: %{temperature: 0.1}}
      })

    {:ok, _} =
      RoutingRules.create(c.env, %{
        name: "big",
        when: "request.est_input_tokens > 1000 || flag(\"beta\") == true",
        then: %{deny: "rate_limited", message: "slow down"}
      })

    rules = RoutingRules.compiled(c.env)
    assert RoutingRules.flag_keys(rules) == ["beta"]

    ctx = fn props, cohorts, tokens, beta ->
      %{
        "request" => %{"est_input_tokens" => tokens},
        "user" => %{"props" => props, "cohorts" => cohorts},
        "flags" => %{"beta" => beta}
      }
    end

    assert %{name: "pro"} =
             RoutingRules.match(rules, ctx.(%{"plan" => "pro"}, ["vip"], 5000, true))

    assert %{name: "big"} = RoutingRules.match(rules, ctx.(%{"plan" => "pro"}, [], 5000, false))
    assert %{name: "big"} = RoutingRules.match(rules, ctx.(%{}, [], 5, true))
    assert RoutingRules.match(rules, ctx.(%{}, [], 5, false)) == nil
    assert RoutingRules.deny_atom("rate_limited") == :rate_limited
  end

  # --- target selection ---------------------------------------------------------------------------------------------

  test "provider{} preferences: only, ignore, order, allow_fallbacks, zdr, max_price, sort", c do
    {:ok, _} =
      Catalog.override(c.prj.id, c.providers["oai"], "gpt", %{
        "kind" => "chat",
        "price_input" => 5_000_000,
        "price_output" => 10_000_000
      })

    {:ok, _} =
      Catalog.override(c.prj.id, c.providers["or"], "m", %{
        "kind" => "chat",
        "price_input" => 1_000_000,
        "price_output" => 2_000_000
      })

    Snapshot.flush(:all, c.org.id)

    alias!(c, "smart", [{"oai", "gpt", %{weight: 1000}}, {"or", "m", %{weight: 0}}])

    # weight 0 is never the first pick
    assert picks(c, "smart", %{}) == ["oai/gpt", "or/m"]
    assert picks(c, "smart", %{"only" => ["or"]}) == ["or/m"]
    assert picks(c, "smart", %{"ignore" => [c.providers["oai"]]}) == ["or/m"]
    assert picks(c, "smart", %{"order" => ["or", "oai"]}) == ["or/m", "oai/gpt"]
    assert picks(c, "smart", %{"order" => ["or"], "allow_fallbacks" => false}) == ["or/m"]
    assert picks(c, "smart", %{"zdr" => true}) == ["oai/gpt"]
    assert picks(c, "smart", %{"data_collection" => "deny"}) == ["oai/gpt"]
    assert picks(c, "smart", %{"max_price" => %{"prompt" => 2}}) == ["or/m"]
    assert picks(c, "smart", %{"sort" => "price"}) == ["or/m", "oai/gpt"]
  end

  test "capabilities, context window and priority tiers filter and order targets", c do
    {:ok, _} =
      Catalog.override(c.prj.id, c.providers["oai"], "small", %{
        "kind" => "chat",
        "context_window" => 100,
        "capabilities" => ["tools"]
      })

    {:ok, _} =
      Catalog.override(c.prj.id, c.providers["or"], "big", %{
        "kind" => "chat",
        "context_window" => 100_000,
        "capabilities" => ["vision"]
      })

    Snapshot.flush(:all, c.org.id)

    alias!(c, "a", [{"or", "big", %{priority: 1}}, {"oai", "small", %{priority: 0}}])

    assert picks(c, "a", %{}) == ["oai/small", "or/big"]
    assert picks(c, "a", %{}, needs(%{est_tokens: 500})) == ["or/big"]
    assert picks(c, "a", %{}, needs(%{tools: true})) == ["oai/small"]
    assert picks(c, "a", %{}, needs(%{vision: true})) == ["or/big"]
    # require_parameters: sampling params need the sampling_params capability
    assert picks(c, "a", %{"require_parameters" => true}, needs(%{sampling: true})) == []
  end

  test "strategies weigh by cost and latency (§7.6)", c do
    {:ok, _} =
      Catalog.override(c.prj.id, c.providers["oai"], "dear", %{
        "kind" => "chat",
        "price_input" => 50_000_000,
        "price_output" => 0
      })

    {:ok, _} =
      Catalog.override(c.prj.id, c.providers["or"], "cheap", %{
        "kind" => "chat",
        "price_input" => 100_000,
        "price_output" => 0
      })

    Snapshot.flush(:all, c.org.id)

    alias!(c, "s", [{"oai", "dear", %{}}, {"or", "cheap", %{}}], %{}, %{strategy: "lowest_cost"})
    snap = Snapshot.get(c.env)
    {:ok, [dear, cheap]} = Snapshot.resolve(snap, "s", :sk)

    w = fn t ->
      key = Health.key(c.env, t)

      Router.weight(%{
        t: t,
        key: key,
        factor: 1.0,
        data: Catalog.entry(t.provider, t.upstream_model, snap.overrides).data
      })
    end

    # 500× the price: 250 000× less weight
    assert_in_delta w.(cheap) / w.(dear), 250_000, 1
  end

  # --- health -------------------------------------------------------------------------------------------------------

  test "breakers: five failures open, half-open admits one probe, success closes; 429 throttles",
       c do
    alias!(c, "h", [{"oai", "gpt", %{}}, {"or", "m", %{}}])
    {:ok, [t | _]} = Snapshot.resolve(Snapshot.get(c.env), "h", :sk)
    key = Health.key(c.env, t)

    for _ <- 1..4, do: Health.record(key, :error)
    assert Health.state(key) == :closed
    Health.record(key, :error)
    assert Health.state(key) == :open
    assert Health.factor(key) == 0.0
    refute Health.admit?(key)
    assert picks(c, "h", %{}) == ["or/m"]

    # the open time is over: half-open, one probe per 5 s
    :ets.update_element(:ket_ai_health, key, {3, System.monotonic_time(:millisecond) - 1})
    assert Health.state(key) == :half_open
    assert Health.factor(key) == 0.1
    assert Health.admit?(key)
    refute Health.admit?(key)
    Health.record(key, :ok, ttft_ms: 120)
    assert Health.state(key) == :closed
    assert Health.ttft_ms(key) == 120.0

    Health.record(key, :rate_limited, retry_ms: 60_000)
    assert Health.factor(key) == 0.0

    assert [%{throttled: true, state: :closed}] =
             Enum.filter(Health.list(c.env), &(&1.upstream_model == "gpt"))

    Health.record(key, :auth)
    assert Health.state(key) == :open
    Health.reset(key)
    assert Health.factor(key) == 1.0
  end

  # --- smartDecide --------------------------------------------------------------------------------------------------

  defp decider!(c, provider, model) do
    {:ok, _} =
      Catalog.override(c.prj.id, c.providers[provider], model, %{
        "kind" => "chat",
        "capabilities" => ["json_schema"]
      })

    {:ok, _} =
      Aliases.set_targets(c.env, "ket.decider", %{targets: [target(c, provider, model, %{})]})
  end

  test "smartDecide: structured output per apiType, cache, timeout, validation", c do
    alias!(c, "cheaper", [{"oai", "gpt", %{}}], %{usage_description: "cheap and fast"})
    alias!(c, "smart", [{"oai", "gpt", %{}}], %{usage_description: "strong reasoning"})

    decider!(c, "oai", "dec;choice=smart;confidence=0.8")
    args = %{"mode" => "pickModel", "input" => "prove this theorem"}

    assert {:ok, %{choice: "smart", confidence: 0.8, status: "ok"}} = Decide.run(c.env, args)
    assert_receive {:mock_request, %{path: "/v1/chat/completions", body: body}}
    sent = JSON.decode!(body)
    assert %{"response_format" => %{"json_schema" => %{"schema" => schema}}} = sent
    assert schema["properties"]["choice"]["enum"] == ["cheaper", "smart"]
    assert [%{"content" => system} | _] = sent["messages"]
    assert system =~ "- smart: strong reasoning"

    # the same input is answered from the cache, without a call
    assert {:ok, %{choice: "smart", status: "cached"}} =
             Decide.run(c.env, Map.put(args, "input", "  prove   this theorem "))

    refute_received {:mock_request, _}

    # Anthropic: a forced tool; boolean mode
    decider!(c, "ant", "dec;choice=false")

    assert {:ok, %{choice: false, status: "ok"}} =
             Decide.run(c.env, %{
               "mode" => "boolean",
               "question" => "is it spam?",
               "input" => "hi"
             })

    assert_receive {:mock_request, %{path: "/v1/messages", body: body}}
    assert %{"tool_choice" => %{"type" => "tool", "name" => "decide"}} = JSON.decode!(body)

    # Gemini: responseSchema; classify
    decider!(c, "gem", "dec;choice=bug")

    assert {:ok, %{choice: "bug"}} =
             Decide.run(c.env, %{
               "mode" => "classify",
               "labels" => ["bug", "billing"],
               "input" => "it crashes"
             })

    assert_receive {:mock_request, %{path: "/v1beta/models/" <> _}}

    # a choice outside the candidates is no decision; low confidence too
    decider!(c, "oai", "dec;choice=elsewhere")
    assert {:ok, %{choice: nil, status: "error"}} = Decide.run(c.env, Map.put(args, "input", "x"))
    decider!(c, "oai", "dec;choice=smart;confidence=0.2")

    assert {:ok, %{choice: nil, status: "low_confidence"}} =
             Decide.run(c.env, Map.merge(args, %{"input" => "y", "min_confidence" => 0.5}))

    # the decider sleeps past the deadline: no decision, bounded by timeout_ms
    decider!(c, "oai", "dec;ttft=2000")
    t0 = System.monotonic_time(:millisecond)

    assert {:ok, %{choice: nil, status: "timeout"}} =
             Decide.run(c.env, Map.merge(args, %{"input" => "z", "timeout_ms" => 150}))

    assert System.monotonic_time(:millisecond) - t0 < 1_000

    assert {:error, %{code: :invalid_input}} = Decide.run(c.env, %{"mode" => "guess"})
    assert {:error, %{code: :invalid_input}} = Decide.run(c.env, %{"mode" => "classify"})

    assert {:error, %{code: :invalid_input}} =
             Decide.run(c.env, %{"mode" => "pickModel", "candidates" => ["nope"]})
  end

  test "smartDecide with a decision-kind decider uses OpenRouter Decisions and its probabilities",
       c do
    alias!(c, "cheaper", [{"oai", "gpt", %{}}], %{usage_description: "cheap"})
    alias!(c, "smart", [{"oai", "gpt", %{}}], %{usage_description: "smart"})

    {:ok, _} =
      Catalog.override(
        c.prj.id,
        c.providers["or"],
        "typesafe/jev;choice=cheaper;confidence=0.7",
        %{"kind" => "decision"}
      )

    {:ok, _} =
      Aliases.set_targets(c.env, "ket.decider", %{
        targets: [target(c, "or", "typesafe/jev;choice=cheaper;confidence=0.7", %{})]
      })

    assert {:ok, %{choice: "cheaper", confidence: 0.7, status: "ok"}} =
             Decide.run(c.env, %{"mode" => "pickModel", "input" => "hello"})

    assert_receive {:mock_request, %{path: "/api/alpha/decisions", body: body}}

    assert %{
             "model" => "typesafe/jev;choice=cheaper;confidence=0.7",
             "questions" => %{
               "decision" => %{"type" => "choice", "criteria" => %{"cheaper" => "cheap"}}
             }
           } = JSON.decode!(body)
  end

  test "ai_decide.run and ai_routing_rules.* are Ops", c do
    actor = %Ket.Actor{kind: :system, id: "sys", org_id: c.org.id}
    alias!(c, "smart", [{"oai", "gpt", %{}}])

    assert {:ok, %{id: id, position: 0, then: %{"route" => "smart"}}} =
             Ket.Ops.run("ai_routing_rules.create", actor, %{
               "env_id" => c.env,
               "name" => "r",
               "when" => "request.messages_length > 10",
               "then" => %{"route" => "smart"}
             })

    assert {:ok, %{rules: [%{id: ^id}]}} =
             Ket.Ops.run("ai_routing_rules.list", actor, %{"env_id" => c.env})

    # no ket.decider mapping: the cheapest shipped catalog model with json_schema of these providers decides
    assert {:ok, %{choice: "a", status: "ok"}} =
             Ket.Ops.run("ai_decide.run", actor, %{
               "env_id" => c.env,
               "mode" => "classify",
               "labels" => ["a"],
               "input" => "x"
             })
  end

  # --- review D #76 regressions -------------------------------------------------------------------------------------

  defp plan(c, body) do
    {:ok, req} = Formats.parse(:oa_chat, JSON.encode!(body), [])

    Router.plan(Snapshot.get(c.env), %{
      env_id: c.env,
      rid: "req_test",
      req: req,
      headers: [],
      auth: %{kind: :vk, key_id: nil}
    })
  end

  test "plan: odd body shapes, rules route unknown names and direct models, context errors", c do
    alias!(c, "smart", [{"oai", "gpt", %{}}])
    {:ok, _} = Providers.set_direct(c.env, c.providers["or"], "direct-m", true, :cancel)

    {:ok, _} =
      Catalog.override(c.prj.id, c.providers["oai"], "tiny", %{
        "kind" => "chat",
        "context_window" => 50,
        "capabilities" => ["vision"]
      })

    Snapshot.flush(:all, c.org.id)
    alias!(c, "tiny", [{"oai", "tiny", %{}}])

    {:ok, _} =
      RoutingRules.create(c.env, %{
        name: "legacy",
        when: ~s|request.model == "gpt-4o"|,
        then: %{route: "smart"}
      })

    {:ok, _} =
      RoutingRules.create(c.env, %{
        name: "raw",
        when: ~s|request.model == "rawme"|,
        then: %{route: "or/direct-m"}
      })

    msgs = [%{"role" => "user", "content" => "hi"}]

    # strings where maps are expected no longer crash facts/user
    assert {:ok, %{model: "smart"}} =
             plan(c, %{
               "model" => "smart",
               "messages" => msgs,
               "reasoning" => "high",
               "metadata" => "x"
             })

    # a name that does not resolve is routed by a rule; without a matching rule it still fails
    assert {:ok, %{model: "smart", reason: "rule:" <> _}} =
             plan(c, %{"model" => "gpt-4o", "messages" => msgs})

    assert {:error, %{code: :unknown_model}} =
             plan(c, %{"model" => "nope", "messages" => msgs})

    # an admin-authored rule routes a vk caller to a direct model
    assert {:ok, %{targets: [%{upstream_model: "direct-m"}]}} =
             plan(c, %{"model" => "rawme", "messages" => msgs})

    # over the window: a context error, not no_healthy_target; inline images do not count. The auto middle-out of a
    # small window (04 §25.3) trims after routing, so the window is only checked without it
    long = [%{"role" => "user", "content" => String.duplicate("word ", 200)}]

    assert {:error, %{code: :context_length_exceeded}} =
             plan(c, %{"model" => "tiny", "messages" => long, "transforms" => []})

    assert {:ok, %{targets: [%{upstream_model: "tiny"}]}} =
             plan(c, %{"model" => "tiny", "messages" => long})

    img = [
      %{
        "role" => "user",
        "content" => [
          %{
            "type" => "image_url",
            "image_url" => %{"url" => "data:image/png;base64," <> String.duplicate("A", 2000)}
          }
        ]
      }
    ]

    assert {:ok, %{targets: [%{upstream_model: "tiny"}]}} =
             plan(c, %{"model" => "tiny", "messages" => img})
  end

  test "smartDecide: a cached answer still honours each call's min_confidence", c do
    alias!(c, "cheaper", [{"oai", "gpt", %{}}], %{usage_description: "cheap"})
    alias!(c, "smart", [{"oai", "gpt", %{}}], %{usage_description: "smart"})
    decider!(c, "oai", "dec;choice=cheaper;confidence=0.3")
    args = %{"mode" => "pickModel", "input" => "cache me"}

    assert {:ok, %{choice: "cheaper", status: "ok"}} = Decide.run(c.env, args)

    assert {:ok, %{choice: nil, status: "low_confidence"}} =
             Decide.run(c.env, Map.put(args, "min_confidence", 0.8))

    assert {:ok, %{choice: "cheaper", status: "cached"}} = Decide.run(c.env, args)
  end

  test "hook tags stringify any JSON value" do
    acc = %{params: %{}, tags: %{}, log_mode: nil, abort: nil, ignored: []}

    effects = [
      %{"t" => "ai.tag", "key" => "a", "value" => %{"x" => 1}},
      %{"t" => "ai.tag", "v" => %{"b" => [1], "c" => 2}}
    ]

    assert Hooks.apply_effects(effects, :oa_chat, acc).tags ==
             %{"a" => ~s({"x":1}), "b" => "[1]", "c" => "2"}
  end
end
