Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIBudgetsTest do
  # Budgets, rate limits and virtual keys through the proxy (04 §10.2–§10.4) over a real listener against
  # bench/mock-provider, set up with the Ops: 402 budget_exceeded, downgrade routing, 429 with retry-after and
  # ratelimit-* headers, virtual key model allowlist, CORS origins, ket-user-token and bound users, the key's own
  # limits and linked budget, GET /ai/v1/models for a vk. Shares the key cache and the counters: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.AI.{Providers, Spend}
  alias Ket.AI.Budgets.Concurrency
  alias Ket.Fixtures.UserToken

  @actor %Actor{kind: :system, id: "system"}

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    if Process.whereis(Spend) == nil, do: start_supervised!(Spend)
    if Process.whereis(Concurrency) == nil, do: start_supervised!(Concurrency)
    :ok = Spend.reset()
    :ets.delete_all_objects(:ket_ai_limits)
    :ets.insert(:ket_ai_limits, {:nodes, 1})
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    test_pid = self()
    handler = "ai-budgets-test-#{System.unique_integer([:positive])}"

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
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, %{row: row}} =
      Providers.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "oai", api_type: :openai, base_url: up <> "/v1", api_key: "up"},
        "t"
      )

    for m <- ["gpt", "mini"],
        do: {:ok, _} = Providers.set_direct(env.id, row.id, m, true, :cancel)

    {:ok, sk, sk_row} = Ket.Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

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
    %{env: env.id, env_struct: env, port: port, sk: sk, sk_id: sk_row.id}
  end

  defp op(name, params) do
    assert {:ok, out} = Ops.run(name, @actor, params)
    out
  end

  defp vk(c, settings) do
    %{token: token, virtual_key: v} =
      op("ai_virtual_keys.create", Map.merge(%{"env_id" => c.env, "name" => "vk"}, settings))

    {token, v}
  end

  defp request(c, method, path, headers, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
    collect(conn, ref, %{status: nil, headers: [], body: ""})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    {acc, done} =
      Enum.reduce(responses, {acc, false}, fn
        {:status, ^ref, s}, {a, d} -> {%{a | status: s}, d}
        {:headers, ^ref, h}, {a, d} -> {%{a | headers: a.headers ++ h}, d}
        {:data, ^ref, b}, {a, d} -> {%{a | body: a.body <> b}, d}
        {:done, ^ref}, {a, _} -> {a, true}
        _, x -> x
      end)

    if done do
      Mint.HTTP.close(conn)
      acc
    else
      collect(conn, ref, acc)
    end
  end

  defp chat(c, key, model \\ "oai/gpt", headers \\ []) do
    r =
      request(
        c,
        "POST",
        "/ai/v1/chat/completions",
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> key} | headers],
        JSON.encode!(%{model: model, messages: [%{role: "user", content: "hi"}]})
      )

    # every answered request is counted before the next one
    if r.status in [200, 402, 429], do: assert_receive({:recorded, _}, 5_000)
    r
  end

  defp h(r, name), do: r.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))
  defp code(r), do: JSON.decode!(r.body)["error"]["code"]

  test "a budget blocks with 402, then a downgrade routes to the cheaper model", c do
    b =
      op("ai_budgets.create", %{
        "env_id" => c.env,
        "name" => "daily",
        "scope" => "env",
        "period" => "day",
        "limit_tokens" => 1
      })

    assert chat(c, c.sk).status == 200
    r = chat(c, c.sk)
    assert r.status == 402
    assert code(r) == "budget_exceeded"

    assert %{used_percent: p, exceeded: true, spent: %{requests: 2}} =
             op("ai_budgets.status", %{"env_id" => c.env, "id" => b.id})

    assert p >= 100

    op("ai_budgets.update", %{"env_id" => c.env, "id" => b.id, "action" => "downgrade:oai/mini"})
    r = chat(c, c.sk)
    assert r.status == 200
    assert h(r, "ket-route-reason") == "budget"
    assert h(r, "ket-upstream-model") == "mini"
    assert h(r, "ket-model") == "oai/mini"

    op("ai_budgets.delete", %{"env_id" => c.env, "id" => b.id})
    assert h(chat(c, c.sk), "ket-route-reason") == "direct"
  end

  test "a rate limit answers 429 with retry-after and ratelimit headers", c do
    op("ai_rate_limits.create", %{
      "env_id" => c.env,
      "name" => "env",
      "scope" => "env",
      "rpm" => 1
    })

    ok = chat(c, c.sk)
    assert ok.status == 200
    assert h(ok, "ratelimit-limit") == "1"
    assert h(ok, "ratelimit-remaining") == "0"

    r = chat(c, c.sk)
    assert r.status == 429
    assert code(r) == "rate_limited"
    assert String.to_integer(h(r, "retry-after")) in 1..60
    assert h(r, "ratelimit-remaining") == "0"
  end

  test "a virtual key may use only its models; raw access opens direct names", c do
    {key, v} = vk(c, %{"allowed_aliases" => ["oai/gpt"]})
    assert v.require_user_token == false

    assert chat(c, key).status == 200
    r = chat(c, key, "oai/mini")
    assert r.status == 403
    assert code(r) == "model_not_allowed"

    ids = fn ->
      r = request(c, "GET", "/ai/v1/models", [{"authorization", "Bearer " <> key}], nil)
      for m <- JSON.decode!(r.body)["data"], do: m["id"]
    end

    assert ids.() == ["oai/gpt"]

    op("ai_virtual_keys.update", %{"env_id" => c.env, "id" => v.id, "allow_raw_models" => true})
    assert chat(c, key, "oai/mini").status == 200
    assert ids.() == ["oai/gpt", "oai/mini"]

    assert %{revoked: true} = op("ai_virtual_keys.revoke", %{"env_id" => c.env, "id" => v.id})
    assert chat(c, key).status == 401
    assert %{virtual_keys: [%{id: id}]} = op("ai_virtual_keys.list", %{"env_id" => c.env})
    assert id == v.id
  end

  test "browser use: origins, CORS, the user token and a bound user", c do
    {key, v} =
      vk(c, %{"allowed_aliases" => ["oai/gpt"], "allowed_origins" => ["https://app.example.com"]})

    assert v.require_user_token
    origin = [{"origin", "https://app.example.com"}]
    token = [{"ket-user-token", UserToken.mint(c.env_struct, "alice")}]

    r = chat(c, key, "oai/gpt", [{"origin", "https://evil.example"} | token])
    assert r.status == 403

    r = chat(c, key, "oai/gpt", origin)
    assert r.status == 401

    r = chat(c, key, "oai/gpt", origin ++ token)
    assert r.status == 200
    assert h(r, "access-control-allow-origin") == "https://app.example.com"

    r = chat(c, key, "oai/gpt", origin ++ token ++ [{"ket-user-id", "bob"}])
    assert r.status == 403

    # a key without origins refuses browsers
    {plain, _} = vk(c, %{"allowed_aliases" => ["oai/gpt"]})
    assert chat(c, plain, "oai/gpt", origin).status == 403

    {bound, _} = vk(c, %{"allowed_aliases" => ["oai/gpt"], "bound_user_id" => "carol"})
    assert chat(c, bound).status == 200
    assert chat(c, bound, "oai/gpt", [{"ket-user-id", "dave"}]).status == 403
  end

  test "review D #82: a body user id does not refuse a token holder; update Ops clear nullable fields",
       c do
    {key, v} =
      vk(c, %{"allowed_aliases" => ["oai/gpt"], "allowed_origins" => ["https://app.example.com"]})

    body =
      JSON.encode!(%{
        model: "oai/gpt",
        user: "alice@example.com",
        messages: [%{role: "user", content: "hi"}]
      })

    r =
      request(
        c,
        "POST",
        "/ai/v1/chat/completions",
        [
          {"content-type", "application/json"},
          {"authorization", "Bearer " <> key},
          {"origin", "https://app.example.com"},
          {"ket-user-token", UserToken.mint(c.env_struct, "alice")}
        ],
        body
      )

    assert r.status == 200
    assert_receive {:recorded, _}, 5_000

    b =
      op("ai_budgets.create", %{
        "env_id" => c.env,
        "name" => "k",
        "scope" => "key",
        "scope_id" => c.sk_id,
        "period" => "day",
        "limit_tokens" => 10
      })

    op("ai_virtual_keys.update", %{
      "env_id" => c.env,
      "id" => v.id,
      "budget_id" => b.id,
      "bound_user_id" => "alice"
    })

    assert %{budget_id: nil, bound_user_id: nil} =
             op("ai_virtual_keys.update", %{
               "env_id" => c.env,
               "id" => v.id,
               "budget_id" => nil,
               "bound_user_id" => nil
             })

    # a budget moves from key scope to env by clearing scope_id
    assert %{scope: "env", scope_id: nil} =
             op("ai_budgets.update", %{
               "env_id" => c.env,
               "id" => b.id,
               "scope" => "env",
               "scope_id" => nil
             })

    # an omitted field is kept
    assert %{limit_tokens: 10} = op("ai_budgets.update", %{"env_id" => c.env, "id" => b.id})

    # a key made browser-capable by an update requires the user token
    {_, plain} = vk(c, %{"allowed_aliases" => ["oai/gpt"]})
    refute plain.require_user_token

    assert %{require_user_token: true} =
             op("ai_virtual_keys.update", %{
               "env_id" => c.env,
               "id" => plain.id,
               "allowed_origins" => ["https://app.example.com"]
             })
  end

  test "a key's own rate limits and linked budget", c do
    # a budget on the sk key's spend, linked to a vk: the vk is blocked once the sk used it up
    b =
      op("ai_budgets.create", %{
        "env_id" => c.env,
        "name" => "shared",
        "scope" => "key",
        "scope_id" => c.sk_id,
        "period" => "hour",
        "limit_tokens" => 1
      })

    {linked, _} = vk(c, %{"allowed_aliases" => ["oai/gpt"], "budget_id" => b.id})
    {free, _} = vk(c, %{"allowed_aliases" => ["oai/gpt"]})

    assert chat(c, linked).status == 200
    assert chat(c, c.sk).status == 200
    r = chat(c, linked)
    assert r.status == 402
    assert code(r) == "budget_exceeded"
    assert chat(c, free).status == 200

    {limited, _} = vk(c, %{"allowed_aliases" => ["oai/gpt"], "rate_limits" => %{"rpm" => 1}})
    r = chat(c, limited)
    assert r.status == 200
    assert h(r, "ratelimit-limit") == "1"
    assert chat(c, limited).status == 429
    assert chat(c, free).status == 200
  end
end
