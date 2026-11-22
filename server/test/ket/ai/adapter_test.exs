defmodule Ket.AI.AdapterTest do
  # The four built-in apiType adapters (04 §4.2): served formats per kind (§24.1), the upstream request each builds
  # (URL, auth, forwarded headers, patched body) and error classification (§7.7).
  use ExUnit.Case, async: true

  alias Ket.AI.{Adapter, Attempt, Provider, Redacted}
  alias Ket.AI.Adapter.{Anthropic, Google, OpenAI, OpenRouter}

  defp provider(type, base, extra \\ %{}) do
    struct!(
      %Provider{
        id: "prv_1",
        org_id: "org_1",
        owner: :org,
        slug: "p",
        api_type: type,
        base_url: base
      },
      Map.merge(%{name: "p", api_key: Redacted.wrap("sk-up")}, extra)
    )
  end

  defp attempt(format, body, extra \\ []),
    do: struct!(%Attempt{format: format, upstream_model: "up-model", body: body}, extra)

  defp decoded(req), do: :json.decode(IO.iodata_to_binary(req.body))

  test "module/1 picks the adapter by apiType; custom has none" do
    assert {:ok, Anthropic} = Adapter.module(provider(:anthropic, "http://x"))
    assert :error = Adapter.module(provider(:custom, "http://x"))
  end

  test "formats/3 follows the kind table of §24.1" do
    oa = provider(:openai, "http://x/v1")

    full =
      provider(:openai, "http://x/v1", %{
        settings: %{"supports_responses" => true, "supports_rerank" => true}
      })

    table = %{
      OpenAI =>
        {oa,
         %{
           chat: [:oa_chat],
           embedding: [:oa_embed],
           rerank: [],
           image: [:oa_image],
           video: [],
           tts: [:oa_speech],
           stt: [:oa_transcribe],
           decision: [],
           realtime: [:oa_realtime]
         }},
      OpenRouter =>
        {provider(:openrouter, "http://x/api/v1"),
         %{
           chat: [:oa_chat, :oa_resp, :an_msg],
           embedding: [:oa_embed],
           rerank: [:rerank],
           image: [:oa_image],
           video: [:oa_video],
           tts: [:oa_speech],
           stt: [:or_stt],
           decision: [:or_decision],
           realtime: []
         }},
      Anthropic =>
        {provider(:anthropic, "http://x"),
         %{
           chat: [:an_msg],
           embedding: [],
           rerank: [],
           image: [],
           video: [],
           tts: [],
           stt: [],
           decision: [],
           realtime: []
         }},
      Google =>
        {provider(:google, "http://x"),
         %{
           chat: [:gm_gen, :gm_int],
           embedding: [:gm_embed],
           rerank: [],
           image: [:gm_image],
           video: [],
           tts: [:gm_tts],
           stt: [:gm_stt],
           decision: [],
           realtime: [:gm_live]
         }}
    }

    for {mod, {p, kinds}} <- table, kind <- Adapter.kinds() do
      assert mod.formats(p, kind, "m") == Map.fetch!(kinds, kind), "#{inspect(mod)} #{kind}"
    end

    assert OpenAI.formats(full, :chat, "m") == [:oa_chat, :oa_resp]

    assert OpenAI.formats(
             provider(:openai, "http://x/v1", %{settings: %{"supports_realtime" => false}}),
             :realtime,
             "m"
           ) == []

    assert OpenAI.formats(full, :rerank, "m") == [:rerank]
  end

  test "realtime/2: the upstream WebSocket of OpenAI Realtime and Gemini Live" do
    client = [{"openai-beta", "realtime=v1"}, {"authorization", "Bearer ket_sk_x"}]

    assert {:ok, req} =
             OpenAI.realtime(
               provider(:openai, "https://api.example.com/v1/"),
               attempt(:oa_realtime, nil, client_headers: client)
             )

    assert %{method: "GET", url: "https://api.example.com/v1/realtime?model=up-model"} = req

    assert {"authorization", "Bearer sk-up"} in req.headers and
             {"openai-beta", "realtime=v1"} in req.headers

    refute {"authorization", "Bearer ket_sk_x"} in req.headers

    for base <- [
          "https://g.example.com",
          "https://g.example.com/v1beta",
          "https://g.example.com/"
        ] do
      assert {:ok, %{url: url, headers: hs}} =
               Google.realtime(provider(:google, base), attempt(:gm_live, nil))

      assert url ==
               "https://g.example.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

      assert {"x-goog-api-key", "sk-up"} in hs
    end

    assert {:ok, %{url: url}} =
             Google.realtime(
               provider(:google, "https://g.example.com"),
               attempt(:gm_live, nil, api_version: "v1alpha")
             )

    assert url =~ ".v1alpha.GenerativeService"
    Code.ensure_loaded!(Anthropic)
    refute function_exported?(Anthropic, :realtime, 2)
  end

  test "openai: Bearer auth, model patched, stream usage forced on" do
    p = provider(:openai, "http://vllm.lan:8000/v1/")

    body = %{
      "model" => "p/up-model",
      "messages" => [],
      "stream" => true,
      "stream_options" => %{"x" => 1}
    }

    assert {:ok, req} = OpenAI.build(p, attempt(:oa_chat, body, stream: true), "")
    assert req.url == "http://vllm.lan:8000/v1/chat/completions"
    assert {"authorization", "Bearer sk-up"} in req.headers
    assert {"accept", "text/event-stream"} in req.headers

    assert %{"model" => "up-model", "stream_options" => %{"include_usage" => true, "x" => 1}} =
             decoded(req)

    assert {:ok, req} = OpenAI.build(p, attempt(:oa_resp, %{"model" => "a"}), "")
    assert req.url == "http://vllm.lan:8000/v1/responses"
    refute Map.has_key?(decoded(req), "stream_options")

    assert {:error, %{code: :unsupported_feature}} = OpenAI.build(p, attempt(:an_msg, %{}), "")
  end

  test "openai: auth none with static headers ({{apiKey}} substituted)" do
    p =
      provider(:openai, "https://az.example/openai/v1", %{
        auth: :none,
        headers: %{"api-key" => "{{apiKey}}"}
      })

    {:ok, req} = OpenAI.build(p, attempt(:oa_chat, %{"model" => "x"}), "")
    assert {"api-key", "sk-up"} in req.headers
    refute List.keymember?(req.headers, "authorization", 0)
  end

  test "openrouter: provider prefs stripped, session_id from the conversation, decisions on the origin" do
    p = provider(:openrouter, "https://openrouter.ai/api/v1")
    body = %{"model" => "x", "provider" => %{"order" => ["a"]}}

    {:ok, req} = OpenRouter.build(p, attempt(:oa_chat, body, conversation_id: "conv-1"), "")
    assert req.url == "https://openrouter.ai/api/v1/chat/completions"
    assert %{"model" => "up-model", "session_id" => "conv-1"} = d = decoded(req)
    refute Map.has_key?(d, "provider")

    {:ok, req} =
      OpenRouter.build(
        p,
        attempt(:oa_chat, Map.put(body, "session_id", "own"),
          conversation_id: "c",
          forward_provider_prefs: true
        ),
        ""
      )

    assert %{"session_id" => "own", "provider" => %{}} = decoded(req)

    {:ok, req} = OpenRouter.build(p, attempt(:an_msg, %{"model" => "x"}), "")
    assert req.url == "https://openrouter.ai/api/v1/messages"

    {:ok, req} = OpenRouter.build(p, attempt(:or_decision, %{"model" => "x"}), "")
    assert req.url == "https://openrouter.ai/api/alpha/decisions"
  end

  test "anthropic: x-api-key, version default or the client's, beta forwarded, /v1 added once" do
    p =
      provider(:anthropic, "https://api.anthropic.com", %{
        settings: %{"api_version" => "2024-01-01"}
      })

    {:ok, req} = Anthropic.build(p, attempt(:an_msg, %{"model" => "x"}), "")
    assert req.url == "https://api.anthropic.com/v1/messages"
    assert {"x-api-key", "sk-up"} in req.headers
    assert {"anthropic-version", "2024-01-01"} in req.headers
    assert %{"model" => "up-model"} = decoded(req)

    client = [
      {"anthropic-version", "2023-06-01"},
      {"anthropic-beta", "b1"},
      {"x-api-key", "ket_sk_client"}
    ]

    {:ok, req} =
      Anthropic.build(p, attempt(:an_msg, %{}, client_headers: client, op: :count_tokens), "")

    assert req.url == "https://api.anthropic.com/v1/messages/count_tokens"
    assert {"anthropic-version", "2023-06-01"} in req.headers
    assert {"anthropic-beta", "b1"} in req.headers
    # the client's Ket key never reaches the provider
    assert Enum.filter(req.headers, &(elem(&1, 0) == "x-api-key")) == [{"x-api-key", "sk-up"}]

    {:ok, req} =
      Anthropic.build(
        provider(:anthropic, "https://bedrock-mantle.x/anthropic/v1"),
        attempt(:an_msg, %{}),
        ""
      )

    assert req.url == "https://bedrock-mantle.x/anthropic/v1/messages"
  end

  test "google: the client's bytes, model in the path, SSE streams, x-goog-api-key" do
    p = provider(:google, "https://generativelanguage.googleapis.com")
    raw = ~s({"contents":[{"parts":[{"text":"hi"}]}]})

    {:ok, req} = Google.build(p, attempt(:gm_gen, nil), raw)

    assert req.url ==
             "https://generativelanguage.googleapis.com/v1beta/models/up-model:generateContent"

    assert req.body == raw
    assert {"x-goog-api-key", "sk-up"} in req.headers

    {:ok, req} = Google.build(p, attempt(:gm_gen, nil, stream: true), raw)
    assert req.url =~ "/v1beta/models/up-model:streamGenerateContent?alt=sse"

    {:ok, req} =
      Google.build(
        provider(:google, "http://g/v1"),
        attempt(:gm_gen, nil, op: :count_tokens),
        raw
      )

    assert req.url == "http://g/v1/models/up-model:countTokens"
  end

  test "classify_error/3 follows §7.7" do
    for mod <- [OpenAI, OpenRouter, Anthropic, Google] do
      assert {:fatal, :provider_auth_failed, nil} = mod.classify_error(401, [], "")
      assert {:fatal, :provider_auth_failed, nil} = mod.classify_error(403, [], "")
      assert {:retry, :rate_limited, 1000} = mod.classify_error(429, [{"retry-after", "1"}], "")

      assert {:retry, :rate_limited, 250} =
               mod.classify_error(429, [{"retry-after-ms", "250"}], "")

      assert {:fallback, :rate_limited, 60_000} =
               mod.classify_error(429, [{"retry-after", "600"}], "")

      assert {:fallback, :rate_limited, nil} = mod.classify_error(429, [], "")
      assert {:fallback, :upstream_error, nil} = mod.classify_error(529, [], "")
      assert {:fallback, :upstream_error, nil} = mod.classify_error(503, [], "")

      assert {:fallback, :context_length_exceeded, nil} =
               mod.classify_error(
                 400,
                 [],
                 ~s({"error":{"message":"prompt is too long: 300000 tokens"}})
               )

      assert {:fatal, :upstream_error, nil} = mod.classify_error(400, [], ~s({"error":"bad"}))
    end
  end

  test "cache_profile/2 says how each provider caches" do
    assert %{mode: :markers, max_breakpoints: 4} =
             Anthropic.cache_profile(provider(:anthropic, "http://x"), "m")

    assert %{mode: :implicit, prompt_cache_key: true} =
             OpenAI.cache_profile(provider(:openai, "http://x"), "m")
  end
end
