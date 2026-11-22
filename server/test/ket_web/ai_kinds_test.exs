Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIKindsTest do
  # Model kinds plumbing, embeddings and rerank (04 §24.1, §24.2, #140) over a real listener against
  # bench/mock-provider: the golden fixtures of bench/fixtures/ai/kinds (openai, openrouter and google embeddings,
  # openrouter and openai-type rerank), kind checks at request and target-set time, kind-aware target filtering,
  # request validation, unit usage and cost. Shares the key cache and the AI snapshot: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Keys, Tenancy}
  alias Ket.AI.{Aliases, Catalog, Providers, Usage}

  @fixtures Path.expand("../../../bench/fixtures/ai/kinds", __DIR__)
  @golden ~w(openai_embeddings openrouter_embeddings google_embeddings openrouter_rerank openai_rerank
    openai_rerank_unbilled)

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    test_pid = self()
    handler = "ai-kinds-test-#{System.unique_integer([:positive])}"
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
      for {slug, type, base, settings} <- [
            {"oai", :openai, up <> "/v1", %{}},
            {"oair", :openai, up <> "/v1", %{"supports_rerank" => true}},
            {"or", :openrouter, up <> "/api/v1", %{}},
            {"ant", :anthropic, up, %{}},
            {"gem", :google, up, %{}}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{
              slug: slug,
              api_type: type,
              base_url: base,
              settings: settings,
              api_key: "up-#{slug}"
            },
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

    %{env: env.id, prj: prj.id, target: target, port: port, up: up, providers: providers, sk: sk}
  end

  @doc false
  def forward_event(_event, measurements, meta, pid), do: send(pid, {:ai, measurements, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp request(c, path, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        path,
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk}],
        JSON.encode!(body)
      )

    collect(conn, ref, %{status: nil, body: ""})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    {acc, done} =
      Enum.reduce(responses, {acc, false}, fn
        {:status, ^ref, s}, {a, d} -> {%{a | status: s}, d}
        {:data, ^ref, b}, {a, d} -> {%{a | body: a.body <> b}, d}
        {:done, ^ref}, {a, _} -> {a, true}
        _, x -> x
      end)

    if done do
      Mint.HTTP.close(conn)
      Map.put(acc, :json, JSON.decode!(acc.body))
    else
      collect(conn, ref, acc)
    end
  end

  defp embed(c, model, extra \\ %{}),
    do: request(c, "/ai/v1/embeddings", Map.merge(%{"model" => model, "input" => "hi"}, extra))

  defp rerank(c, model, extra \\ %{}),
    do:
      request(
        c,
        "/ai/v1/rerank",
        Map.merge(%{"model" => model, "query" => "q", "documents" => ["a", "b", "c"]}, extra)
      )

  defp allow(c, slug, model),
    do: {:ok, _} = Providers.set_direct(c.env, c.providers[slug], model, true, :cancel)

  defp golden(name), do: @fixtures |> Path.join(name <> ".json") |> File.read!() |> JSON.decode!()

  # a provider `fx` answering with the fixture, its model allowed directly and declared in the catalog when asked
  defp fixture_provider(c, name, f) do
    p = f["provider"]

    {:ok, %{row: row}} =
      Providers.create(
        c.target,
        %{
          slug: "fx",
          api_type: String.to_existing_atom(p["api_type"]),
          base_url: c.up <> p["base_path"],
          settings: p["settings"],
          headers: %{"x-mock-fixture" => name},
          api_key: "up-fx"
        },
        "t"
      )

    if cat = f["catalog"], do: {:ok, _} = Catalog.override(c.prj, row.id, f["model"], cat)
    {:ok, _} = Providers.set_direct(c.env, row.id, f["model"], true, :cancel)
    row.id
  end

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    r
  end

  defp event do
    assert_receive {:ai, _m, meta}, 10_000
    meta
  end

  defp error_code(r), do: r.json["error"]["code"]

  # --- golden fixtures ----------------------------------------------------------------------------------------------

  for name <- @golden do
    test "golden fixture #{name}", c do
      name = unquote(name)
      f = golden(name)
      provider_id = fixture_provider(c, name, f)

      r = request(c, f["endpoint"], Map.put(f["client_request"], "model", "fx/" <> f["model"]))
      assert r.status == 200, r.body
      assert r.json == f["client_response"]

      u = upstream()
      assert u.path == f["upstream_request"]["path"]
      assert JSON.decode!(u.body) == f["upstream_request"]["body"]
      assert {"x-mock-fixture", name} in u.headers

      meta = event()
      kind = if f["endpoint"] =~ "embeddings", do: :embedding, else: :rerank

      assert %{status: :ok, model_kind: ^kind, provider_id: ^provider_id, stream: false} = meta
      assert meta.usage_estimated == f["usage_estimated"]
      assert meta.translated == (f["provider"]["api_type"] == "google")

      for {k, v} <- f["usage"],
          do: assert({k, Map.fetch!(meta.usage, String.to_existing_atom(k))} == {k, v})
    end
  end

  test "a translated Google error comes back in the OpenAI envelope with the upstream status",
       c do
    f = golden("google_embeddings_error")
    fixture_provider(c, "google_embeddings_error", f)

    r = embed(c, "fx/gemini-embedding-001")
    assert r.status == 400

    assert %{
             "error" => %{
               "code" => "upstream_error",
               "message" => "Request contains an invalid argument.",
               "ket_request_id" => "air_" <> _
             }
           } = r.json

    assert %{status: :upstream_error, http_status: 400, model_kind: :embedding} = event()
  end

  # --- kinds at request time ------------------------------------------------------------------------------------------

  test "the endpoint's kind must match the alias or the catalog row; unknown models are unchecked",
       c do
    # the shipped catalog lists openai/gpt-4o-mini as chat
    allow(c, "or", "openai/gpt-4o-mini")
    r = embed(c, "or/openai/gpt-4o-mini")
    assert r.status == 400
    assert %{"code" => "invalid_input", "message" => m} = r.json["error"]
    assert m =~ "chat model" and m =~ "embedding"

    # and the embedding model on the rerank endpoint
    allow(c, "or", "openai/text-embedding-3-small")
    r = rerank(c, "or/openai/text-embedding-3-small")
    assert r.status == 400
    assert r.json["error"]["message"] =~ "embedding model"

    # an alias of another kind
    {:ok, _} = Aliases.create(c.prj, %{slug: "rr", kind: "rerank"})

    {:ok, _} =
      Aliases.set_targets(c.env, "rr", %{
        targets: [%{provider_id: c.providers["or"], upstream_model: "cohere/rerank-v3.5"}]
      })

    r = embed(c, "rr")
    assert r.status == 400
    assert r.json["error"]["message"] =~ "rerank model"

    # a model the catalog does not know goes through on any endpoint its provider serves
    allow(c, "oai", "my-embedder")
    r = embed(c, "oai/my-embedder")
    assert r.status == 200
    assert %{path: "/v1/embeddings"} = upstream()
    assert %{model_kind: :embedding, usage_estimated: false} = event()
  end

  test "a provider that cannot serve the kind is refused (direct) and skipped (alias targets)",
       c do
    allow(c, "ant", "claude-x")
    r = embed(c, "ant/claude-x")
    assert r.status == 400
    assert error_code(r) == "unsupported_feature"
    assert r.json["error"]["message"] =~ "embedding"
    # refused in the attempt loop (#76), so the request is logged
    assert %{status: :error, error: :unsupported_feature, model_kind: :embedding} = event()

    allow(c, "gem", "rerank-x")
    r = rerank(c, "gem/rerank-x")
    assert r.status == 400
    assert error_code(r) == "unsupported_feature"
    assert %{status: :error, error: :unsupported_feature} = event()

    # oair serves rerank when the alias is set; after it stops, the next target serves the request
    {:ok, _} = Aliases.create(c.prj, %{slug: "rr", kind: "rerank"})

    {:ok, _} =
      Aliases.set_targets(c.env, "rr", %{
        targets: [
          %{provider_id: c.providers["oair"], upstream_model: "rerank-v3.5", priority: 0},
          # a lower tier, so the weighted pick (#76) always starts at oair
          %{provider_id: c.providers["or"], upstream_model: "cohere/rerank-v3.5", priority: 1}
        ]
      })

    assert rerank(c, "rr").status == 200
    assert %{path: "/v1/rerank"} = upstream()
    assert %{provider_id: pid, usage: %{search_units: 1}} = event()
    assert pid == c.providers["oair"]

    {:ok, _, _} = Providers.update(c.target, c.providers["oair"], %{settings: %{}}, "t")

    assert rerank(c, "rr").status == 200
    assert %{path: "/api/v1/rerank"} = upstream()
    assert event().provider_id == c.providers["or"]
  end

  test "Google embeddings refuse token arrays and base64 vectors", c do
    allow(c, "gem", "gemini-embedding-001")

    r = embed(c, "gem/gemini-embedding-001", %{"input" => [1, 2, 3]})
    assert r.status == 400
    assert error_code(r) == "unsupported_feature"
    assert r.json["error"]["message"] =~ "token-array"

    r = embed(c, "gem/gemini-embedding-001", %{"encoding_format" => "base64"})
    assert r.status == 400
    assert r.json["error"]["message"] =~ "base64"

    r = embed(c, "gem/gemini-embedding-001", %{"input" => List.duplicate("a", 101)})
    assert r.status == 400
    assert error_code(r) == "invalid_input"
    assert r.json["error"]["message"] =~ "at most 100"

    refute_received {:mock_request, _}
  end

  test "request validation in the OpenAI envelope", c do
    allow(c, "oai", "e")

    for body <- [
          %{"model" => "oai/e"},
          %{"model" => "oai/e", "input" => []},
          %{"model" => "oai/e", "input" => ["a", 1]},
          %{"model" => "oai/e", "input" => "a", "dimensions" => 0},
          %{"model" => "oai/e", "input" => "a", "encoding_format" => "hex"}
        ] do
      r = request(c, "/ai/v1/embeddings", body)
      assert r.status == 400, inspect(body)
      assert error_code(r) == "invalid_input"
    end

    for extra <- [
          %{"query" => ""},
          %{"documents" => []},
          %{"documents" => [1]},
          %{"documents" => [%{"title" => "x"}]},
          %{"top_n" => -1},
          %{"return_documents" => "yes"}
        ] do
      r = rerank(c, "oai/e", extra)
      assert r.status == 400, inspect(extra)
      assert error_code(r) == "invalid_input"
    end

    refute_received {:mock_request, _}
  end

  test "a flat token array is one input, not capped at the input count", c do
    allow(c, "oai", "e")
    assert embed(c, "oai/e", %{"input" => Enum.to_list(1..3000)}).status == 200
    assert %{path: "/v1/embeddings"} = upstream()

    r = embed(c, "oai/e", %{"input" => List.duplicate("a", 2049)})
    assert r.status == 400
    assert r.json["error"]["message"] =~ "at most 2048"
  end

  test "an answer lost after a 2xx (over the response cap) records estimated usage", c do
    Application.put_env(
      :ket,
      Ket.AI,
      Keyword.put(Application.get_env(:ket, Ket.AI), :max_response_bytes, 10)
    )

    allow(c, "oai", "e")
    r = embed(c, "oai/e", %{"input" => ["a", "b"]})
    assert r.status == 502
    assert error_code(r) == "upstream_error"

    assert %{status: :error, http_status: 502, usage_estimated: true, usage: %{input: input}} =
             event()

    assert input > 0
  end

  test "rerank honours the catalog's max_documents", c do
    allow(c, "or", "cohere/rerank-v3.5")

    {:ok, _} =
      Catalog.override(c.prj, c.providers["or"], "cohere/rerank-v3.5", %{"max_documents" => 2})

    r = rerank(c, "or/cohere/rerank-v3.5")
    assert r.status == 400
    assert r.json["error"]["message"] =~ "at most 2 documents"

    assert rerank(c, "or/cohere/rerank-v3.5", %{"documents" => ["a", "b"]}).status == 200
  end

  test "the mock's default embeddings and rerank answers flow through every serving apiType", c do
    for {slug, model} <- [{"oai", "e"}, {"or", "openai/text-embedding-3-small"}] do
      allow(c, slug, model)
      r = embed(c, "#{slug}/#{model}", %{"input" => ["a", "b"]})
      assert %{"object" => "list", "data" => [_, _]} = r.json
      assert %{path: "/" <> _} = upstream()
      assert %{usage_estimated: false, model_kind: :embedding} = event()
    end

    allow(c, "gem", "gemini-embedding-001")
    r = embed(c, "gem/gemini-embedding-001", %{"input" => ["a", "b"]})
    assert %{"data" => [%{"index" => 0, "embedding" => [_, _, _]}, %{"index" => 1}]} = r.json
    assert %{path: "/v1beta/models/gemini-embedding-001:batchEmbedContents"} = upstream()
    assert %{usage_estimated: true, translated: true, egress_format: :gm_embed} = event()
  end

  # --- target-set time --------------------------------------------------------------------------------------------

  test "unsupported (provider, kind) cells are rejected when targets are set", c do
    {:ok, _} = Aliases.create(c.prj, %{slug: "emb", kind: "embedding"})
    {:ok, _} = Aliases.create(c.prj, %{slug: "rr", kind: "rerank"})

    set = fn slug, p, m ->
      Aliases.set_targets(c.env, slug, %{
        targets: [%{provider_id: c.providers[p], upstream_model: m}]
      })
    end

    # anthropic serves no embeddings; google no rerank; an openai server only with supports_rerank
    assert {:error, %{message: m}} = set.("emb", "ant", "claude-x")
    assert m =~ "does not serve embedding"
    assert {:error, %{message: m}} = set.("rr", "gem", "rerank-x")
    assert m =~ "does not serve rerank"
    assert {:error, %{message: _}} = set.("rr", "oai", "rerank-v3.5")

    assert {:ok, _} = set.("emb", "gem", "gemini-embedding-001")
    assert {:ok, _} = set.("emb", "or", "openai/text-embedding-3-small")
    assert {:ok, _} = set.("emb", "oai", "text-embedding-3-small")
    assert {:ok, _} = set.("rr", "oair", "rerank-v3.5")
    assert {:ok, _} = set.("rr", "or", "cohere/rerank-v3.5")

    # the catalog's supports_rerank capability opens an openai server's model too
    {:ok, _} =
      Catalog.override(c.prj, c.providers["oai"], "rerank-v3.5", %{
        "kind" => "rerank",
        "capabilities" => ["supports_rerank"]
      })

    assert {:ok, _} = set.("rr", "oai", "rerank-v3.5")

    # the shipped catalog's kinds are enforced
    assert {:error, %{message: m}} = set.("rr", "or", "openai/text-embedding-3-small")
    assert m =~ "embedding"
  end

  # --- units ------------------------------------------------------------------------------------------------------

  test "usage normalization and cost cover the non-token units" do
    assert %{search_units: 2, input: 0, upstream_cost_micros: 1_500} =
             Usage.normalize(:rerank, %{"search_units" => 2, "cost" => 0.0015})

    assert %{search_units: 0, input: 38} = Usage.normalize(:rerank, %{"total_tokens" => 38})

    assert {%{"search_units" => 3}, nil} =
             Usage.extract(:rerank, ~s({"results":[],"meta":{"billed_units":{"search_units":3}}}))

    assert %{input: 5, output: 0, images_out: 0, video_seconds: 0} =
             Usage.normalize(:oa_embed, %{"prompt_tokens" => 5, "total_tokens" => 5})

    d = %{
      "price_input" => 20_000,
      "price_search_unit" => 2_000,
      "price_image" => 40_000,
      "price_video_second" => 100_000,
      "price_audio_second_in" => 100,
      "price_char_in" => 15,
      "unit_prices" => %{
        "image" => %{"1024x1024:high" => 170_000},
        "video_second" => %{"1080p" => 500_000}
      }
    }

    assert Catalog.cost(d, %{input: 1_000_000, search_units: 2}) == {24_000, false}
    assert Catalog.cost(d, %{images_out: 2}) == {80_000, false}
    assert Catalog.cost(d, %{images_out: 2}, "1024x1024:high") == {340_000, false}
    assert Catalog.cost(d, %{video_seconds: 4.0}, "1080p") == {2_000_000, false}
    assert Catalog.cost(d, %{video_seconds: 1.5}, "720p") == {150_000, false}
    assert Catalog.cost(d, %{audio_seconds_in: 12.5, input_chars: 10}) == {1_400, false}
    assert Catalog.cost(d, %{audio_seconds_out: 3}) == {0, true}
    assert Catalog.cost(d, %{search_units: 1, upstream_cost_micros: 7}) == {7, false}
  end
end
