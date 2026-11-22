defmodule Ket.AI.Adapter.Anthropic do
  @moduledoc """
  apiType `anthropic` (04 §4.2): Anthropic Messages (`an_msg`) only, `x-api-key` plus `anthropic-version` (the
  provider's `settings.api_version`, default `2023-06-01`). `base_url` is the host root (`https://api.anthropic.com`;
  `/v1` is added unless the base already ends with it, so Bedrock Mantle style bases work too). On passthrough the
  client's `anthropic-version` and `anthropic-beta` headers are forwarded and win over the default version.
  `count_tokens` goes to `/v1/messages/count_tokens`. 529 (overloaded) is a fallback.
  """
  @behaviour Ket.AI.Adapter

  alias Ket.AI.Adapter

  @impl true
  def api_type, do: :anthropic

  @impl true
  def formats(_p, :chat, _model), do: [:an_msg]
  def formats(_p, _kind, _model), do: []

  @impl true
  def build(p, %{format: :an_msg} = a, _raw) do
    base = if Adapter.versioned?(p.base_url, ["/v1"]), do: "", else: "/v1"
    path = base <> if(a.op == :count_tokens, do: "/messages/count_tokens", else: "/messages")
    body = Adapter.with_model(a.body || %{}, a)
    client = Adapter.forward(a.client_headers, ["anthropic-version", "anthropic-beta"])

    # the client's version replaces the provider default (but never a static header the admin set)
    p =
      if List.keymember?(client, "anthropic-version", 0) and
           not Map.has_key?(downcased(p.headers), "anthropic-version"),
         do: %{p | settings: Map.put(p.settings, "api_version", client_version(client))},
         else: p

    Adapter.post(
      p,
      Adapter.join(p.base_url, path),
      List.keydelete(client, "anthropic-version", 0),
      body,
      a.stream
    )
  end

  def build(p, a, _raw),
    do: {:error, Ket.Error.new(:unsupported_feature, "#{p.slug} does not serve #{a.format}")}

  defp client_version(client), do: client |> List.keyfind("anthropic-version", 0) |> elem(1)
  defp downcased(headers), do: Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)

  @impl true
  def classify_error(status, headers, body), do: Adapter.classify(status, headers, body)

  # explicit `cache_control` breakpoints, at most 4, TTL 5 min or 1 h (04 §8.3)
  @impl true
  def cache_profile(_p, _model),
    do: %{
      mode: :markers,
      markers: true,
      max_breakpoints: 4,
      ttls: [:m5, :h1],
      prompt_cache_key: false
    }

  @impl true
  def health_probe(p), do: Adapter.probe(p)
end
