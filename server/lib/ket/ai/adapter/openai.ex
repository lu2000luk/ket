defmodule Ket.AI.Adapter.OpenAI do
  @moduledoc """
  apiType `openai` (04 §4.2): any OpenAI-compatible server (OpenAI, Groq, Together, DeepSeek, xAI, Mistral, Fireworks,
  vLLM, Ollama, LM Studio, Azure OpenAI v1, Bedrock Mantle). `base_url` includes the version (`…/v1`). Chat is
  `oa_chat`, plus `oa_resp` when `settings.supports_responses`; kinds per §24.1 (`rerank` needs
  `settings.supports_rerank`, `video` `settings.supports_video`). Bearer auth, or the provider's `headers` with
  `auth: none`. The body is the client's with `model` patched and, for streams, usage forced on. Kind `realtime`
  (`oa_realtime`, unless `settings.supports_realtime` is false) is the WebSocket `<base>/realtime?model=…` (§25.7).

  Prompt cache (04 §8.3, #77): OpenRouter-style content-part `cache_control` is removed (OpenAI caches
  automatically) or, for models in `settings.prompt_cache_breakpoint_models` (id prefixes), becomes
  `prompt_cache_breakpoint{ttl}`; the auto `prompt_cache_key` is set when the client sent none.
  """
  @behaviour Ket.AI.Adapter

  alias Ket.AI.{Adapter, Formats, PromptCache}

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
  def formats(p, kind, _model), do: kind_formats(kind, p.settings)

  defp kind_formats(:chat, s), do: [:oa_chat | only(s["supports_responses"] == true, :oa_resp)]
  defp kind_formats(:embedding, _s), do: [:oa_embed]
  defp kind_formats(:rerank, s), do: only(s["supports_rerank"] == true, :rerank)
  defp kind_formats(:image, _s), do: [:oa_image]
  defp kind_formats(:video, s), do: only(s["supports_video"] == true, :oa_video)
  defp kind_formats(:tts, _s), do: [:oa_speech]
  defp kind_formats(:stt, _s), do: [:oa_transcribe]
  defp kind_formats(:realtime, s), do: only(s["supports_realtime"] != false, :oa_realtime)
  defp kind_formats(_kind, _s), do: []

  defp only(true, format), do: [format]
  defp only(false, _format), do: []

  # OpenAI's Videos API names the length `seconds` (a string) and the frame `size` (`1280x720`); `seconds` always comes
  # from the validated `duration` (what the reservation priced), `size` from a `WxH` `resolution` (04 §24.4)
  @impl true
  def build(p, %{format: :oa_video, body: %{} = b} = a, raw),
    do: build(p, %{a | body: video_body(b)}, raw, @paths)

  def build(p, a, raw) do
    a =
      if is_map(a.body) and a.format in [:oa_chat, :oa_resp] and PromptCache.markers?(raw),
        do: %{a | body: PromptCache.for_openai(a.body, breakpoints?(p, a.upstream_model))},
        else: a

    build(p, a, raw, @paths)
  end

  defp breakpoints?(p, model) do
    case p.settings["prompt_cache_breakpoint_models"] do
      l when is_list(l) -> Enum.any?(l, &String.starts_with?(model, &1))
      _ -> false
    end
  end

  @doc false
  def video_body(%{} = b) do
    secs =
      case b["duration"] do
        d when is_integer(d) -> d
        d when is_float(d) -> trunc(Float.ceil(d))
        _ -> Formats.default_video_seconds()
      end

    b = Map.put(b, "seconds", Integer.to_string(secs))

    case b["resolution"] do
      r when is_binary(r) ->
        if r =~ ~r/\A\d{2,5}x\d{2,5}\z/, do: Map.put(b, "size", r), else: b

      _ ->
        b
    end
  end

  @doc false
  # shared with OpenRouter: `paths` maps each served format to its path under `base_url`
  def build(p, a, raw, paths) do
    case path(paths, a) do
      # the transcription and image edit forms go out as multipart with the upstream model (04 §24.6, §25.6)
      {:ok, path}
      when a.format == :oa_transcribe or (a.format == :oa_image and a.op in [:edit, :variation]) ->
        {ctype, body} = a.body |> Adapter.with_model(a) |> Adapter.multipart()
        {:ok, req} = Adapter.post(p, Adapter.join(p.base_url, path), [], body, false)
        {:ok, Adapter.put_header(req, "content-type", ctype)}

      {:ok, path} ->
        body =
          if is_map(a.body),
            do:
              a.body
              |> Adapter.with_model(a)
              |> Adapter.include_usage(a)
              |> Adapter.cache_key(a),
            else: raw

        {:ok, req} = Adapter.post(p, Adapter.join(p.base_url, path), [], body, a.stream)
        # speech answers raw audio (or SSE with stream_format: sse), not JSON
        {:ok, if(a.format == :oa_speech, do: Adapter.put_header(req, "accept", "*/*"), else: req)}

      :error ->
        {:error, Ket.Error.new(:unsupported_feature, "#{p.slug} does not serve #{a.format}")}
    end
  end

  # the beta protocol needs `openai-beta: realtime=v1`; the GA one ignores it
  @impl true
  def realtime(p, a) do
    url =
      Adapter.join(p.base_url, "/realtime?") <> URI.encode_query(%{"model" => a.upstream_model})

    Adapter.ws(p, url, Adapter.forward(a.client_headers, ["openai-beta"]))
  end

  # the sibling endpoints of one format (04 §25.6): image edits and variations, audio translations
  defp path(paths, %{format: :oa_image, op: :edit}),
    do: with({:ok, _} <- Map.fetch(paths, :oa_image), do: {:ok, "/images/edits"})

  defp path(paths, %{format: :oa_image, op: :variation}),
    do: with({:ok, _} <- Map.fetch(paths, :oa_image), do: {:ok, "/images/variations"})

  defp path(paths, %{format: f, op: :translate}) when f in [:oa_transcribe, :or_stt],
    do: with({:ok, _} <- Map.fetch(paths, f), do: {:ok, "/audio/translations"})

  defp path(paths, a), do: Map.fetch(paths, a.format)

  @impl true
  def classify_error(status, headers, body), do: Adapter.classify(status, headers, body)

  # automatic prefix caching; `prompt_cache_key` routes to a warm cache (04 §8.3)
  @impl true
  def cache_profile(p, model),
    do: %{
      mode: :implicit,
      markers: false,
      prompt_cache_key: true,
      prompt_cache_breakpoint: breakpoints?(p, model)
    }

  @impl true
  def health_probe(p), do: Adapter.probe(p)
end
