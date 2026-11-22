defmodule Ket.AI.Router.Sticky do
  @moduledoc """
  Sticky provider routing (04 §8.4), OpenRouter's key and activation rules with stateless placement.

    * `key/3`: `session_id` (body, ≤ 256 bytes) > `x-session-id` > `ket-conversation-id` (headers) → `{:explicit, k}`;
      else `sha256(canonical first system|developer message ‖ canonical first non-system message)` → `{:hash, k}`;
      else `prompt_cache_key` → `{:cache_key, k}`. Canonical = the JSON of that one message with sorted keys.
      Gemini bodies are not decoded on the hot path (§19 L1), so they only get explicit keys.
    * `active?/2`: an explicit key from the first request; a derived key only after a cache hit for it was seen on
      this node (`warm/2`, kept 60 min, refreshed on use).
    * `eligible?/2`: the target's cache read is cheaper than its input (`settings.prices`; with no prices, any
      built-in apiType target, since they all cache) and the request set no `provider.order` / `ket-route`, and the
      alias has `sticky: true`.
    * `pick/2`: the target maximizing the weighted rendezvous score `-weight / ln(u)`, `u = hash_unit(key ‖ id)`:
      every node agrees with no shared state, traffic still follows weights, and a target leaving moves only its keys.
    * `order/3` puts the sticky target first when it is healthy, else keeps the normal order and reports
      `cache_reset_reason: "sticky_unhealthy"`.
    * `prompt_cache_key/4`: the auto OpenAI `prompt_cache_key` of §8.3, `base32(sha256(env_id ‖ key))[0..31]`, with
      `-<n>` (`n = phash2(conversation_id, ceil(rpm / 15))`, `rpm` of the previous minute; random without a
      conversation id) above 15 requests per minute on one derived key, for providers with `auto_key?/1`.

  As built (Milestone D, #77): aliases (#75) and the router (#76) are not there yet, so the proxy calls `order/3` on
  the resolved targets (one for a direct model) and the alias `sticky` / `auto_cache_key` flags default to on.
  shortcut: request rates per key are counted per node, so `n` grows only with the rate one node sees.
  """
  alias Ket.AI.{Adapter, Cost, PromptCache}

  @warm_ms 3_600_000
  @max_explicit 256
  @per_key_rpm 15

  @type key :: {:explicit | :hash | :cache_key, binary()}

  @doc "The sticky key of a request (`body` decoded, nil for Gemini; `headers` lowercased), or nil."
  @spec key(atom(), map() | nil, [{String.t(), String.t()}]) :: key() | nil
  def key(format, body, headers) do
    explicit =
      [
        is_map(body) && body["session_id"],
        header(headers, "x-session-id"),
        header(headers, "ket-conversation-id")
      ]
      |> Enum.find(&(is_binary(&1) and byte_size(&1) in 1..@max_explicit))

    cond do
      explicit ->
        {:explicit, explicit}

      not is_map(body) ->
        nil

      h = hash(format, body) ->
        {:hash, h}

      is_binary(body["prompt_cache_key"]) and body["prompt_cache_key"] != "" ->
        {:cache_key, body["prompt_cache_key"]}

      true ->
        nil
    end
  end

  defp header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

  defp hash(format, body) do
    case first_messages(format, body) do
      {nil, nil} -> nil
      {sys, first} -> :crypto.hash(:sha256, [canonical(sys), canonical(first)])
    end
  end

  @system ["system", "developer"]

  defp first_messages(:an_msg, body) do
    sys = if body["system"] in [nil, :null, ""], do: nil, else: %{"system" => body["system"]}
    {sys, first(body["messages"])}
  end

  defp first_messages(:oa_resp, body) do
    items =
      case body["input"] do
        s when is_binary(s) -> [%{"role" => "user", "content" => s}]
        l when is_list(l) -> l
        _ -> []
      end

    sys =
      if is_binary(body["instructions"]),
        do: %{"role" => "system", "content" => body["instructions"]},
        else: Enum.find(items, &system?/1)

    {sys, Enum.find(items, &(is_map(&1) and not system?(&1)))}
  end

  defp first_messages(_oa_chat, body) do
    msgs = if is_list(body["messages"]), do: body["messages"], else: []
    {Enum.find(msgs, &system?/1), Enum.find(msgs, &(is_map(&1) and not system?(&1)))}
  end

  defp first([m | _]) when is_map(m), do: m
  defp first(_), do: nil

  defp system?(%{"role" => r}), do: r in @system
  defp system?(_), do: false

  @doc "JSON with object keys sorted (the canonical bytes of §8.4); `nil` is empty."
  @spec canonical(term()) :: iodata()
  def canonical(nil), do: ""
  def canonical(term), do: :json.encode(term, &encoder/2)

  defp encoder(m, enc) when is_map(m),
    do: :json.encode_key_value_list(Enum.sort(Map.to_list(m)), enc)

  defp encoder(other, enc), do: :json.encode_value(other, enc)

  # --- activation -------------------------------------------------------------------------------------------------

  @doc "Whether stickiness applies to `key` in `env_id` now."
  @spec active?(String.t(), key() | nil) :: boolean()
  def active?(_env_id, nil), do: false
  def active?(_env_id, {:explicit, _}), do: true

  def active?(env_id, {_, k}) do
    case Cachex.get(PromptCache.cache(), {:warm, env_id, k}) do
      {:ok, true} ->
        Cachex.expire(PromptCache.cache(), {:warm, env_id, k}, @warm_ms)
        true

      _ ->
        false
    end
  end

  @doc "Records a cache hit for `key` (activates a derived key for 60 min)."
  @spec warm(String.t(), key() | nil) :: :ok
  def warm(_env_id, nil), do: :ok
  def warm(_env_id, {:explicit, _}), do: :ok

  def warm(env_id, {_, k}) do
    Cachex.put(PromptCache.cache(), {:warm, env_id, k}, true, expire: @warm_ms)
    :ok
  end

  # --- placement --------------------------------------------------------------------------------------------------

  @doc """
  Whether a target (`%{provider, upstream_model}`) may be picked sticky. `opts`: `route_pinned` (the request set
  `provider.order` or `ket-route`), `alias_sticky` (default true).
  """
  @spec eligible?(map(), keyword()) :: boolean()
  def eligible?(t, opts \\ []) do
    not Keyword.get(opts, :route_pinned, false) and Keyword.get(opts, :alias_sticky, true) and
      cheaper_read?(t)
  end

  defp cheaper_read?(t) do
    case Cost.prices(t.provider, t.upstream_model) do
      %{"price_input" => i, "price_cache_read" => r} -> r < i
      _ -> Adapter.module(t.provider) != :error
    end
  end

  @doc "The rendezvous pick among `targets` (each may carry `weight`, default 1) for key `k`."
  @spec pick([map()], binary()) :: map() | nil
  def pick([], _k), do: nil
  def pick(targets, k), do: Enum.max_by(targets, &score(&1, k))

  defp score(t, k) do
    w = Map.get(t, :weight, 1)
    # phash2 is stable across nodes and OTP releases; u in (0, 1)
    u = (:erlang.phash2({k, id(t)}, 4_294_967_295) + 1) / 4_294_967_297
    if w <= 0, do: -1.0e308, else: -w / :math.log(u)
  end

  defp id(t), do: t.provider.id <> "/" <> t.upstream_model

  @doc """
  `{targets, info}`: the targets with the sticky pick first when it applies. `info`: `sticky` (boolean),
  `cache_reset_reason` (nil or `"sticky_unhealthy"`). `opts`: `eligible?/2`'s plus `healthy?` (a predicate,
  default all healthy; #76's breakers plug in here).
  """
  @spec order([map()], String.t(), key() | nil, keyword()) :: {[map()], map()}
  def order(targets, env_id, key, opts \\ []) do
    none = %{sticky: false, cache_reset_reason: nil}

    with true <- active?(env_id, key),
         {_, k} = key,
         %{} = t <- pick(Enum.filter(targets, &eligible?(&1, opts)), k) do
      if Keyword.get(opts, :healthy?, fn _ -> true end).(t),
        do: {[t | List.delete(targets, t)], %{none | sticky: true}},
        else: {targets, %{none | cache_reset_reason: "sticky_unhealthy"}}
    else
      _ -> {targets, none}
    end
  end

  # --- auto prompt_cache_key --------------------------------------------------------------------------------------

  @doc """
  Whether the auto `prompt_cache_key` goes to provider `p`: its `settings.prompt_cache_key`, else true only for
  OpenRouter and `api.openai.com` (OpenAI-compatible upstreams often reject unknown body fields).
  """
  @spec auto_key?(map()) :: boolean()
  def auto_key?(p) do
    case p.settings["prompt_cache_key"] do
      b when is_boolean(b) -> b
      _ -> p.api_type == :openrouter or URI.parse(p.base_url).host == "api.openai.com"
    end
  end

  @doc """
  The auto `prompt_cache_key` for `key` in `env_id` (§8.3), counting this request toward the key's rate. The shard
  count comes from the previous full minute, so it is stable within a minute; explicit keys (one session) are never
  sharded or counted.
  """
  @spec prompt_cache_key(String.t(), key() | nil, String.t() | nil) :: String.t() | nil
  def prompt_cache_key(_env_id, nil, _conversation_id), do: nil

  def prompt_cache_key(env_id, {kind, k}, conversation_id) do
    base =
      :crypto.hash(:sha256, [env_id, 0, k])
      |> Base.encode32(case: :lower, padding: false)
      |> binary_part(0, 32)

    case kind != :explicit and shards(env_id, k) do
      n when is_integer(n) and n > 1 ->
        base <> "-" <> Integer.to_string(shard(conversation_id, n))

      _ ->
        base
    end
  end

  # one conversation stays on one shard; without a conversation id requests spread over the shards
  defp shard(conversation_id, n) when is_binary(conversation_id),
    do: :erlang.phash2(conversation_id, n)

  defp shard(_, n), do: :rand.uniform(n) - 1

  defp shards(env_id, k) do
    minute = div(System.system_time(:second), 60)
    cache = PromptCache.rpm_cache()
    key = {:rpm, env_id, k, minute}

    case Cachex.incr(cache, key, 1, default: 0) do
      {:ok, 1} -> Cachex.expire(cache, key, 120_000)
      _ -> :ok
    end

    case Cachex.get(cache, {:rpm, env_id, k, minute - 1}) do
      {:ok, n} when is_integer(n) -> ceil(n / @per_key_rpm)
      _ -> 1
    end
  end
end
