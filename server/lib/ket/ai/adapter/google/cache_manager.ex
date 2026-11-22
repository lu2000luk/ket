defmodule Ket.AI.Adapter.Google.CacheManager do
  @moduledoc """
  Gemini explicit prompt cache (04 §8.6): when a translated request carries cache markers and targets a Gemini model
  with `cache_mode: explicit` (listed in the provider's `settings.explicit_cache_models`, by id prefix), the prefix up
  to the **last** marker (`systemInstruction`, `tools`, `toolConfig` and the first `upto` `contents`) becomes a
  `cachedContents` resource and the request references it.

    * key `{prv_id, model, sha256(canonical prefix)}` (provider and model in the key, owner rule)
    * hit (kept 4 min 30 s) → the prefix is replaced with `cachedContent: <name>`
    * miss → `POST …/cachedContents` (ttl `300s`) synchronously, only when the prefix is at least
      `settings.cache_min_tokens` (default 1024, estimated as bytes / 4); concurrent misses of one key make one
      create (Cachex `fetch/3`). A failed create sends the request as it is.
    * the TTL is never extended (OpenRouter: "the 5-minute TTL does not update").

  Called by the translator (#74) for OA/AN ingress; native Gemini clients send `cachedContent` themselves.
  """
  alias Ket.AI.{Adapter, PromptCache, Relay, Usage}
  alias Ket.AI.Router.Sticky

  @keep_ms 270_000
  @default_min 1024
  @create_ms 30_000

  @type status :: :off | :hit | :created | :too_small | :failed

  @doc "Whether `model` on `provider` uses explicit caching."
  @spec explicit?(map(), String.t()) :: boolean()
  def explicit?(p, model) do
    case p.settings["explicit_cache_models"] do
      l when is_list(l) -> Enum.any?(l, &String.starts_with?(model, &1))
      _ -> false
    end
  end

  @doc "The minimum prefix size in tokens."
  def min_tokens(p) do
    case p.settings["cache_min_tokens"] do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_min
    end
  end

  @doc """
  `{body, status}`: `body` (a decoded `generateContent` request) with its first `upto` contents and its system
  instruction and tools served from an explicit cache when possible.
  """
  @spec apply(map(), String.t(), map(), non_neg_integer() | nil) :: {map(), status()}
  def apply(p, model, body, upto) do
    contents = if is_list(body["contents"]), do: body["contents"], else: []

    if upto in [nil, 0] or upto > length(contents) or not explicit?(p, model) do
      {body, :off}
    else
      prefix =
        body
        |> Map.take(["systemInstruction", "tools", "toolConfig"])
        |> Map.put("contents", Enum.take(contents, upto))

      bytes = IO.iodata_to_binary(Sticky.canonical(prefix))

      if div(byte_size(bytes), 4) < min_tokens(p) do
        {body, :too_small}
      else
        key = {:gm, p.id, model, :crypto.hash(:sha256, bytes)}
        cached(p, model, body, contents, upto, prefix, key)
      end
    end
  end

  defp cached(p, model, body, contents, upto, prefix, key) do
    result =
      Cachex.fetch(PromptCache.cache(), key, fn _ ->
        case create(p, model, prefix) do
          {:ok, name} -> {:commit, {:created, name}, expire: @keep_ms}
          :error -> {:ignore, :failed}
        end
      end)

    case result do
      {:ok, {_, name}} -> {replace(body, contents, upto, name), :hit}
      {:commit, {:created, name}} -> {replace(body, contents, upto, name), :created}
      _ -> {body, :failed}
    end
  end

  defp replace(body, contents, upto, name) do
    body
    |> Map.drop(["systemInstruction", "tools", "toolConfig"])
    |> Map.put("contents", Enum.drop(contents, upto))
    |> Map.put("cachedContent", name)
  end

  defp create(p, model, prefix) do
    base = if Adapter.versioned?(p.base_url, ["/v1beta", "/v1"]), do: "", else: "/v1beta"
    body = Map.merge(prefix, %{"model" => "models/" <> model, "ttl" => "300s"})

    {:ok, req} =
      Adapter.post(p, Adapter.join(p.base_url, base <> "/cachedContents"), [], body, false)

    with {:ok, %{status: s} = r} when s in 200..299 <- Relay.open(req, ttfb_ms: @create_ms),
         {:ok, bin} <- Relay.read_body(r, 1_048_576, @create_ms),
         %{"name" => name} when is_binary(name) <- Usage.decode(bin) do
      {:ok, name}
    else
      {:ok, %Relay{} = r} ->
        _ = Relay.read_body(r, 1_048_576, @create_ms)
        :error

      _ ->
        :error
    end
  end
end
