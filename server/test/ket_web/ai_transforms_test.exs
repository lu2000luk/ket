Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AITransformsTest do
  # Message transforms through the proxy (04 §25.3) against bench/mock-provider, whose `max_context` knob rejects a
  # prompt over N tokens: middle-out makes an over-long prompt fit (passthrough and translated), `transforms: []`
  # turns the auto default off, the applied list is in `ket-transforms` and the telemetry event. Not async: shares
  # the AI snapshot and the key cache.
  use Ket.RepoCase, async: false

  @gpt "gpt;max_context=1500"
  @claude "claude;max_context=1500"
  @gpt_nu "gpt;max_context=1500;no_usage=1"

  alias Ket.{Keys, Tenancy}
  alias Ket.AI.{Catalog, Providers}

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])
    test_pid = self()
    handler = "ai-transforms-test-#{System.unique_integer([:positive])}"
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
      for {slug, type, base} <- [{"oai", :openai, up <> "/v1"}, {"ant", :anthropic, up}],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{slug: slug, api_type: type, base_url: base, settings: %{}, api_key: "up-#{slug}"},
            "t"
          )

        {slug, row.id}
      end

    # 2k-token targets (auto middle-out) that refuse prompts over 1500 mock tokens
    for {slug, model} <- [{"oai", @gpt}, {"ant", @claude}, {"oai", @gpt_nu}] do
      {:ok, _} = Providers.set_direct(env.id, providers[slug], model, true, :cancel)

      {:ok, _} =
        Catalog.override(prj.id, providers[slug], model, %{
          "kind" => "chat",
          "context_window" => 2000
        })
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
    %{port: port, sk: sk}
  end

  @doc false
  def forward_event(_event, _m, meta, pid), do: send(pid, {:ai, meta})

  defp chat(c, model, extra) do
    msgs =
      [%{role: "system", content: "be brief"}, %{role: "user", content: big("first")}] ++
        for(
          i <- 1..10,
          do: %{role: if(rem(i, 2) == 1, do: "assistant", else: "user"), content: big("m#{i}")}
        ) ++
        [%{role: "user", content: big("last")}]

    post(c, Map.merge(%{model: model, messages: msgs}, extra))
  end

  defp post(c, body) do
    body = JSON.encode!(body)
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        "/ai/v1/chat/completions",
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk}],
        body
      )

    collect(conn, ref, %{status: nil, headers: [], body: "", done: false})
  end

  defp big(tag), do: tag <> " " <> String.duplicate("x", 1000)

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

  defp h(resp, name), do: resp.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    JSON.decode!(r.body)
  end

  test "passthrough: auto middle-out makes the prompt fit, keeps system/first/last, is recorded",
       c do
    resp = chat(c, "oai/" <> @gpt, %{})
    assert resp.status == 200, resp.body
    assert h(resp, "ket-transforms") == "middle-out"

    up = upstream()
    refute Map.has_key?(up, "transforms")
    contents = Enum.map(up["messages"], & &1["content"])
    assert hd(contents) == "be brief"
    assert Enum.at(contents, 1) =~ ~r/^first /
    assert List.last(contents) =~ ~r/^last /
    assert length(contents) < 13

    assert_receive {:ai, %{transforms_applied: ["middle-out"], status: :ok}}, 5_000
  end

  test "transforms: [] turns the auto default off (the mock refuses the long prompt)", c do
    resp = chat(c, "oai/" <> @gpt, %{transforms: []})
    assert resp.status == 400
    assert h(resp, "ket-transforms") == nil
    refute Map.has_key?(upstream(), "transforms")
    assert_receive {:ai, %{transforms_applied: []}}, 5_000
  end

  test "translated (OpenAI Chat to Anthropic): middle-out before translation", c do
    resp = chat(c, "ant/" <> @claude, %{transforms: ["middle-out", "truncate-tool-results"]})
    assert resp.status == 200, resp.body
    assert h(resp, "ket-transforms") == "middle-out"

    up = upstream()
    refute Map.has_key?(up, "transforms")
    assert length(up["messages"]) < 12
    assert_receive {:ai, %{transforms_applied: ["middle-out"], translated: true}}, 5_000
  end

  test "an invalid transforms list is a 400 before any upstream call", c do
    resp = chat(c, "oai/" <> @gpt, %{transforms: ["shrink"]})
    assert resp.status == 400
    assert resp.body =~ "transforms"
    refute_received {:mock_request, _}
  end

  test "usage fallback bills the trimmed prompt, not the client's bytes", c do
    resp = chat(c, "oai/" <> @gpt_nu, %{})
    assert resp.status == 200, resp.body
    assert h(resp, "ket-transforms") == "middle-out"
    _ = upstream()

    # the client body is about 13 KB (~3.3k tokens at 4 bytes/token); the trimmed prompt fits a 2k window
    assert_receive {:ai, %{usage: %{input: input}, usage_estimated: true}}, 5_000
    assert input > 0 and input < 2000
  end

  test "auto middle-out fails open on a body the codec cannot read; an explicit list does not",
       c do
    msgs = [
      %{
        role: "user",
        content: [%{type: "video_url", video_url: %{url: "https://v.example/a.mp4"}}]
      }
    ]

    resp = post(c, %{model: "oai/" <> @gpt, messages: msgs})
    assert resp.status == 200, resp.body
    assert hd(upstream()["messages"])["content"] |> hd() |> Map.get("type") == "video_url"

    resp = post(c, %{model: "oai/" <> @gpt, messages: msgs, transforms: ["middle-out"]})
    assert resp.status == 400
    refute_received {:mock_request, _}
  end
end
