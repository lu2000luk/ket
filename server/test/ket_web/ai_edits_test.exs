Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIEditsTest do
  # Image edits and variations, audio translations and the Gemini Interactions ingress (04 §25.6, #166) over a real
  # listener against bench/mock-provider: the golden fixtures of bench/fixtures/ai/kinds, the OpenRouter chat route
  # with input images, a streamed interaction, and validation. Shares the key cache and the AI snapshot: not async.
  use Ket.RepoCase, async: false

  alias Ket.AI.{Catalog, Providers}
  alias Ket.{Keys, Tenancy}

  @fixtures Path.expand("../../../bench/fixtures/ai/kinds", __DIR__)
  @golden ~w(openai_image_edit openai_image_variation google_image_edit openai_translation
    google_translation google_interactions)
  @png <<137, 80, 78, 71, 13, 10, 26, 10>>

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    test_pid = self()
    handler = "ai-edits-test-#{System.unique_integer([:positive])}"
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
            {"orc", :openrouter, up <> "/api/v1", %{"image_route" => "chat"}},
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

  defp send_request(c, path, ctype, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        path,
        [{"content-type", ctype}, {"authorization", "Bearer " <> c.sk}],
        body
      )

    collect(conn, ref, %{status: nil, headers: [], body: ""})
  end

  defp json_request(c, path, body),
    do: send_request(c, path, "application/json", JSON.encode!(body))

  # `files`: `%{name, filename, content_type, data}`
  defp form_request(c, path, fields, files) do
    boundary = "testboundary42"

    parts =
      for {k, v} <- fields,
          do: "--#{boundary}\r\ncontent-disposition: form-data; name=\"#{k}\"\r\n\r\n#{v}\r\n"

    file_parts =
      for f <- files,
          do: [
            "--#{boundary}\r\ncontent-disposition: form-data; name=\"#{f.name}\"; filename=\"#{f.filename}\"\r\n",
            "content-type: #{f.content_type}\r\n\r\n",
            f.data,
            "\r\n"
          ]

    body = IO.iodata_to_binary([parts, file_parts, "--#{boundary}--\r\n"])
    send_request(c, path, "multipart/form-data; boundary=#{boundary}", body)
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

  defp allow(c, slug, model),
    do: {:ok, _} = Providers.set_direct(c.env, c.providers[slug], model, true, :cancel)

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

  # the plain fields and the file parts (`{name, filename, head, data}`, in order) of a multipart body
  defp multipart(body) do
    [boundary | _] = String.split(body, "\r\n", parts: 2)

    body
    |> String.split(boundary)
    |> Enum.flat_map(&multipart_part/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp multipart_part(part) do
    case String.split(part, "\r\n\r\n", parts: 2) do
      [head, value] -> multipart_entry(head, String.replace_suffix(value, "\r\n", ""))
      _ -> []
    end
  end

  defp multipart_entry(head, value) do
    case Regex.run(~r/name="([^"]+)"(; filename="([^"]+)")?/, head) do
      [_, name, _, filename] ->
        [{:file, %{name: name, filename: filename, head: head, data: value}}]

      [_, name] ->
        [{:field, {name, value}}]

      _ ->
        []
    end
  end

  # --- golden fixtures ----------------------------------------------------------------------------------------------

  for name <- @golden do
    test "golden fixture #{name}", c do
      name = unquote(name)
      f = golden(name)
      provider_id = fixture_provider(c, name, f)
      model = "fx/" <> f["model"]

      r =
        case f do
          %{"client_form" => form} ->
            files =
              for file <- form["files"],
                  do: %{
                    name: file["name"],
                    filename: file["filename"],
                    content_type: file["content_type"],
                    data: Base.decode64!(file["data_base64"])
                  }

            form_request(c, f["endpoint"], Map.put(form["fields"], "model", model), files)

          _ ->
            json_request(c, f["endpoint"], Map.put(f["client_request"], "model", model))
        end

      assert r.status == 200, r.body
      expected = KetWeb.AIGolden.strip(f["client_response"])
      json = KetWeb.AIGolden.strip(r.json)

      # a translated images answer is stamped with Ket's own `created`
      if f["endpoint"] =~ "images" and not Map.has_key?(expected, "created"),
        do: assert(Map.delete(json, "created") == expected and is_integer(json["created"])),
        else: assert(json == expected)

      u = upstream()
      assert u.path == f["upstream_request"]["path"]

      case f["upstream_request"] do
        %{"multipart_fields" => fields, "multipart_files" => files} ->
          parts = multipart(u.body)
          assert Map.new(parts[:field] || []) == fields

          assert for(p <- parts[:file], do: p.name) == Enum.map(files, & &1["name"])

          for {p, want} <- Enum.zip(parts[:file], files) do
            assert p.filename == want["filename"]
            assert p.head =~ "content-type: #{want["content_type"]}"
          end

        %{"body" => body} ->
          assert JSON.decode!(u.body) == body
      end

      meta = event()
      assert %{status: :ok, provider_id: ^provider_id} = meta
      assert meta.translated == f["translated"]
      assert meta.usage_estimated == f["usage_estimated"]

      for {k, v} <- f["usage"],
          do: assert({k, Map.fetch!(meta.usage, String.to_existing_atom(k))} == {k, v})
    end
  end

  # --- other targets and shapes --------------------------------------------------------------------------------------

  test "an OpenRouter chat-route edit sends the input images as data URLs", c do
    allow(c, "orc", "google/gemini-2.5-flash-image")
    img = %{name: "image", filename: "fox.png", content_type: "image/png", data: @png}

    r =
      form_request(
        c,
        "/ai/v1/images/edits",
        %{"model" => "orc/google/gemini-2.5-flash-image", "prompt" => "add a hat"},
        [img]
      )

    assert r.status == 200, r.body
    assert [%{"b64_json" => b64}] = r.json["data"]
    assert Base.decode64!(b64) == @png

    u = upstream()
    assert u.path == "/api/v1/chat/completions"

    assert [%{"content" => [%{"type" => "text", "text" => "add a hat"}, image]}] =
             JSON.decode!(u.body)["messages"]

    assert image["image_url"]["url"] == "data:image/png;base64," <> Base.encode64(@png)
    assert %{model_kind: :image, translated: true, usage: %{images_out: 1}} = event()
  end

  test "a Google variation asks for a variation of the one input image", c do
    allow(c, "gem", "gemini-2.5-flash-image")
    img = %{name: "image", filename: "fox.png", content_type: "image/png", data: @png}

    r =
      form_request(c, "/ai/v1/images/variations", %{"model" => "gem/gemini-2.5-flash-image"}, [
        img
      ])

    assert r.status == 200, r.body

    [%{"parts" => [%{"text" => text}, %{"inlineData" => _}]}] =
      JSON.decode!(upstream().body)["contents"]

    assert text =~ "variation"
    assert %{model_kind: :image, usage: %{images_out: 1}} = event()
  end

  test "a streamed interaction is relayed with usage from interaction.complete", c do
    allow(c, "gem", "gemini-2.5-flash")

    r =
      json_request(c, "/ai/v1beta/interactions", %{
        "model" => "gem/gemini-2.5-flash",
        "input" => "hi",
        "stream" => true
      })

    assert r.status == 200
    assert r.body =~ "content.delta"
    assert r.body =~ "interaction.complete"
    assert %{path: "/v1beta/interactions"} = upstream()
    meta = event()
    assert %{status: :ok, stream: true, ingress_format: :gm_int, usage: %{output: 5}} = meta
    refute meta.usage_estimated
  end

  test "an interaction to a target without the Interactions API is refused", c do
    allow(c, "oai", "gpt-5-mini")

    r =
      json_request(c, "/ai/v1beta/interactions", %{"model" => "oai/gpt-5-mini", "input" => "hi"})

    assert r.status == 400
    assert r.json["error"]["details"] |> hd() |> Map.get("code") == "unsupported_feature", r.body
  end

  test "validation: edits need a form, an image and a prompt; variations take one image and no prompt",
       c do
    allow(c, "oai", "gpt-image-1")
    m = "oai/gpt-image-1"
    img = %{name: "image", filename: "fox.png", content_type: "image/png", data: @png}

    r = json_request(c, "/ai/v1/images/edits", %{"model" => m, "prompt" => "x"})
    assert {r.status, r.json["error"]["code"]} == {400, "invalid_input"}

    r = form_request(c, "/ai/v1/images/edits", %{"model" => m, "prompt" => "x"}, [])
    assert r.json["error"]["message"] =~ "image"

    r = form_request(c, "/ai/v1/images/edits", %{"model" => m}, [img])
    assert r.json["error"]["message"] =~ "prompt"

    r =
      form_request(c, "/ai/v1/images/edits", %{"model" => m, "prompt" => "x", "n" => "two"}, [img])

    assert r.json["error"]["message"] =~ "n is an integer"

    r = form_request(c, "/ai/v1/images/variations", %{"model" => m, "prompt" => "x"}, [img])
    assert r.json["error"]["message"] =~ "no prompt"

    two = [%{img | name: "image[]"}, %{img | name: "image[]", filename: "b.png"}]
    r = form_request(c, "/ai/v1/images/variations", %{"model" => m}, two)
    assert r.json["error"]["message"] =~ "at most 1"

    r =
      form_request(
        c,
        "/ai/v1/images/edits",
        %{"model" => m, "prompt" => "x", "stream" => "true"},
        [img]
      )

    assert r.json["error"]["code"] == "unsupported_feature"

    refute_received {:mock_request, _}
  end
end
