Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIPresetsTest do
  # The vendor presets of #84 are data only (R-8): Azure OpenAI v1, Bedrock Mantle (OpenAI and Anthropic) and Bedrock
  # Runtime with an API key are `openai` / `anthropic` providers created from `priv/ai/presets.json`. Each preset's
  # base_url keeps its path and only its origin is pointed at bench/mock-provider, so the paths, auth headers and
  # settings the presets prefill are what reaches the upstream. Plus the custom templates' catalog (Ket.AI.Templates).
  # Shares the key cache and the AI snapshot: not async.
  use Ket.RepoCase, async: false

  alias Ket.AI.{Presets, Providers, Templates}
  alias Ket.{Keys, Tenancy}

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    mock = start_supervised!({KetMock.Provider, notify: self()})
    origin = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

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

    for {slug, preset, model} <- [
          {"az", "azure-openai", "gpt-4o-deploy"},
          {"mo", "bedrock-mantle-openai", "openai.gpt-oss-120b"},
          {"ma", "bedrock-mantle-anthropic", "anthropic.claude-sonnet-5"},
          {"ro", "bedrock-runtime-openai", "global.openai.gpt-5.6-sol"},
          {"ra", "bedrock-runtime-anthropic", "us.anthropic.claude-sonnet-5"}
        ] do
      {:ok, p} = Presets.get(preset)
      path = URI.parse(p["base_url"]).path

      {:ok, %{row: row}} =
        Providers.create(
          target,
          %{slug: slug, preset: preset, base_url: origin <> path, api_key: "key-#{slug}"},
          "t"
        )

      {:ok, _} = Providers.set_direct(env.id, row.id, model, true, :cancel)
    end

    bandit =
      start_supervised!(
        {Bandit, plug: KetWeb.PathDispatch, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{port: port, sk: sk}
  end

  defp post(c, path, body, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        path,
        [{"content-type", "application/json"} | headers],
        JSON.encode!(body)
      )

    collect(conn, ref, %{status: nil, body: ""})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, s}, a -> %{a | status: s}
        {:data, ^ref, d}, a -> %{a | body: a.body <> d}
        {:done, ^ref}, a -> Map.put(a, :done, true)
        _, a -> a
      end)

    if acc[:done], do: Mint.HTTP.close(conn) && acc, else: collect(conn, ref, acc)
  end

  defp chat(c, model, extra \\ %{}),
    do:
      post(
        c,
        "/ai/v1/chat/completions",
        Map.merge(%{model: model, messages: [%{role: "user", content: "hi"}]}, extra),
        [{"authorization", "Bearer " <> c.sk}]
      )

  defp messages(c, model, extra \\ %{}),
    do:
      post(
        c,
        "/ai/v1/messages",
        Map.merge(
          %{model: model, max_tokens: 16, messages: [%{role: "user", content: "hi"}]},
          extra
        ),
        [{"x-api-key", c.sk}, {"anthropic-version", "2023-06-01"}]
      )

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    r
  end

  defp header(u, name), do: u.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  test "Azure OpenAI v1: /openai/v1 paths, the api-key header and no Bearer, deployment name as model",
       c do
    r = chat(c, "az/gpt-4o-deploy")
    assert r.status == 200
    assert %{"choices" => [%{"message" => %{"content" => _}}]} = JSON.decode!(r.body)
    u = upstream()
    assert u.path == "/openai/v1/chat/completions"
    assert header(u, "api-key") == "key-az"
    assert header(u, "authorization") == nil
    assert %{"model" => "gpt-4o-deploy"} = JSON.decode!(u.body)

    r =
      post(c, "/ai/v1/responses", %{model: "az/gpt-4o-deploy", input: "hi"}, [
        {"authorization", "Bearer " <> c.sk}
      ])

    assert r.status == 200
    assert upstream().path == "/openai/v1/responses"
  end

  test "Bedrock Mantle OpenAI and Runtime OpenAI: Bearer Bedrock API key, Chat and Responses",
       c do
    assert chat(c, "mo/openai.gpt-oss-120b").status == 200
    u = upstream()
    assert u.path == "/v1/chat/completions"
    assert header(u, "authorization") == "Bearer key-mo"

    r =
      post(c, "/ai/v1/responses", %{model: "mo/openai.gpt-oss-120b", input: "hi"}, [
        {"authorization", "Bearer " <> c.sk}
      ])

    assert r.status == 200
    assert upstream().path == "/v1/responses"

    assert chat(c, "ro/global.openai.gpt-5.6-sol", %{stream: true}).status == 200
    u = upstream()
    assert u.path == "/openai/v1/chat/completions"
    assert header(u, "authorization") == "Bearer key-ro"
  end

  test "Bedrock Mantle and Runtime Anthropic: /anthropic/v1/messages with x-api-key and anthropic-version",
       c do
    r = messages(c, "ma/anthropic.claude-sonnet-5")
    assert r.status == 200
    assert %{"type" => "message"} = JSON.decode!(r.body)
    u = upstream()
    assert u.path == "/anthropic/v1/messages"
    assert header(u, "x-api-key") == "key-ma"
    assert header(u, "anthropic-version") == "2023-06-01"
    assert %{"model" => "anthropic.claude-sonnet-5"} = JSON.decode!(u.body)

    r = messages(c, "ra/us.anthropic.claude-sonnet-5", %{stream: true})
    assert r.status == 200
    assert r.body =~ "event: message_stop"
    u = upstream()
    assert u.path == "/anthropic/v1/messages"
    assert header(u, "x-api-key") == "key-ra"
  end

  test "an OpenAI chat client reaches Bedrock Mantle Anthropic through translation", c do
    r = chat(c, "ma/anthropic.claude-sonnet-5")
    assert r.status == 200

    assert %{"object" => "chat.completion", "choices" => [%{"message" => %{"content" => text}}]} =
             JSON.decode!(r.body)

    assert text =~ "tok"
    u = upstream()
    assert u.path == "/anthropic/v1/messages"
    assert %{"model" => "anthropic.claude-sonnet-5", "messages" => [_]} = JSON.decode!(u.body)
  end

  test "custom presets name a shipped template; templates carry source, slug, secrets and fixtures" do
    custom = Enum.filter(Presets.all(), &(&1["api_type"] == "custom"))
    assert Enum.map(custom, & &1["template"]) |> Enum.sort() == ["bedrock-sigv4", "vertex-ai"]

    assert {:ok, %{templates: ts}} = Ket.Ops.AI.Providers.Templates.run(nil, %{}, [])
    assert ts == Templates.all()

    for t <- ts do
      assert t["source"] =~ ~s(const SLUG = "#{t["slug"]}")

      assert t["source"] =~ "convertRequest" and t["source"] =~ "convertResponse" and
               t["source"] =~ "convertStream"

      assert t["settings"]["supports_stream"] == true
      assert [_ | _] = t["secrets"]

      assert Enum.all?(
               t["fixtures"],
               &(is_binary(&1["name"]) and is_map(&1["input"]) and is_map(&1["expect"]))
             )
    end

    assert %{"slug" => "vertex", "secrets" => ["VERTEX_SERVICE_ACCOUNT"]} =
             Enum.find(ts, &(&1["id"] == "vertex-ai"))
  end
end
