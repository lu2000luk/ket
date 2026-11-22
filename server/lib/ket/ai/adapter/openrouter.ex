defmodule Ket.AI.Adapter.OpenRouter do
  @moduledoc """
  apiType `openrouter` (04 §4.2): `base_url` `https://openrouter.ai/api/v1`, Bearer auth. Chat is served natively as
  `oa_chat`, `oa_resp` and `an_msg` (OpenRouter's Anthropic-compatible `/messages`; **[verify]** by the live smoke),
  and every kind of §24.1 (decisions at `/api/alpha/decisions` on the base URL's origin).

  The body is the client's with `model` patched, usage forced on for chat streams, the client's `provider{}`
  preferences removed (Ket routes) unless the alias target sets `forward_provider_prefs`, and `session_id` set from
  `ket-conversation-id` when the client did not send one, so OpenRouter's own sticky routing works. Its
  `usage.cost` is the authoritative upstream cost (`Ket.AI.Usage`).
  """
  @behaviour Ket.AI.Adapter

  alias Ket.AI.Adapter
  alias Ket.AI.Adapter.OpenAI

  @paths %{
    oa_chat: "/chat/completions",
    oa_resp: "/responses",
    an_msg: "/messages",
    oa_embed: "/embeddings",
    rerank: "/rerank",
    oa_image: "/images/generations",
    oa_video: "/videos",
    oa_speech: "/audio/speech",
    or_stt: "/audio/transcriptions"
  }

  @impl true
  def api_type, do: :openrouter

  @impl true
  def formats(_p, kind, _model) do
    case kind do
      :chat -> [:oa_chat, :oa_resp, :an_msg]
      :embedding -> [:oa_embed]
      :rerank -> [:rerank]
      :image -> [:oa_image]
      :video -> [:oa_video]
      :tts -> [:oa_speech]
      :stt -> [:or_stt]
      :decision -> [:or_decision]
      _ -> []
    end
  end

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

  def build(p, a, raw) do
    a = if is_map(a.body), do: %{a | body: patch(a.body, a)}, else: a
    OpenAI.build(p, a, raw, @paths)
  end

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
