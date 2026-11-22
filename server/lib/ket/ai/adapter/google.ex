defmodule Ket.AI.Adapter.Google do
  @moduledoc """
  apiType `google` (04 §4.2): the native Gemini API (not its OpenAI-compatible endpoint, so thought signatures and
  cache control survive), `x-goog-api-key` auth. `base_url` is the host root
  (`https://generativelanguage.googleapis.com`; `/v1beta` is added unless the base ends with `/v1beta` or `/v1`).
  Chat is `gm_gen`: `…/models/<model>:generateContent`, streams `:streamGenerateContent?alt=sse`. The client's bytes
  are forwarded unchanged (the model is in the path, lever L1 of §19). Other kinds per §24.1: embeddings through
  `:batchEmbedContents`, images and STT through `:generateContent`, TTS through the Interactions API **[verify]**.
  """
  @behaviour Ket.AI.Adapter

  alias Ket.AI.Adapter
  alias Ket.AI.Adapter.Google.CacheManager

  @impl true
  def api_type, do: :google

  @impl true
  def formats(_p, kind, _model) do
    case kind do
      :chat -> [:gm_gen]
      :embedding -> [:gm_embed]
      :image -> [:gm_image]
      :tts -> [:gm_tts]
      :stt -> [:gm_stt]
      _ -> []
    end
  end

  @impl true
  def build(p, a, raw) do
    case action(a) do
      nil ->
        {:error, Ket.Error.new(:unsupported_feature, "#{p.slug} does not serve #{a.format}")}

      action ->
        base = if Adapter.versioned?(p.base_url, ["/v1beta", "/v1"]), do: "", else: "/v1beta"
        path = base <> "/models/" <> URI.encode(a.upstream_model) <> action
        Adapter.post(p, Adapter.join(p.base_url, path), [], body(a, raw), a.stream)
    end
  end

  defp action(%{format: :gm_gen, op: :count_tokens}), do: ":countTokens"
  defp action(%{format: :gm_gen, stream: true}), do: ":streamGenerateContent?alt=sse"
  defp action(%{format: f}) when f in [:gm_gen, :gm_image, :gm_stt], do: ":generateContent"
  defp action(%{format: :gm_embed}), do: ":batchEmbedContents"
  defp action(%{format: :gm_tts}), do: ":interactions"
  defp action(_), do: nil

  # Gemini bodies carry no model: decoded ones (other kinds, built by #140+) are encoded as they are
  defp body(%{body: body}, _raw) when is_map(body), do: body
  defp body(_a, raw), do: raw

  @impl true
  def classify_error(status, headers, body), do: Adapter.classify(status, headers, body)

  # implicit caching on 2.5+; explicit `cachedContents` resources for listed models (04 §8.6, CacheManager)
  @impl true
  def cache_profile(p, model),
    do: %{
      mode: if(CacheManager.explicit?(p, model), do: :explicit, else: :implicit),
      markers: false,
      explicit_resource: true,
      cache_min_tokens: CacheManager.min_tokens(p),
      prompt_cache_key: false
    }

  @impl true
  def health_probe(p), do: Adapter.probe(p)
end
