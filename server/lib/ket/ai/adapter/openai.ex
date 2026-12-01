defmodule Ket.AI.Adapter.OpenAI do
  @moduledoc """
  apiType `openai` (04 §4.2): any OpenAI-compatible server (OpenAI, Groq, Together, DeepSeek, xAI, Mistral, Fireworks,
  vLLM, Ollama, LM Studio, Azure OpenAI v1, Bedrock Mantle). `base_url` includes the version (`…/v1`). Chat is
  `oa_chat`, plus `oa_resp` when `settings.supports_responses` or on `api.openai.com`; `settings.upstream_api`
  (`auto` | `chat` | `responses`) picks the API: `responses` serves only `oa_resp`, `chat` never translates to it,
  and `auto` (default) sends an `oa_chat` request with tools and `reasoning_effort` to an official OpenAI host as
  Responses (`request_formats/4`: OpenAI refuses that pair on chat completions); kinds per §24.1 (`rerank` needs
  `settings.supports_rerank`, `video` `settings.supports_video`). Bearer auth, or the provider's `headers` with
  `auth: none`. The body is the client's with `model` patched and, for streams, usage forced on. Kind `realtime`
  (`oa_realtime`, unless `settings.supports_realtime` is false) is the WebSocket `<base>/realtime?model=…` (§25.7).

  Prompt cache (04 §8.3, #77): OpenRouter-style content-part `cache_control` is removed (OpenAI caches
  automatically) or, for models in `settings.prompt_cache_breakpoint_models` (id prefixes), becomes
  `prompt_cache_breakpoint{ttl}`; the auto `prompt_cache_key` is set when the client sent none.

  Params (04 §5.3, as built): an `oa_chat` body's output cap goes out as `max_completion_tokens` to `api.openai.com`
  (current OpenAI models reject `max_tokens`) and as the client sent it to other OpenAI-compatible servers, unless
  `Ket.AI.ParamCorrections.shape/3` (learned, saved, catalog, provider settings) names the field; it also drops
  params and replaces `reasoning_effort`. `heal/4` is the one-shot self-heal of a 400 `unsupported_parameter` /
  `unsupported_value` (off with `settings.auto_correct_params: false`); what it learns is sent first from then on, by
  every caller of `build/3`, and saved on the provider once the retry succeeds (`Ket.AI.Adapter.healed/2`).
  """
  @behaviour Ket.AI.Adapter

  alias Ket.AI.{Adapter, Catalog, Formats, ParamCorrections, PromptCache}
  alias Ket.AI.Router.Health

  @max_keys ["max_tokens", "max_completion_tokens"]
  # sampling params some models (reasoning models) reject; dropped by the self-heal, never under strict-params
  @droppable ["temperature", "top_p"]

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
  def formats(p, :chat, _model) do
    s = p.settings || %{}

    case s["upstream_api"] do
      "responses" -> [:oa_resp]
      "chat" -> [:oa_chat | only(s["supports_responses"] == true, :oa_resp)]
      # OpenAI's own API serves /responses
      _ -> [:oa_chat | only(s["supports_responses"] == true or official?(p), :oa_resp)]
    end
  end

  def formats(p, kind, _model), do: kind_formats(kind, p.settings)

  @doc """
  The chat formats for one request (04 §5.1, as built): with `upstream_api` `auto` (or unset), an `oa_chat` request
  carrying tools and a `reasoning_effort` other than `none` goes to an official OpenAI host as `oa_resp` (translated),
  since chat completions refuse function tools with reasoning there. Otherwise `formats` unchanged.
  """
  @spec request_formats(map(), atom(), map() | term(), [atom()]) :: [atom()]
  def request_formats(p, :oa_chat, %{} = body, formats) do
    if (p.settings || %{})["upstream_api"] in [nil, "auto"] and official?(p) and
         :oa_resp in formats and
         tools_with_reasoning?(body),
       do: formats -- [:oa_chat],
       else: formats
  end

  def request_formats(_p, _ingress, _body, formats), do: formats

  defp tools_with_reasoning?(b) do
    match?([_ | _], b["tools"]) and b["reasoning_effort"] not in [nil, "none"]
  end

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
    a = shape(p, a)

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

  # --- params (04 §5.3) ---------------------------------------------------------------------------------------------

  # `ParamCorrections.shape/3`: the drops and the reasoning_effort (never under strict-params), then the output-cap
  # field (its, else `max_completion_tokens` on api.openai.com)
  defp shape(p, %{format: f, body: %{} = b} = a) when f in [:oa_chat, :oa_resp] do
    s = ParamCorrections.shape(p, a.upstream_model, catalog(p, a))
    b = if a.strict_params, do: b, else: Map.drop(b, s.drop)

    # a chat body with tools and no effort gets it too: the model's default effort is what OpenAI refused
    b =
      if s.effort != nil and not a.strict_params and
           (is_map_key(b, "reasoning_effort") or (f == :oa_chat and match?([_ | _], b["tools"]))),
         do: Map.put(b, "reasoning_effort", s.effort),
         else: b

    b = if f == :oa_chat, do: max_field(b, s.max || official_max(p)), else: b
    %{a | body: b}
  end

  defp shape(_p, a), do: a

  defp catalog(p, a) do
    data = a.catalog || with(%{data: d} <- Catalog.entry(p, a.upstream_model), do: d)
    if is_map(data), do: data
  end

  defp official_max(p), do: if(official?(p), do: "max_completion_tokens")

  @doc "Whether `p` is OpenAI's own API (`api.openai.com`)."
  @spec official?(map()) :: boolean()
  def official?(%{api_type: :openai, base_url: url}) when is_binary(url),
    do: URI.parse(url).host == "api.openai.com"

  def official?(_p), do: false

  defp max_field(b, nil), do: b

  defp max_field(b, key) do
    case b[key] || Enum.find_value(@max_keys, &b[&1]) do
      nil -> b
      v -> b |> Map.drop(@max_keys) |> Map.put(key, v)
    end
  end

  @doc """
  The self-heal of 04 §5.3 (as built): an `openai` target's 400 whose error `code` is `unsupported_parameter` for
  `max_tokens` / `max_completion_tokens` (sent as the other) or `unsupported_parameter` / `unsupported_value` for
  `temperature` / `top_p` (dropped, never under strict-params), or any 400 naming `reasoning_effort` on chat
  completions (sent as `none` when the message asks for it, as with function tools on some OpenAI models, also when
  the body had none since the model's default effort is refused; else dropped; never under strict-params) gives `{:ok, attempt, warning}`: the caller retries
  once with it and sends the `ket-warning`. This node remembers the shape for the provider and model, so later
  requests go out right first; the attempt's `correction` is saved when the retry succeeds. Anything else (or a
  provider with `settings.auto_correct_params: false`) is `:error`.
  """
  @spec heal(map(), Ket.AI.Attempt.t(), pos_integer(), binary()) ::
          {:ok, Ket.AI.Attempt.t(), String.t()} | :error
  def heal(%{api_type: :openai} = p, %{format: f, body: %{} = b} = a, 400, resp_body)
      when f in [:oa_chat, :oa_resp] do
    with true <- ParamCorrections.heal?(p),
         %{code: code, param: param} = e <- Adapter.upstream_error(resp_body),
         {:ok, b, correction, warning} <- fix(code, param, b, f, a.strict_params, e.message) do
      Health.learn_param_shape(p.id, a.upstream_model, &ParamCorrections.merge(&1, correction))
      {:ok, %{a | body: b, correction: {correction, warning}}, warning}
    else
      _ -> :error
    end
  end

  def heal(_p, _a, _status, _body), do: :error

  defp fix("unsupported_parameter", param, b, :oa_chat, _strict, _msg)
       when param in @max_keys and is_map_key(b, param) do
    [other] = @max_keys -- [param]

    {:ok, b |> Map.delete(param) |> Map.put(other, b[param]), %{"max_tokens_param" => other},
     "params: #{param} sent as #{other} (the model rejects #{param})"}
  end

  defp fix(code, param, b, _f, false, _msg)
       when code in ["unsupported_parameter", "unsupported_value"] and param in @droppable and
              is_map_key(b, param) do
    {:ok, Map.delete(b, param), %{"drop_params" => [param]},
     "params: #{param} dropped (the model rejects it)"}
  end

  # "Function tools with reasoning_effort are not supported … set reasoning_effort to 'none'" (any code); also sent
  # when the body has no reasoning_effort at all (the model reasons by default, e.g. the fast agent on gpt-6-luna)
  defp fix(_code, "reasoning_effort", b, :oa_chat, false, msg) do
    e = b["reasoning_effort"]

    cond do
      e == "none" ->
        :error

      is_binary(msg) and msg =~ "'none'" ->
        {:ok, Map.put(b, "reasoning_effort", "none"), %{"force_reasoning_effort" => "none"},
         "params: reasoning_effort sent as none (the model refuses #{e || "its default effort"} here)"}

      e == nil ->
        :error

      true ->
        {:ok, Map.delete(b, "reasoning_effort"), %{"drop_params" => ["reasoning_effort"]},
         "params: reasoning_effort dropped (the model rejects it)"}
    end
  end

  defp fix(_code, _param, _b, _f, _strict, _msg), do: :error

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
