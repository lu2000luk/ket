Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIAccountingTest do
  # 04 §25.4 (#165) end to end over a real listener, bench/mock-provider and a throwaway ClickHouse: usage.include
  # in bodies and streams, zero-completion insurance (cost 0 against spend, provider cost kept), the app dimension
  # (rows, live counters, the rollup), GET /ai/v1/models/{model}/endpoints and /ai/v1/generation against
  # OpenRouter's shapes (handwritten golden fixtures in bench/fixtures/ai), and the ai_endpoints.list /
  # ai_status.get Ops with breaker incidents. Shares the key cache, the AI snapshot, health and spend: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.AI.{Aliases, Catalog, Cost, Providers, Spend, Usage}
  alias Ket.AI.Observe.Writer
  alias Ket.AI.Router.Health
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias KetWeb.AI.AccountingFields

  @moduletag :tmp_dir
  @fixtures Path.expand("../../../bench/fixtures/ai", __DIR__)
  # micro-USD per million tokens: 1 USD in, 2 USD out, 0.1 USD cache reads
  @prices %{
    "name" => "Mock GPT",
    "context_window" => 128_000,
    "max_output" => 4_096,
    "price_input" => 1_000_000,
    "price_output" => 2_000_000,
    "price_cache_read" => 100_000,
    "capabilities" => ["tools", "json_schema", "vision"],
    "cache_mode" => "automatic"
  }

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx, tmp_dir: dir} do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], max_attempts: 1)
    Application.put_env(:ket, Ket.Storage, root: dir)
    {:ok, ch} = Ch.start_link(F.conn() ++ [database: fx.db])
    Application.put_env(:ket, Ket.AI.Spend, conn: ch)
    Application.put_env(:ket, Ket.AI.Endpoints, conn: ch)
    Catalog.invalidate()

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      Application.delete_env(:ket, Ket.AI.Spend)
      Application.delete_env(:ket, Ket.AI.Endpoints)
      Catalog.invalidate()

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    if Process.whereis(Spend) == nil, do: start_supervised!(Spend)
    :ok = Spend.reset()
    start_supervised!({Writer, conn: ch, read_conn: ch, flush_ms: 3_600_000})

    test_pid = self()
    handler = "ai-accounting-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ket, :ai, :observe, :recorded],
      fn _, m, meta, pid -> send(pid, {:recorded, m, meta}) end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    mock = start_supervised!({KetMock.Provider, notify: test_pid})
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
        %{
          slug: "oai",
          name: "Mock AI",
          api_type: :openai,
          base_url: up <> "/v1",
          api_key: "up",
          # costs use the provider's settings.prices (Ket.AI.Cost.prices/2)
          settings: %{
            "prices" => %{"*" => Map.take(@prices, ~w(price_input price_output price_cache_read))}
          }
        },
        "t"
      )

    for m <- ["gpt", "gpt;chunks=0", "gpt;status=500", "gpt;status=400", "gpt;no_usage=1"] do
      {:ok, _} = Catalog.override(prj.id, p.id, m, @prices)
      {:ok, _} = Providers.set_direct(env.id, p.id, m, true, :cancel)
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

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    %{
      ch: ch,
      env: env.id,
      prj: prj.id,
      provider: p.id,
      port: port,
      sk: key.(:sk),
      vk: key.(:vk),
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      o: [conn: ch]
    }
  end

  # --- HTTP ---------------------------------------------------------------------------------------------------------

  defp http(c, method, path, body, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    hs = [{"content-type", "application/json"} | headers]
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, hs, body && JSON.encode!(body))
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

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 10_000) do
      {:ok, d} -> recv_all(sock, acc <> d)
      {:error, :closed} -> acc
    end
  end

  defp h(resp, name), do: resp.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  # one chat request; waits until it is recorded and written. `{rid, response, cost_micros}`
  defp chat(c, model, opts \\ []) do
    body =
      Map.merge(
        %{model: "oai/" <> model, messages: [%{role: "user", content: "hi"}]},
        opts[:body] || %{}
      )

    auth = {"authorization", "Bearer " <> Keyword.get(opts, :key, c.sk)}
    r = http(c, "POST", "/ai/v1/chat/completions", body, [auth | Keyword.get(opts, :headers, [])])
    rid = h(r, "ket-request-id")
    assert_receive {:recorded, %{cost_micros: cost}, %{request_id: ^rid}}, 10_000
    :ok = Writer.flush()
    {rid, r, cost}
  end

  defp get_json(c, path, key \\ nil) do
    r = http(c, "GET", path, nil, [{"authorization", "Bearer " <> (key || c.sk)}])
    {r.status, JSON.decode!(r.body)}
  end

  defp row(c, rid),
    do: Ops.run("ai_requests.get", c.owner, %{"env_id" => c.env, "request_id" => rid}, c.o)

  # every key of `fixture` is in `ours` with the same JSON kind (null on either side passes); lists by first item
  defp shape(ours, fixture, path \\ "#")

  # null on either side first: a window without streamed requests has no latency quantiles (ttft 0 on a fast mock)
  defp shape(_ours, nil, _path), do: []
  defp shape(nil, _fixture, _path), do: []

  defp shape(ours, fixture, path) when is_map(fixture) and is_map(ours),
    do: Enum.flat_map(fixture, fn {k, v} -> shape_key(ours, k, v, path) end)

  defp shape(_ours, fixture, path) when is_map(fixture), do: ["#{path}: not an object"]

  defp shape(ours, [f | _], path) when is_list(ours),
    do: Enum.flat_map(ours, &shape(&1, f, path <> "/[]"))

  defp shape(ours, fixture, path),
    do:
      if(kind(ours) == kind(fixture),
        do: [],
        else: ["#{path}: #{kind(ours)} vs #{kind(fixture)}"]
      )

  defp shape_key(ours, k, v, path) do
    if Map.has_key?(ours, k),
      do: shape(ours[k], v, "#{path}/#{k}"),
      else: ["#{path}/#{k}: missing"]
  end

  defp kind(v) when is_number(v), do: :number
  defp kind(v) when is_binary(v), do: :string
  defp kind(v) when is_boolean(v), do: :boolean
  defp kind(v) when is_list(v), do: :list
  defp kind(_), do: :other

  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!() |> JSON.decode!()

  # --- tests --------------------------------------------------------------------------------------------------------

  test "usage.include: cost in the body, insurance on empty and failed completions, spend counts neither",
       c do
    {rid, r, cost} = chat(c, "gpt", body: %{usage: %{include: true}})

    assert r.status == 200
    assert_received {:mock_request, %{body: sent}}
    refute Map.has_key?(JSON.decode!(sent), "usage")

    u = JSON.decode!(r.body)["usage"]
    assert cost > 0 and u["cost"] == cost / 1_000_000
    assert u["completion_tokens"] == 5 and u["ket_insured"] == false, inspect(u)
    # input at 1 USD/M, output 5 tokens at 2 USD/M: 10 micro-USD
    assert u["cost_details"]["upstream_inference_completions_cost"] == 10 / 1_000_000
    assert {:ok, %{insured: false, cost_micros: ^cost, provider_cost_micros: ^cost}} = row(c, rid)

    # an empty completion: insured, cost 0, the provider cost kept
    {rid0, r0, 0} = chat(c, "gpt;chunks=0")
    assert JSON.decode!(r0.body)["usage"]["ket_insured"] == true
    assert JSON.decode!(r0.body)["usage"]["cost"] == 0.0
    assert {:ok, %{insured: true, cost_micros: 0, provider_cost_micros: pc}} = row(c, rid0)
    assert pc > 0

    # a provider error: insured too
    {rid5, r5, 0} = chat(c, "gpt;status=500")
    assert r5.status == 500
    assert {:ok, %{insured: true, cost_micros: 0, status: "upstream_error"}} = row(c, rid5)

    # spend: the insured requests count as requests with no tokens and no cost
    day = Spend.current(c.env, :env, nil).day
    assert day.requests == 3 and day.cost_micros == cost
    tokens = day.tokens

    # the ClickHouse side agrees (anti-entropy reads the rollups and the raw rows without insured tokens)
    :ok = Spend.tick(anti_entropy: true)

    assert Spend.current(c.env, :env, nil).day == %{
             requests: 3,
             tokens: tokens,
             cost_micros: cost
           }
  end

  test "streams end with the usage chunk before [DONE]; other formats get ket.usage", c do
    {_rid, r, cost} =
      chat(c, "gpt", body: %{stream: true, stream_options: %{include_usage: true}})

    events =
      r.body
      |> String.split("\n\n", trim: true)
      |> Enum.filter(&String.starts_with?(&1, "data: "))

    assert List.last(events) == "data: [DONE]"
    usage_chunk = events |> Enum.at(-2) |> String.replace_prefix("data: ", "") |> JSON.decode!()
    assert usage_chunk["choices"] == [] and usage_chunk["usage"]["cost"] == cost / 1_000_000
    assert usage_chunk["usage"]["completion_tokens"] == 5

    # the event shapes of the other formats
    charge = %{
      provider: 7,
      cost: 7,
      insured: false,
      breakdown: %{prompt: 2, completion: 5, cache_discount: 1}
    }

    u = %{input: 3, output: 4, cache_read: 2, cache_write_5m: 0, cache_write_1h: 0, reasoning: 1}

    an = IO.iodata_to_binary(AccountingFields.stream_event(:an_msg, "air_x", "m", u, charge))
    assert "event: ket.usage\ndata: " <> json = String.trim_trailing(an)

    assert %{"type" => "ket.usage", "usage" => %{"cost" => 7.0e-6, "cache_discount" => 1.0e-6}} =
             JSON.decode!(json)

    gm = IO.iodata_to_binary(AccountingFields.stream_event(:gm_gen, "air_x", "m", u, charge))

    assert %{"usageMetadata" => %{"promptTokenCount" => 5, "cost" => 7.0e-6}} =
             gm |> String.trim() |> String.replace_prefix("data: ", "") |> JSON.decode!()

    # splice: into the usage object, untouched without one or with a provider cost
    body = ~s({"id":"x","usage":{"prompt_tokens":3}})

    assert %{"usage" => %{"prompt_tokens" => 3, "cost" => 7.0e-6}} =
             JSON.decode!(AccountingFields.splice(:oa_chat, body, u, charge))

    assert %{"usage" => %{"cost" => 7.0e-6}} =
             JSON.decode!(AccountingFields.splice(:oa_chat, ~s({"usage":{}}), u, charge))

    assert AccountingFields.splice(:oa_chat, ~s({"usage":{"cost":1}}), u, charge) ==
             ~s({"usage":{"cost":1}})

    assert AccountingFields.splice(:oa_chat, ~s({"id":"x"}), u, charge) == ~s({"id":"x"})
  end

  test "the app dimension: ket-app, X-Title, the referer host; rows, counters and the rollup",
       c do
    {r1, _, _} = chat(c, "gpt", headers: [{"x-title", "My App"}])
    {r2, _, _} = chat(c, "gpt", headers: [{"http-referer", "https://Foo.Example.com/page?q=1"}])
    {r3, _, _} = chat(c, "gpt", headers: [{"ket-app", "cli"}, {"x-title", "ignored"}])
    {r4, _, _} = chat(c, "gpt")

    assert {:ok, %{app: "My App"}} = row(c, r1)
    assert {:ok, %{app: "foo.example.com"}} = row(c, r2)
    assert {:ok, %{app: "cli"}} = row(c, r3)
    assert {:ok, %{app: nil}} = row(c, r4)

    assert Spend.current(c.env, :app, "My App").day.requests == 1

    assert {:ok, %{scope: "app", windows: %{day: %{requests: 1}}}} =
             Ops.run("ai_spend.current", c.owner, %{"env_id" => c.env, "app" => "cli"}, c.o)

    assert {:ok, %{requests: [%{app: "My App"}]}} =
             Ops.run("ai_requests.list", c.owner, %{"env_id" => c.env, "app" => "My App"}, c.o)

    assert {:ok, %{rows: rows}} =
             Ops.run(
               "ai_spend.query",
               c.owner,
               %{"env_id" => c.env, "period" => "day", "group_by" => "app"},
               c.o
             )

    assert rows |> Enum.map(& &1.group) |> Enum.sort_by(&(&1 || "")) ==
             [nil, "My App", "cli", "foo.example.com"]

    # a restarted node rebuilds the app counters from ClickHouse
    :ok = Spend.reset(boot: System.os_time(:second) + 60)
    assert Spend.current(c.env, :app, "foo.example.com", wait: true).day.requests == 1
  end

  test "endpoints and generation match OpenRouter's shapes; vk keys see only their own generations",
       c do
    {rid, _, cost} = chat(c, "gpt")
    {_rid, _, _} = chat(c, "gpt", body: %{stream: true, stream_options: %{include_usage: true}})

    {200, ep} = get_json(c, "/ai/v1/models/oai/gpt/endpoints")
    assert shape(ep, fixture("openrouter_endpoints.json")) == []
    [e] = ep["data"]["endpoints"]

    assert e["tag"] == "oai" and e["provider_name"] == "Mock AI" and
             e["context_length"] == 128_000

    assert e["pricing"]["prompt"] == "0.000001" and e["pricing"]["completion"] == "0.000002"
    assert e["uptime_last_30m"] == 100.0 and e["status"] == 0
    assert "tools" in e["supported_parameters"] and "response_format" in e["supported_parameters"]
    assert e["supports_implicit_caching"] == true
    assert ep["data"]["architecture"]["input_modalities"] == ["text", "image"]
    assert %{"p50" => tps} = e["throughput_last_30m"]
    assert tps > 0
    assert e["ket"]["last_30d"]["requests"] == 2 and e["ket"]["provider_id"] == c.provider

    {status, _} = get_json(c, "/ai/v1/models/oai/nope/endpoints")
    assert status in 400..499

    {200, gen} = get_json(c, "/ai/v1/generation?id=" <> rid)
    assert shape(gen, fixture("openrouter_generation.json")) == []
    g = gen["data"]
    assert g["id"] == rid and g["total_cost"] == cost / 1_000_000 and g["tokens_completion"] == 5
    assert g["streamed"] == false and g["ket"]["attempts"] == 1 and g["ket"]["insured"] == false

    # a vk key reads its own generations only
    {404, _} = get_json(c, "/ai/v1/generation?id=" <> rid, c.vk)
    {400, _} = get_json(c, "/ai/v1/generation?id=nope")

    # the Op, with the 5-minute uptime buckets
    assert {:ok, %{"data" => %{"endpoints" => [oe]}}} =
             Ops.run(
               "ai_endpoints.list",
               c.owner,
               %{"env_id" => c.env, "model" => "oai/gpt", "buckets" => true},
               c.o
             )

    buckets = oe["ket"]["uptime_buckets"]
    assert buckets |> Enum.map(& &1["requests"]) |> Enum.sum() == 2
    assert Enum.all?(buckets, &(&1["errors"] == 0))
  end

  test "ai_status.get: breaker state, uptime and incidents", c do
    {_, _, _} = chat(c, "gpt")
    {_, _, _} = chat(c, "gpt;status=500")

    # a rejected key opens the breaker of that target for 5 minutes
    :ok = Health.record({c.env, c.provider, "gpt;status=500"}, :auth)

    assert {:ok, %{status: "degraded", providers: [p]}} =
             Ops.run("ai_status.get", c.owner, %{"env_id" => c.env}, c.o)

    assert p.slug == "oai" and p.status == "degraded"
    by = Map.new(p.targets, &{&1.upstream_model, &1})
    assert %{state: "closed", status: 0, uptime_last_30m: 100.0} = by["gpt"]
    assert %{state: "open", status: -3, uptime_last_30m: +0.0} = by["gpt;status=500"]
    assert [%{"kind" => "auth", "duration_ms" => 300_000}] = by["gpt;status=500"].incidents
    assert by["gpt;chunks=0"].requests_last_30d == 0
  end

  test "review fixes: a body without usage is estimated, provider 4xx is not downtime, invalid UTF-8 app dropped",
       c do
    # Mint refuses a non-UTF-8 header value, so this request goes over a raw socket
    body =
      JSON.encode!(%{model: "oai/gpt;no_usage=1", messages: [%{role: "user", content: "hi"}]})

    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", c.port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        sock,
        Enum.join(
          [
            "POST /ai/v1/chat/completions HTTP/1.1",
            "host: x",
            "connection: close",
            "authorization: Bearer #{c.sk}",
            "content-type: application/json",
            <<"x-title: ", 0xFF, 0xFE>>,
            "content-length: #{byte_size(body)}",
            "",
            body
          ],
          "\r\n"
        )
      )

    assert "HTTP/1.1 200" <> _ = recv_all(sock, "")
    assert_receive {:recorded, %{cost_micros: cost}, %{request_id: rid}}, 10_000
    :ok = Writer.flush()
    assert cost > 0
    assert {:ok, %{insured: false, app: nil, usage_estimated: true}} = row(c, rid)

    {_, r4, _} = chat(c, "gpt;status=400")
    assert r4.status == 400

    assert {:ok, %{"data" => %{"endpoints" => [e]}}} =
             Ops.run(
               "ai_endpoints.list",
               c.owner,
               %{"env_id" => c.env, "model" => "oai/gpt;status=400"},
               c.o
             )

    assert e["ket"]["last_30m"]["requests"] == 1 and e["ket"]["last_30m"]["errors"] == 0
    assert e["uptime_last_30m"] == 100.0
  end

  test "review fixes: vk endpoints are cached and hide Ket internals; apps are capped per env",
       c do
    {:ok, _} = Aliases.create(c.prj, %{slug: "smart"})

    {:ok, _} =
      Aliases.set_targets(c.env, "smart", %{
        targets: [%{provider_id: c.provider, upstream_model: "gpt"}]
      })

    {200, ep} = get_json(c, "/ai/v1/models/smart/endpoints", c.vk)
    [e] = ep["data"]["endpoints"]
    refute Map.has_key?(e, "ket")
    assert e["uptime_last_30m"] == nil

    {_, _, _} = chat(c, "gpt")
    # the vk view is cached; sk reads fresh
    {200, ep2} = get_json(c, "/ai/v1/models/smart/endpoints", c.vk)
    assert ep2 == ep
    {200, sk} = get_json(c, "/ai/v1/models/smart/endpoints")

    assert [%{"uptime_last_30m" => 100.0, "ket" => %{"last_30m" => %{"requests" => 1}}}] =
             sk["data"]["endpoints"]

    for i <- 1..200, do: assert(Spend.app(c.env, "a#{i}") == "a#{i}")
    assert Spend.app(c.env, "a201") == "other"
    assert Spend.app(c.env, "a7") == "a7"
    assert Spend.app(c.env, nil) == nil
  end

  test "review fixes: the probe that closes a breaker ends its incident with the real duration",
       c do
    key = {c.env, c.provider, "gpt"}
    :ok = Health.record(key, :auth)
    assert Health.state(key) == :open
    :ets.update_element(:ket_ai_health, key, {3, System.monotonic_time(:millisecond) - 1})
    assert Health.state(key) == :half_open
    :ok = Health.record(key, :ok)
    assert Health.state(key) == :closed
    assert [%{kind: "auth", duration_ms: d}] = Health.incidents(key)
    assert d < 300_000
  end

  test "Cost.charge: insurance rules" do
    prices = %{"price_input" => 1_000_000, "price_output" => 2_000_000}
    u = %{input: 1_000, output: 0, cache_read: 0, cache_write_5m: 0, reasoning: 0}
    assert %{cost: 0, provider: 1_000, insured: true} = Cost.charge(u, prices, :oa_chat, :ok)
    assert %{cost: 0, insured: true} = Cost.charge(nil, prices, :oa_chat, :upstream_error)
    assert %{cost: 1_000, insured: false} = Cost.charge(u, prices, :oa_chat, :client_aborted)
    assert %{cost: 1_002, insured: false} = Cost.charge(%{u | output: 1}, prices, :oa_chat, :ok)
    # embeddings and transcripts have no output by nature: never insured
    assert %{cost: 1_000, insured: false} = Cost.charge(u, prices, :oa_embed, :ok)

    assert %{prompt: 1_100, completion: 2, cache_discount: 900} =
             Cost.breakdown(
               %{u | output: 1, cache_read: 1_000},
               Map.put(prices, "price_cache_read", 100_000),
               :oa_chat
             )

    # Gemini thoughts are output: a thinking-only response is not an empty completion
    gm =
      Usage.normalize(:gm_gen, %{
        "promptTokenCount" => 10,
        "candidatesTokenCount" => 0,
        "thoughtsTokenCount" => 7
      })

    assert %{output: 0, reasoning: 7} = gm
    assert %{insured: false, cost: 24} = Cost.charge(gm, prices, :gm_gen, :ok)

    # the parts sum to the cost: one rounding, provider-reported cost split too
    odd = %{"price_input" => 1_500_000, "price_output" => 1_500_000}
    u1 = %{u | input: 1, output: 1}
    assert Cost.of(u1, odd, :oa_chat) == 3
    assert %{prompt: pr, completion: co} = Cost.breakdown(u1, odd, :oa_chat)
    assert pr + co == 3

    reported = Map.merge(u, %{input: 30, output: 10, upstream_cost_micros: 5_000})
    assert %{prompt: 3_000, completion: 2_000} = Cost.breakdown(reported, prices, :oa_chat)
    assert %{prompt: 3_750, completion: 1_250} = Cost.breakdown(reported, nil, :oa_chat)
  end
end
