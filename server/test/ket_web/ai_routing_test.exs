Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIRoutingTest do
  # Smart routing through the proxy (04 §7) over a real listener against bench/mock-provider: fallbacks across
  # targets and the OpenRouter models[] chain, provider{} preferences, routing rules, breakers, ket.auto, the
  # ket-route pin, and owner example 1 (03 §8: initialPickModel + smartDecide) as a deployed Elixir hook. Shares the
  # key cache, the AI snapshot, the health table and the hook registry: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Keys, Tenancy}
  alias Ket.AI.{Aliases, Catalog, Providers, RoutingRules}
  alias Ket.Scripts.{Dispatch, ElixirHooks}
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry

  @moduletag :tmp_dir

  defmodule Profiles do
    @moduledoc false
    @behaviour Ket.Shard.ProfileSource
    @impl true
    def profile_for_eval(_env_id, user_id) do
      case Map.fetch(Application.get_env(:ket, :ai_routing_profiles, %{}), user_id) do
        {:ok, p} -> {:ok, p}
        :error -> {:error, :none}
      end
    end
  end

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:ket, Ket.AI)
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))
    Catalog.invalidate()

    test_pid = self()
    handler = "ai-routing-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward/4, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)
      Catalog.invalidate()
      Application.delete_env(:ket, :ai_routing_profiles)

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
    %{org: org, prj: prj, env: env.id, sk: sk, port: port, providers: providers, target: target}
  end

  @doc false
  def forward(_event, m, meta, pid), do: send(pid, {:ai, m, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp request(c, body, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        "/ai/v1/chat/completions",
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk} | headers],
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

  defp chat(c, model, extra \\ %{}, headers \\ []),
    do:
      request(
        c,
        Map.merge(%{model: model, messages: [%{role: "user", content: "hi"}]}, extra),
        headers
      )

  defp h(r, name), do: r.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    Map.put(r, :json, JSON.decode!(r.body))
  end

  # the request's own event (smartDecide's decision calls emit theirs first)
  defp event do
    assert_receive {:ai, m, meta}, 10_000
    if meta[:purpose] == "decision", do: event(), else: {m, meta}
  end

  defp alias!(c, slug, targets, attrs \\ %{}, mapping \\ %{}) do
    {:ok, _} = Aliases.create(c.prj.id, Map.put(attrs, :slug, slug))
    map!(c, slug, targets, mapping)
  end

  defp map!(c, slug, targets, mapping \\ %{}) do
    targets =
      for {p, m, x} <- targets,
          do: Map.merge(%{provider_id: c.providers[p], upstream_model: m}, x)

    {:ok, _} = Aliases.set_targets(c.env, slug, Map.put(mapping, :targets, targets))
  end

  defp decider!(c, model) do
    {:ok, _} =
      Catalog.override(c.prj.id, c.providers["oai"], model, %{
        "kind" => "chat",
        "capabilities" => ["json_schema"]
      })

    map!(c, "ket.decider", [{"oai", model, %{}}])
  end

  defp allow(c, slug, model),
    do: {:ok, _} = Providers.set_direct(c.env, c.providers[slug], model, true, :cancel)

  # --- fallbacks ----------------------------------------------------------------------------------------------------

  test "a failing first tier falls back to the next target before the first byte", c do
    alias!(c, "smart", [{"oai", "bad;status=503", %{priority: 0}}, {"or", "m", %{priority: 1}}])

    r = chat(c, "smart")
    assert r.status == 200
    assert h(r, "ket-attempts") == "2"
    assert h(r, "ket-route-reason") == "fallback"
    assert h(r, "ket-provider") == c.providers["or"]
    assert upstream().path == "/v1/chat/completions"
    assert upstream().path == "/api/v1/chat/completions"

    {_, meta} = event()

    assert [%{status: 503, provider_id: p1}, %{status: 200, provider_id: p2}] = meta.attempt_log
    assert {p1, p2} == {c.providers["oai"], c.providers["or"]}
    assert meta.cache_reset_reason == "fallback"

    assert [
             %{stage: "resolve"},
             %{stage: "rules"},
             %{stage: "conversation"},
             %{stage: "hook"},
             %{stage: "targets"}
           ] = meta.route_trace

    # exhausted: the last upstream error is passed through
    alias!(c, "worse", [{"oai", "bad;status=503", %{}}, {"or", "m;status=502", %{priority: 1}}])
    r = chat(c, "worse")
    assert r.status == 502
    assert h(r, "ket-attempts") == "2"
  end

  test "the OpenRouter models[] field is a cross-model fallback chain, stripped from upstream bodies",
       c do
    allow(c, "oai", "bad;status=500")
    allow(c, "or", "m")

    r = chat(c, "oai/bad;status=500", %{models: ["oai/bad;status=500", "or/m", "nope/x"]})
    assert r.status == 200
    assert h(r, "ket-upstream-model") == "m"
    first = upstream()
    refute Map.has_key?(first.json, "models")
    assert upstream().json["model"] == "m"

    # provider{} preferences narrow the alias's targets and never reach an openai provider
    alias!(c, "two", [{"oai", "gpt", %{weight: 1000}}, {"or", "m", %{weight: 0}}])
    r = chat(c, "two", %{provider: %{only: ["or"]}})
    assert h(r, "ket-provider") == c.providers["or"]
    refute Map.has_key?(upstream().json, "provider")

    r = chat(c, "two", %{provider: %{order: ["oai"], allow_fallbacks: false}})
    assert h(r, "ket-provider") == c.providers["oai"]
    refute Map.has_key?(upstream().json, "provider")

    r = chat(c, "two", %{provider: %{only: ["missing"]}})
    assert r.status == 503
    assert %{"error" => %{"code" => "no_healthy_target"}} = JSON.decode!(r.body)
  end

  test "breakers: a target that keeps failing is skipped without an upstream call", c do
    alias!(c, "flaky", [{"oai", "down;status=503", %{}}], %{}, %{retry: %{max_attempts: 1}})

    for _ <- 1..5 do
      assert chat(c, "flaky").status == 503
      upstream()
    end

    r = chat(c, "flaky")
    assert r.status == 503
    assert %{"error" => %{"code" => "no_healthy_target"}} = JSON.decode!(r.body)
    refute_received {:mock_request, _}
  end

  test "ket-route pins one target for sk keys", c do
    r = chat(c, "whatever", %{}, [{"ket-route", "#{c.providers["or"]}/pinned"}])
    assert r.status == 200
    assert h(r, "ket-route-reason") == "debug"
    assert upstream().json["model"] == "pinned"

    r = chat(c, "whatever", %{}, [{"ket-route", "prv_nope"}])
    assert r.status == 400
  end

  # --- rules --------------------------------------------------------------------------------------------------------

  test "routing rules route, set params and deny (04 §7.2)", c do
    map!(c, "default", [{"oai", "gpt", %{}}])
    alias!(c, "long", [{"or", "m", %{}}])

    {:ok, _deny} =
      RoutingRules.create(c.env, %{
        name: "free tier",
        when: ~s|request.properties.tier == "free"|,
        then: %{deny: "rate_limited", message: "upgrade for more"}
      })

    {:ok, route} =
      RoutingRules.create(c.env, %{
        name: "long chats",
        when: "request.messages_length > 2",
        then: %{route: "long", params: %{temperature: 0.2}}
      })

    {:ok, _} =
      RoutingRules.create(c.env, %{
        name: "tools are cold",
        when: "request.has_tools",
        then: %{params: %{temperature: 0}}
      })

    many = for i <- 1..3, do: %{role: "user", content: "m#{i}"}
    r = request(c, %{messages: many}, [])
    assert r.status == 200
    assert h(r, "ket-model") == "long"
    assert h(r, "ket-route-reason") == "rule:" <> route.id
    assert %{"model" => "m", "temperature" => 0.2} = upstream().json

    r = chat(c, nil, %{tools: [%{type: "function", function: %{name: "f"}}]})
    assert h(r, "ket-model") == "default"
    assert %{"temperature" => 0} = upstream().json

    r = chat(c, nil, %{}, [{"ket-properties", ~s({"tier":"free"})}])
    assert r.status == 429

    assert %{"error" => %{"code" => "rate_limited", "message" => "upgrade for more"}} =
             JSON.decode!(r.body)

    refute_received {:mock_request, _}
  end

  # --- ket.auto -----------------------------------------------------------------------------------------------------

  test "ket.auto picks an alias with smartDecide; no decision falls back to default", c do
    map!(c, "default", [{"oai", "gpt", %{}}])
    alias!(c, "cheaper", [{"oai", "cheap", %{}}], %{usage_description: "cheap and fast"})
    alias!(c, "smart", [{"or", "m", %{}}], %{usage_description: "strong reasoning"})
    decider!(c, "dec;choice=smart")

    r = chat(c, "ket.auto", %{messages: [%{role: "user", content: "prove it"}]})
    assert r.status == 200
    assert h(r, "ket-model") == "smart"
    assert upstream().path == "/v1/chat/completions"
    assert upstream().json["model"] == "m"

    {_, meta} = event()

    assert Enum.any?(
             meta.route_trace,
             &(&1.stage == "resolve" and &1.decision =~ "ket.auto:smart")
           )

    decider!(c, "dec;choice=nowhere")
    r = chat(c, "ket.auto", %{messages: [%{role: "user", content: "something else"}]})
    assert h(r, "ket-model") == "default"
  end

  # --- owner example 1 ----------------------------------------------------------------------------------------------

  @owner_example_1 """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks, do: [{"ai.onRequest.initialPickModel", decide: true}]

    @impl true
    def capabilities, do: ["ai:read"]

    # 03 §8 example 1: newer users (created since the start of yesterday) get the smarter model; requests for the
    # default model are smart-decided; anything else keeps the requested model
    @impl true
    def handle("ai.onRequest.initialPickModel", ctx, api) do
      user = ctx["user"] || %{}
      created = time(get_in(user, ["props", "creation_date"])) || user["createdAt"]

      cond do
        is_integer(created) and created > today() - 86_400_000 ->
          {:ok, "getUserHookedIntoProduct__smarterModel", []}

        get_in(ctx, ["requestedModel", "alias"]) == "default" ->
          candidates = for m <- ctx["models"], is_binary(m["usageDescription"]), do: m["alias"]

          args = %{
            "mode" => "pickModel",
            "candidates" => candidates,
            "input" => get_in(ctx, ["request", "lastUserMessage"])
          }

          case API.call(api, "ai.smart_decide", args) do
            {:ok, data} -> {:ok, data[:choice] || data["choice"], []}
            _ -> {:ok, nil, []}
          end

        true ->
          {:ok, nil, []}
      end
    end

    defp time(s) when is_binary(s) do
      case DateTime.from_iso8601(s) do
        {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
        _ -> nil
      end
    end

    defp time(_), do: nil

    defp today do
      Date.utc_today() |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix(:millisecond)
    end
  end
  """

  defp eventually(fun, stop \\ System.monotonic_time(:millisecond) + 2_000) do
    cond do
      result = fun.() -> result
      System.monotonic_time(:millisecond) > stop -> flunk("condition not met in time")
      true -> Process.sleep(5) && eventually(fun, stop)
    end
  end

  defp profile!(c, app_id, created) do
    id = Ket.ID.derive_user(c.env, :app_user, app_id)
    props = %{"creation_date" => DateTime.to_iso8601(created)}

    Application.put_env(
      :ket,
      :ai_routing_profiles,
      Map.put(Application.get_env(:ket, :ai_routing_profiles, %{}), id, %{props: props})
    )

    # warm the shard's profile cache (the request waits at most 5 ms for it)
    Ket.Shard.user_profile(c.env, id, timeout: 5_000)
    eventually(fn -> match?({:ok, _}, Ket.Shard.user_profile(c.env, id, timeout: 5_000)) end)
  end

  test "owner example 1: newer users get the smarter model, default is smart-decided, a slow decider keeps it",
       c do
    previous_shard = Application.get_env(:ket, Ket.Shard)
    Application.put_env(:ket, Ket.Shard, profile_source: Profiles)

    on_exit(fn ->
      if previous_shard,
        do: Application.put_env(:ket, Ket.Shard, previous_shard),
        else: Application.delete_env(:ket, Ket.Shard)
    end)

    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})

    map!(c, "default", [{"oai", "gpt", %{}}])
    alias!(c, "cheaper", [{"oai", "cheap", %{}}], %{usage_description: "cheap and fast"})

    alias!(c, "getUserHookedIntoProduct__smarterModel", [{"oai", "smart", %{}}], %{
      usage_description: "strong reasoning"
    })

    decider!(c, "dec;choice=cheaper")

    {:ok, v} =
      ElixirHooks.create(
        c.target,
        %{slug: "smart-pick", files: %{"hooks.ex" => @owner_example_1}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(c.prj.id, v.id)
    {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_example1"})
    assert %{"ai.onRequest.initialPickModel" => [%{decide: true}]} = hooks

    :ok =
      Dispatch.install(c.env, %{version: 1, project_id: c.prj.id, org_id: c.org.id, hooks: hooks})

    now = DateTime.utc_now()
    profile!(c, "new-user", DateTime.add(now, -2, :hour))
    profile!(c, "old-user", DateTime.add(now, -3, :day))
    profile!(c, "old-user-2", DateTime.add(now, -3, :day))

    # created 2 h ago → the smarter model
    r = chat(c, "default", %{}, [{"ket-user-id", "new-user"}])
    assert r.status == 200
    assert h(r, "ket-model") == "getUserHookedIntoProduct__smarterModel"
    assert h(r, "ket-route-reason") == "hook"
    assert upstream().json["model"] == "smart"
    {_, meta} = event()
    assert meta.hook_status == "ok"

    # created 3 days ago, model default, the decider picks cheaper
    r = chat(c, "default", %{}, [{"ket-user-id", "old-user"}])
    assert h(r, "ket-model") == "cheaper"
    assert %{"response_format" => %{"type" => "json_schema"}} = upstream().json
    assert upstream().json["model"] == "cheap"
    {_, meta} = event()
    assert meta.hook_status == "ok"

    # another model than default: kept, no decision
    alias!(c, "other", [{"or", "m", %{}}])
    r = chat(c, "other", %{}, [{"ket-user-id", "old-user"}])
    assert h(r, "ket-model") == "other"
    assert upstream().json["model"] == "m"

    # the decider sleeps 2 s: smartDecide gives up inside the 400 ms hook deadline, the requested model stands and
    # the invocation is ok (not a timeout)
    decider!(c, "dec;ttft=2000")

    r =
      chat(c, "default", %{messages: [%{role: "user", content: "a new question"}]}, [
        {"ket-user-id", "old-user-2"}
      ])

    assert r.status == 200
    assert h(r, "ket-model") == "default"
    {_, meta} = event()
    assert meta.hook_status == "ok"
    assert %{us: us} = Enum.find(meta.route_trace, &(&1.stage == "hook"))
    assert us < 1_000_000
  end
end
