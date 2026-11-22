defmodule Ket.AI.Adapter.OpenAI do
  @moduledoc """
  apiType `openai` (04 §4.2): any OpenAI-compatible server (OpenAI, Groq, Together, DeepSeek, xAI, Mistral, Fireworks,
  vLLM, Ollama, LM Studio, Azure OpenAI v1, Bedrock Mantle). `base_url` includes the version (`…/v1`). Chat is
  `oa_chat`, plus `oa_resp` when `settings.supports_responses`; kinds per §24.1 (`rerank` needs
  `settings.supports_rerank`, `video` `settings.supports_video`). Bearer auth, or the provider's `headers` with
  `auth: none`. The body is the client's with `model` patched and, for streams, usage forced on.
  """
  @behaviour Ket.AI.Adapter

  alias Ket.AI.Adapter

  @paths %{
    oa_chat: "/chat/completions",
    oa_resp: "/responses",
    oa_embed: "/embeddings",
    rerank: "/rerank",
    oa_image: "/images/generations",
    oa_video: "/videos",
    oa_speech: "/audio/speech",
    oa_transcribe: "/audio/transcriptions"
  }

  @impl true
  def api_type, do: :openai

  @impl true
  def formats(p, kind, _model) do
    s = p.settings

    case kind do
      :chat -> [:oa_chat | if(s["supports_responses"] == true, do: [:oa_resp], else: [])]
      :embedding -> [:oa_embed]
      :rerank -> if s["supports_rerank"] == true, do: [:rerank], else: []
      :image -> [:oa_image]
      :video -> if s["supports_video"] == true, do: [:oa_video], else: []
      :tts -> [:oa_speech]
      :stt -> [:oa_transcribe]
      _ -> []
    end
  end

  @impl true
  def build(p, a, raw), do: build(p, a, raw, @paths)

  @doc false
  # shared with OpenRouter: `paths` maps each served format to its path under `base_url`
  def build(p, a, raw, paths) do
    case Map.fetch(paths, a.format) do
      # the transcription form goes out as multipart with the upstream model (04 §24.6)
      {:ok, path} when a.format == :oa_transcribe ->
        {ctype, body} = a.body |> Adapter.with_model(a) |> Adapter.multipart()
        {:ok, req} = Adapter.post(p, Adapter.join(p.base_url, path), [], body, false)
        {:ok, Adapter.put_header(req, "content-type", ctype)}

      {:ok, path} ->
        body =
          if is_map(a.body),
            do: a.body |> Adapter.with_model(a) |> Adapter.include_usage(a),
            else: raw

        {:ok, req} = Adapter.post(p, Adapter.join(p.base_url, path), [], body, a.stream)
        # speech answers raw audio (or SSE with stream_format: sse), not JSON
        {:ok, if(a.format == :oa_speech, do: Adapter.put_header(req, "accept", "*/*"), else: req)}

      :error ->
        {:error, Ket.Error.new(:unsupported_feature, "#{p.slug} does not serve #{a.format}")}
    end
  end

  @impl true
  def classify_error(status, headers, body), do: Adapter.classify(status, headers, body)

  # automatic prefix caching; `prompt_cache_key` routes to a warm cache (04 §8.3)
  @impl true
  def cache_profile(_p, _model), do: %{mode: :implicit, markers: false, prompt_cache_key: true}

  @impl true
  def health_probe(p), do: Adapter.probe(p)
end
