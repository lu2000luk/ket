Code.require_file("../../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AI.ScriptInferenceTest do
  # R-29 (03 §7, 04 §16.1): the bridge ops ai.inference and ai.complete run a script's model call through the AI
  # proxy in process, against bench/mock-provider. Shares the AI snapshot and telemetry: not async.
  use Ket.RepoCase, async: false

  alias Ket.AI.Providers
  alias Ket.Scripts.Bridge.Catalog
  alias Ket.Scripts.HookCatalog
  alias Ket.Tenancy
  alias KetWeb.AI.ScriptInference, as: SI

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])
    test_pid = self()
    handler = "script-inference-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ket, :ai, :request],
      fn _e, _m, meta, pid -> send(pid, {:ai, meta}) end,
      test_pid
    )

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

    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base} <- [{"oai", :openai, up <> "/v1"}, {"ant", :anthropic, up}],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{slug: slug, api_type: type, base_url: base, api_key: "up-#{slug}"},
            "t"
          )

        {slug, row.id}
      end

    for {slug, model} <- [
          {"oai", "gpt"},
          {"oai", "emb"},
          {"oai", "gpt;status=500"},
          {"oai", "gpt;status=400"},
          {"ant", "claude"}
        ],
        do: {:ok, _} = Providers.set_direct(env.id, providers[slug], model, true, :cancel)

    call = %{
      env_id: env.id,
      org_id: org.id,
      hook: "crash.report",
      family: "crash.report",
      variant: :sync,
      scv_id: Ket.ID.generate("scv"),
      inv: Ket.ID.generate("inv"),
      app_user: "u-1",
      deadline_mono_ms: System.monotonic_time(:millisecond) + 20_000
    }

    %{call: call, providers: providers}
  end

  defp chat(model, extra \\ %{}),
    do: %{
      "kind" => "chat",
      "model" => model,
      "body" => Map.merge(%{"messages" => [%{"role" => "user", "content" => "hi"}]}, extra)
    }

  test "a chat body comes back as the full chat.completion with ket meta, logged as origin script",
       c do
    assert {:ok, r} = SI.inference(c.call, chat("oai/gpt", %{"temperature" => 0.2}))
    assert r["object"] == "chat.completion"
    assert [%{"message" => %{"role" => "assistant", "content" => text}} | _] = r["choices"]
    assert is_binary(text) and text != ""
    assert %{"prompt_tokens" => _, "completion_tokens" => _} = r["usage"]
    assert "air_" <> _ = r["ket"]["requestId"]
    assert r["ket"]["provider"] == c.providers["oai"]
    assert r["ket"]["upstreamModel"] == "gpt"
    assert is_integer(r["ket"]["costMicros"])
    assert r["ket"]["droppedParams"] == []

    assert_receive {:ai, meta}, 10_000
    assert meta.origin == :script
    assert meta.purpose == "crash.report"
    assert meta.script_version == c.call.scv_id
    assert meta.invocation_id == c.call.inv
    assert meta.request_id == r["ket"]["requestId"]
  end

  test "a target in another format is translated both ways", c do
    assert {:ok, r} = SI.inference(c.call, chat("ant/claude", %{"max_tokens" => 32}))
    assert r["object"] == "chat.completion"
    assert [%{"message" => %{"content" => t}}] = r["choices"]
    assert is_binary(t)
  end

  test "embeddings come back as the OpenAI list", c do
    args = %{"kind" => "embeddings", "model" => "oai/emb", "body" => %{"input" => ["a", "b"]}}

    assert {:ok, %{"object" => "list", "data" => [_, _], "ket" => %{}}} =
             SI.inference(c.call, args)
  end

  test "ai.complete answers {text, usage} on the same path", c do
    args = %{
      "model_alias" => "oai/gpt",
      "messages" => [%{"role" => "user", "content" => "hi"}],
      "params" => %{"max_tokens" => 16, "temperature" => nil}
    }

    assert {:ok, %{text: t, usage: u}} = SI.complete(c.call, args)
    assert is_binary(t) and t != ""
    assert u.requests == 1 and u.tokens == u.inputTokens + u.outputTokens
  end

  test "bad input, streaming and unknown models are refused with KetError codes", c do
    assert {:error, %{code: :invalid_input, details: %{reason: "stream"}}} =
             SI.inference(c.call, chat("oai/gpt", %{"stream" => true}))

    assert {:error, %{code: :invalid_input}} =
             SI.inference(c.call, %{"kind" => "images", "model" => "x", "body" => %{}})

    assert {:error, %{code: :invalid_input}} =
             SI.inference(c.call, %{"kind" => "chat", "model" => "oai/gpt", "body" => %{}})

    assert {:error, %{code: :invalid_input}} =
             SI.inference(c.call, Map.put(chat("oai/gpt"), "timeout_ms", -1))

    assert {:error, %{code: :unknown_model}} = SI.inference(c.call, chat("no-such-alias"))
  end

  test "upstream failures map to upstream_error or invalid_input", c do
    assert {:error, %{code: :upstream_error, details: %{status: 500}}} =
             SI.inference(c.call, chat("oai/gpt;status=500"))

    assert {:error, %{code: :invalid_input, details: %{reason: "upstream_rejected", status: 400}}} =
             SI.inference(c.call, chat("oai/gpt;status=400"))
  end

  test "a crash inside the proxy is upstream_error, not an exit of the caller", c do
    # Map.new(:broken) raises in the proxy's config read; setup's on_exit restores the env
    Application.put_env(:ket, Ket.AI, :broken)
    assert {:error, %{code: :upstream_error}} = SI.inference(c.call, chat("oai/gpt"))
  end

  test "no time left is deadline_exceeded; provider hooks are refused (recursion)", c do
    late = %{c.call | deadline_mono_ms: System.monotonic_time(:millisecond) + 5}
    assert {:error, %{code: :deadline_exceeded}} = SI.inference(late, chat("oai/gpt"))

    provider = %{
      c.call
      | hook: "ai.provider.convertRequest:acme",
        family: "ai.provider.convertRequest"
    }

    assert {:error, %{code: :forbidden, details: %{reason: "recursion"}}} =
             SI.inference(provider, chat("oai/gpt"))
  end

  test "the bridge catalog serves both ops; ai.provider hooks do not list them" do
    assert {:ok, {"ai:write", {SI, :inference}}} = Catalog.fetch("ai.inference")
    assert {:ok, {"ai:write", {SI, :complete}}} = Catalog.fetch("ai.complete")

    {:ok, crash} = HookCatalog.family("crash.report")
    assert "ai.inference" in crash.ops_allowed.sync

    {:ok, prov} = HookCatalog.family("ai.provider.convertRequest")
    refute "ai.inference" in prov.ops_allowed.sync
    refute "ai.complete" in prov.ops_allowed.sync
  end
end
