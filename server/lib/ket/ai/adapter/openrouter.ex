defmodule Ket.AI.Adapter.OpenRouter do
  @moduledoc """
  apiType `openrouter` (04 §4.2): `base_url` `https://openrouter.ai/api/v1`, Bearer auth. Chat is served natively as
  `oa_chat`, `oa_resp` and `an_msg` (OpenRouter's Anthropic-compatible `/messages`; **[verify]** by the live smoke),
  and every kind of §24.1 (decisions at `/api/alpha/decisions` on the base URL's origin).

  The body is the client's with `model` patched, usage forced on for chat streams, the client's `provider{}`
  preferences removed (Ket routes) unless the alias target sets `forward_provider_prefs`, and `session_id` set from
  `ket-conversation-id` when the client did not send one, so OpenRouter's own sticky routing works. Its
  `usage.cost` is the authoritative upstream cost (`Ket.AI.Usage`).

  Images (04 §24.3): `/images/generations` passthrough **[verify path]**; with the provider setting
  `image_route: "chat"` they are translated to chat completions with `modalities: ["image", "text"]` (OpenRouter's
  documented image output) and the answer's `message.images` data URLs come back as `b64_json`.
  """
  @behaviour Ket.AI.Adapter

  alias Ket.AI.Adapter
  alias Ket.AI.Adapter.OpenAI
  alias Ket.AI.Usage

  @paths %{
    oa_chat: "/chat/completions",
    oa_resp: "/responses",
    an_msg: "/messages",
    oa_embed: "/embeddings",
    rerank: "/rerank",
    oa_image: "/images/generations",
    or_image: "/chat/completions",
    oa_video: "/videos",
    oa_speech: "/audio/speech",
    or_stt: "/audio/transcriptions"
  }

  @impl true
  def api_type, do: :openrouter

  @formats %{
    chat: [:oa_chat, :oa_resp, :an_msg],
    embedding: [:oa_embed],
    rerank: [:rerank],
    video: [:oa_video],
    tts: [:oa_speech],
    stt: [:or_stt],
    decision: [:or_decision]
  }

  @impl true
  def formats(p, :image, _model),
    do: if(p.settings["image_route"] == "chat", do: [:or_image], else: [:oa_image])

  def formats(_p, kind, _model), do: Map.get(@formats, kind, [])

  @impl true
  def build(p, %{format: :or_decision} = a, raw) do
    uri = URI.parse(p.base_url)
    origin = URI.to_string(%URI{scheme: uri.scheme, host: uri.host, port: uri.port})
    # `<prefix>/api/v1` maps to `<prefix>/api/alpha/decisions` (a gateway in front keeps its path)
    path = String.trim_trailing(uri.path || "", "/")

    prefix =
      if String.ends_with?(path, "/api/v1"),
        do: String.replace_suffix(path, "/api/v1", ""),
        else: ""

    body = if is_map(a.body), do: a.body |> patch(a) |> Adapter.with_model(a), else: raw
    Adapter.post(p, origin <> prefix <> "/api/alpha/decisions", [], body, false)
  end

  def build(p, %{format: :or_image} = a, raw),
    do: OpenAI.build(p, %{a | body: image_request(a.body, a.op)}, raw, @paths)

  # transcriptions go as JSON with the file base64-encoded (04 §24.6)
  def build(p, %{format: :or_stt} = a, raw),
    do: OpenAI.build(p, %{a | body: Adapter.transcription_json(a.body)}, raw, @paths)

  def build(p, a, raw) do
    a = if is_map(a.body), do: %{a | body: patch(a.body, a)}, else: a
    OpenAI.build(p, a, raw, @paths)
  end

  # one image per call (the proxy repeats it for `n > 1`); `size` becomes `image_config.aspect_ratio`
  # edits and variations send the input images as `image_url` data URLs (04 §25.6)
  defp image_request(b, op) do
    content =
      if op in [:edit, :variation],
        do: [%{"type" => "text", "text" => Adapter.image_prompt(b, op)} | image_parts(b["image"])],
        else: b["prompt"]

    req = %{
      "messages" => [%{"role" => "user", "content" => content}],
      "modalities" => ["image", "text"]
    }

    req = if is_binary(b["user"]), do: Map.put(req, "user", b["user"]), else: req

    case Adapter.aspect_ratio(b["size"]) do
      nil -> req
      r -> Map.put(req, "image_config", %{"aspect_ratio" => r})
    end
  end

  defp image_parts(images) do
    for i <- List.wrap(images) do
      url = "data:#{i["content_type"]};base64," <> Base.encode64(i["data"])
      %{"type" => "image_url", "image_url" => %{"url" => url}}
    end
  end

  @doc """
  Chat completions answers with `message.images` (one per call) as one OpenAI images answer: each
  `data:<mime>;base64,` URL becomes `{b64_json}` (the message text as `revised_prompt`); usage and `cost` summed.
  """
  @spec images_response([binary()], map()) :: {binary(), boolean()}
  def images_response(bodies, ctx),
    do: bodies |> Enum.map(&image_result/1) |> Adapter.images_body(ctx)

  defp image_result(body) do
    doc =
      case Usage.decode(body) do
        %{} = d -> d
        _ -> %{}
      end

    msg = image_message(doc)

    %{
      images: data_images(msg["images"]),
      text: if(is_binary(msg["content"]), do: msg["content"], else: ""),
      usage: image_usage(doc["usage"])
    }
  end

  defp image_message(%{"choices" => [%{"message" => %{} = m} | _]}), do: m
  defp image_message(_), do: %{}

  defp data_images(images) do
    for %{"image_url" => %{"url" => "data:" <> rest}} <- List.wrap(images),
        [meta, b64] <- [String.split(rest, ",", parts: 2)],
        do: {meta |> String.split(";") |> hd(), b64}
  end

  defp image_usage(%{} = u), do: {u["prompt_tokens"], u["completion_tokens"], u["cost"]}
  defp image_usage(_), do: nil

  defp patch(body, a) do
    body = if a.forward_provider_prefs, do: body, else: Map.delete(body, "provider")

    if is_binary(a.conversation_id) and not is_binary(body["session_id"]),
      do: Map.put(body, "session_id", a.conversation_id),
      else: body
  end

  @impl true
  def classify_error(status, headers, body), do: Adapter.classify(status, headers, body)

  # OpenRouter forwards `cache_control` content parts to providers that need markers and caches the rest itself
  @impl true
  def cache_profile(_p, _model), do: %{mode: :markers, markers: true, prompt_cache_key: true}

  @impl true
  def health_probe(p), do: Adapter.probe(p)
end
