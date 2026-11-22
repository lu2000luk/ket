Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIImagesTest do
  # Image generation (04 §24.3, §24.8, #141) over a real listener against bench/mock-provider: the golden fixtures of
  # bench/fixtures/ai/kinds (openai and openrouter passthrough, openrouter through chat, google translated with
  # n = 2), kind checks, validation, media storage with `url` answers and `/ai/v1/outputs`, retention, per-image
  # cost. Shares the key cache and the AI snapshot: not async.
  use Ket.RepoCase, async: false

  alias Ket.AI.{Adapter, Aliases, Budgets, Catalog, Media, Providers, Snapshot}
  alias Ket.{Keys, Tenancy}

  @moduletag :tmp_dir
  @fixtures Path.expand("../../../bench/fixtures/ai/kinds", __DIR__)
  @golden ~w(openai_images openrouter_images openrouter_images_chat google_images)
  @png <<137, 80, 78, 71, 13, 10, 26, 10>>

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:ket, Ket.AI)
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    Application.put_env(:ket, Ket.Storage, root: dir)

    test_pid = self()
    handler = "ai-images-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward_event/4, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)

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
    # a vk key may use only the aliases its settings list (#82)
    {:ok, vk, _, _} =
      Budgets.create_virtual_key(env, org.id, %{name: "vk", allowed_aliases: ["img"]}, nil)

    {:ok, vk2, _} = Keys.issue(%{kind: :vk, org_id: org.id, env_id: env.id, name: "vk2"})
    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base, settings} <- [
            {"oai", :openai, up <> "/v1", %{}},
            {"or", :openrouter, up <> "/api/v1", %{}},
            {"orc", :openrouter, up <> "/api/v1", %{"image_route" => "chat"}},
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

    %{
      env: env,
      org: org.id,
      prj: prj.id,
      target: target,
      port: port,
      up: up,
      providers: providers,
      sk: sk,
      vk: vk,
      vk2: vk2
    }
  end

  @doc false
  def forward_event(_event, measurements, meta, pid), do: send(pid, {:ai, measurements, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp request(c, method, path, body, key) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        method,
        path,
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> key}],
        if(body, do: JSON.encode!(body))
      )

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

      json =
        case JSON.decode(acc.body) do
          {:ok, j} -> j
          _ -> nil
        end

      Map.put(acc, :json, json)
    else
      collect(conn, ref, acc)
    end
  end

  defp image(c, model, extra \\ %{}, key \\ nil),
    do:
      request(
        c,
        "POST",
        "/ai/v1/images/generations",
        Map.merge(%{"model" => model, "prompt" => "a fox"}, extra),
        key || c.sk
      )

  defp allow(c, slug, model),
    do: {:ok, _} = Providers.set_direct(c.env.id, c.providers[slug], model, true, :cancel)

  defp golden(name), do: @fixtures |> Path.join(name <> ".json") |> File.read!() |> JSON.decode!()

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

    {:ok, _} = Providers.set_direct(c.env.id, row.id, f["model"], true, :cancel)
    row.id
  end

  defp store_media(c, settings) do
    {:ok, _} = Tenancy.update_environment(c.env, %{settings: %{"ai" => settings}})
    Snapshot.flush(c.env.id, nil)
  end

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    r
  end

  defp event do
    assert_receive {:ai, _m, meta}, 10_000
    meta
  end

  defp header(r, name), do: for({^name, v} <- r.headers, do: v) |> List.first()

  # --- golden fixtures ----------------------------------------------------------------------------------------------

  for name <- @golden do
    test "golden fixture #{name}", c do
      name = unquote(name)
      f = golden(name)
      provider_id = fixture_provider(c, name, f)

      r =
        request(
          c,
          "POST",
          f["endpoint"],
          Map.put(f["client_request"], "model", "fx/" <> f["model"]),
          c.sk
        )

      assert r.status == 200, r.body

      # a translated answer is stamped with Ket's own `created`
      expected = KetWeb.AIGolden.strip(f["client_response"])
      json = KetWeb.AIGolden.strip(r.json)

      if Map.has_key?(expected, "created"),
        do: assert(json == expected),
        else: assert(Map.delete(json, "created") == expected and is_integer(json["created"]))

      for _ <- 1..(f["calls"] || 1) do
        u = upstream()
        assert u.path == f["upstream_request"]["path"]
        assert JSON.decode!(u.body) == f["upstream_request"]["body"]
      end

      refute_received {:mock_request, _}

      meta = event()
      assert %{status: :ok, model_kind: :image, provider_id: ^provider_id, stream: false} = meta
      assert meta.usage_estimated == f["usage_estimated"]
      assert meta.translated == (f["provider"]["api_type"] == "google" or name =~ "chat")
      assert meta.cost_variant == f["cost_variant"]
      assert meta.media_bytes_out == 8 * length(expected["data"])

      assert meta.outputs |> Enum.map(& &1.index) ==
               Enum.to_list(0..(length(expected["data"]) - 1))

      for {k, v} <- f["usage"],
          do: assert({k, Map.fetch!(meta.usage, String.to_existing_atom(k))} == {k, v})
    end
  end

  test "Google n is capped at 4 calls and a blocked answer is an upstream error", c do
    allow(c, "gem", "gemini-2.5-flash-image")
    # over the per-request call cap: refused up front, not a silent partial answer
    r = image(c, "gem/gemini-2.5-flash-image", %{"n" => 6})
    assert r.status == 400
    assert r.json["error"]["code"] == "invalid_input"
    assert r.json["error"]["message"] =~ "at most 4"
    refute_received {:mock_request, _}

    r = image(c, "gem/gemini-2.5-flash-image", %{"n" => 4})
    assert r.status == 200
    assert length(r.json["data"]) == 4
    assert header(r, "ket-warning") == nil
    for _ <- 1..4, do: upstream()
    refute_received {:mock_request, _}
    assert %{usage: %{images_out: 4, input: 16, output: 5160}} = event()

    f = golden("google_images_blocked")
    fixture_provider(c, "google_images_blocked", f)
    r = image(c, "fx/gemini-2.5-flash-image")
    assert r.status == 502
    assert r.json["error"]["code"] == "upstream_error"
    # the blocked call is billed upstream: its usage is recorded
    assert %{status: :error, model_kind: :image, usage: %{images_out: 0, input: i}} = event()
    assert i > 0
  end

  test "the mock's default answers flow through every serving apiType", c do
    for {slug, model, path} <- [
          {"oai", "gpt-image-1", "/v1/images/generations"},
          {"or", "google/gemini-2.5-flash-image", "/api/v1/images/generations"},
          {"orc", "google/gemini-2.5-flash-image", "/api/v1/chat/completions"},
          {"gem", "gemini-2.5-flash-image",
           "/v1beta/models/gemini-2.5-flash-image:generateContent"}
        ] do
      allow(c, slug, model)
      r = image(c, "#{slug}/#{model}")
      assert r.status == 200, r.body
      assert [%{"b64_json" => b64}] = r.json["data"]
      assert Base.decode64!(b64) == @png
      assert %{path: ^path} = upstream()
      assert %{model_kind: :image, usage: %{images_out: 1}} = event()
    end
  end

  # --- kinds and validation -----------------------------------------------------------------------------------------

  test "kind checks: a chat model and a provider without images are refused", c do
    allow(c, "or", "openai/gpt-4o-mini")
    r = image(c, "or/openai/gpt-4o-mini")
    assert r.status == 400
    assert r.json["error"]["message"] =~ "chat model"

    allow(c, "ant", "claude-x")
    r = image(c, "ant/claude-x")
    assert r.status == 400
    assert r.json["error"]["code"] == "unsupported_feature"

    {:ok, _} = Aliases.create(c.prj, %{slug: "img", kind: "image"})

    set = fn p, m ->
      Aliases.set_targets(c.env.id, "img", %{
        targets: [%{provider_id: c.providers[p], upstream_model: m}]
      })
    end

    assert {:error, %{message: m}} = set.("ant", "claude-x")
    assert m =~ "does not serve image"
    assert {:ok, _} = set.("gem", "gemini-2.5-flash-image")
    assert {:ok, _} = set.("orc", "google/gemini-2.5-flash-image")
    assert {:ok, _} = set.("oai", "gpt-image-1")

    assert image(c, "img").status == 200
    assert %{path: "/v1/images/generations"} = upstream()
    assert %{model_kind: :image} = event()
  end

  test "request validation", c do
    allow(c, "oai", "gpt-image-1")

    for {extra, code} <- [
          {%{"prompt" => ""}, "invalid_input"},
          {%{"prompt" => 3}, "invalid_input"},
          {%{"n" => 0}, "invalid_input"},
          {%{"n" => 11}, "invalid_input"},
          {%{"response_format" => "png"}, "invalid_input"},
          {%{"size" => 1024}, "invalid_input"},
          {%{"output_compression" => 101}, "invalid_input"},
          {%{"stream" => true}, "unsupported_feature"}
        ] do
      r = image(c, "oai/gpt-image-1", extra)
      assert r.status == 400, inspect(extra)
      assert r.json["error"]["code"] == code, inspect(extra)
    end

    refute_received {:mock_request, _}
  end

  test "an upstream error passes through in the OpenAI envelope", c do
    {:ok, _, _} =
      Providers.update(c.target, c.providers["gem"], %{headers: %{"x-mock-status" => "400"}}, "t")

    allow(c, "gem", "gemini-2.5-flash-image")
    r = image(c, "gem/gemini-2.5-flash-image", %{"n" => 2})
    assert r.status == 400
    assert %{"code" => "upstream_error", "ket_request_id" => "air_" <> _} = r.json["error"]
    upstream()
    refute_received {:mock_request, _}
  end

  # --- media storage ------------------------------------------------------------------------------------------------

  test "response_format url on a base64-only target needs media storage", c do
    allow(c, "gem", "gemini-2.5-flash-image")
    r = image(c, "gem/gemini-2.5-flash-image", %{"response_format" => "url"})
    assert r.status == 400
    assert r.json["error"]["code"] == "unsupported_feature"
    assert r.json["error"]["message"] =~ "ai_store_media"
    refute_received {:mock_request, _}

    # passthrough targets answer url themselves
    allow(c, "oai", "dall-e-3")
    r = image(c, "oai/dall-e-3", %{"response_format" => "url"})
    assert [%{"url" => "https://mock.invalid/img.png"}] = r.json["data"]
    assert %{usage: %{images_out: 1}, outputs: [%{bytes: 0}], usage_estimated: true} = event()
  end

  test "stored outputs: url answers, /ai/v1/outputs for sk and the creating vk only", c do
    store_media(c, %{"store_media" => true})
    allow(c, "gem", "gemini-2.5-flash-image")

    # a vk key uses aliases (no direct names before #82)
    {:ok, _} = Aliases.create(c.prj, %{slug: "img", kind: "image"})

    {:ok, _} =
      Aliases.set_targets(c.env.id, "img", %{
        targets: [%{provider_id: c.providers["gem"], upstream_model: "gemini-2.5-flash-image"}]
      })

    r = image(c, "img", %{"response_format" => "url", "n" => 2}, c.vk)
    assert r.status == 200, r.body
    rid = header(r, "ket-request-id")
    assert [%{"url" => u0, "revised_prompt" => "a mock image"}, %{"url" => u1}] = r.json["data"]
    refute Map.has_key?(hd(r.json["data"]), "b64_json")
    assert u0 =~ "/ai/v1/outputs/#{rid}/0" and u1 =~ "/ai/v1/outputs/#{rid}/1"

    meta = event()

    assert [%{index: 0, mime: "image/png", bytes: 8, ref: ref0}, %{index: 1, ref: _}] =
             meta.outputs

    assert ref0 =~ ~r"\A#{c.org}/#{c.prj}/#{c.env.id}/ai-media/\d{4}/\d{2}/#{rid}/0\.png\z"
    assert {:ok, @png} = Ket.Storage.get(ref0)

    for key <- [c.vk, c.sk] do
      o = request(c, "GET", "/ai/v1/outputs/#{rid}/1", nil, key)
      assert o.status == 200
      assert o.body == @png
      assert header(o, "content-type") =~ "image/png"
    end

    for {path, key} <- [
          {"/ai/v1/outputs/#{rid}/0", c.vk2},
          {"/ai/v1/outputs/#{rid}/7", c.sk},
          {"/ai/v1/outputs/#{rid}/x", c.sk},
          {"/ai/v1/outputs/air_nope/0", c.sk},
          {"/ai/v1/outputs/#{Ket.ID.generate("air")}/0", c.sk}
        ] do
      o = request(c, "GET", path, nil, key)
      assert o.status == 404, path
      assert o.json["error"]["code"] == "not_found"
    end

    # b64_json answers are stored too and keep their bytes
    r = image(c, "gem/gemini-2.5-flash-image")
    assert [%{"b64_json" => _}] = r.json["data"]
    assert %{outputs: [%{ref: ref}]} = event()
    assert {:ok, @png} = Ket.Storage.get(ref)
  end

  test "outputs over media_max_bytes are not stored", c do
    store_media(c, %{"store_media" => true, "media_max_bytes" => 4})
    allow(c, "gem", "gemini-2.5-flash-image")
    r = image(c, "gem/gemini-2.5-flash-image", %{"response_format" => "url"})
    # not stored: the base64 stays, and the client is told
    assert [%{"b64_json" => _}] = r.json["data"]
    assert header(r, "ket-warning") == "images: 1 not stored, answered as b64_json"
    assert %{outputs: [%{not_stored: "too_large", bytes: 8}]} = event()
  end

  test "retention removes outputs past media_retention_days", c do
    store_media(c, %{"store_media" => true, "media_retention_days" => 2})
    allow(c, "oai", "gpt-image-1")
    image(c, "oai/gpt-image-1")
    assert %{outputs: [%{ref: ref}]} = event()

    now = System.os_time(:millisecond)
    assert {:ok, 0} = Media.prune(now: now + 86_400_000)
    assert {:ok, _} = Ket.Storage.get(ref)
    # the output and its manifest
    assert {:ok, 2} = Media.prune(now: now + 3 * 86_400_000)
    assert {:error, _} = Ket.Storage.get(ref)
  end

  # --- units and helpers ----------------------------------------------------------------------------------------------

  test "per-image cost, token-billed image models and aspect ratios" do
    # the shipped dall-e-3 row: per-image prices by size and quality
    shipped = Path.expand("../../priv/ai/catalog.json", __DIR__) |> File.read!() |> JSON.decode!()
    dalle = shipped["sources"]["openai"]["dall-e-3"]
    assert Catalog.cost(dalle, %{images_out: 2}, "1792x1024:hd") == {240_000, false}
    assert Catalog.cost(dalle, %{images_out: 1}, "512x512") == {40_000, false}
    # an omitted part takes the cheapest variant holding the given ones, not the flat tier
    assert Catalog.cost(dalle, %{images_out: 1}, "1792x1024") == {80_000, false}
    assert Catalog.cost(dalle, %{images_out: 1}, "hd") == {80_000, false}
    assert Catalog.cost(dalle, %{images_out: 1}, "1024x1024") == {40_000, false}

    gpt = %{"price_input" => 5_000_000, "price_output" => 40_000_000}
    assert Catalog.cost(gpt, %{input: 10, output: 4160, images_out: 1}) == {166_450, false}
    assert Catalog.cost(gpt, %{images_out: 1}) == {0, true}

    assert Adapter.aspect_ratio("1024x1024") == "1:1"
    assert Adapter.aspect_ratio("1792x1024") == "16:9"
    assert Adapter.aspect_ratio("1024x1536") == "2:3"
    assert Adapter.aspect_ratio("2520x1080") == "21:9"
    assert Adapter.aspect_ratio("auto") == nil
    assert Adapter.aspect_ratio("0x10") == nil
    assert Adapter.aspect_ratio(nil) == nil

    assert Adapter.calls(:gm_image, %{"n" => 3}) == 3
    assert Adapter.calls(:gm_image, %{"n" => 9}) == 4
    assert Adapter.calls(:oa_image, %{"n" => 9}) == 1

    assert Media.settings(nil) == Media.defaults()

    assert %{store: true, retention_days: 7, max_bytes: 30} =
             Media.settings(%{
               "ai" => %{
                 "store_media" => true,
                 "media_retention_days" => 7,
                 "media_max_bytes" => 30
               }
             })

    assert %{store: false, retention_days: 30} =
             Media.settings(%{"ai" => %{"store_media" => "yes", "media_retention_days" => 0}})
  end
end
