defmodule Ket.AI.Router.Sticky do
  @moduledoc """
  Sticky provider routing (04 §8.4), OpenRouter's key and activation rules with stateless placement.

    * `key/3`: `session_id` (body, ≤ 256 bytes) > `x-session-id` > `ket-conversation-id` (headers) → `{:explicit, k}`;
      else a cache key the client chose → `{:cache_key, k}`: the `ket-cache-key` header, the body's
      `prompt_cache_key`, or (Anthropic) the hash of the prompt through its first `cache_control` breakpoint (tools,
      system, messages); else `sha256(canonical first system|developer message ‖ canonical first non-system
      message)` → `{:hash, k}`. Canonical = the JSON of that one message with sorted keys. A cache key outranks the
      history hash (owner item 3i): requests that share a cached prefix belong on one target even when they are
      different conversations. Gemini bodies are not decoded on the hot path (§19 L1), so they only get explicit keys.
    * `active?/2`: an explicit key from the first request; a derived key only after a cache hit for it was seen on
      this node (`warm/2`, kept 60 min, refreshed on use).
    * `eligible?/2`: the target's cache read is cheaper than its input (`settings.prices`; with no prices, any
      built-in apiType target, since they all cache) and the request set no `provider.order` / `ket-route`, and the
      alias has `sticky: true`.
    * `pick/2`: the target maximizing the weighted rendezvous score `-weight / ln(u)`, `u = hash_unit(key ‖ id)`:
      every node agrees with no shared state, traffic still follows weights, and a target leaving moves only its keys.
    * `order/3` puts the sticky target first when it is healthy, else keeps the normal order and reports
      `cache_reset_reason: "sticky_unhealthy"`. A continuing conversation (`last:` its previous turn's
      `{prv_id, upstream_model}`, owner item 3i) goes to that same target whenever it is still a candidate,
      eligible and healthy, with no warm-up: the provider's prompt cache holds its history. New conversations keep
      the weighted order (or the rendezvous pick once their key is warm).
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
      explicit -> {:explicit, explicit}
      k = cache_key(format, body, headers) -> {:cache_key, k}
      h = is_map(body) && hash(format, body) -> {:hash, h}
      true -> nil
    end
  end

  # a cache key the client chose: the header, the body's prompt_cache_key, an Anthropic breakpoint
  defp cache_key(format, body, headers) do
    h = header(headers, "ket-cache-key")

    cond do
      is_binary(h) and byte_size(h) in 1..@max_explicit ->
        h

      not is_map(body) ->
        nil

      is_binary(body["prompt_cache_key"]) and body["prompt_cache_key"] != "" ->
        body["prompt_cache_key"]

      true ->
        breakpoint(format, body)
    end
  end

  # Anthropic: the prompt through its first cache_control marker, in cache order (tools, system, messages)
  defp breakpoint(:an_msg, body) do
    parts =
      list(body["tools"]) ++
        system_blocks(body["system"]) ++ Enum.flat_map(list(body["messages"]), &message_parts/1)

    case Enum.find_index(parts, &marked?/1) do
      nil -> nil
      i -> :crypto.hash(:sha256, ["bp:", canonical(Enum.take(parts, i + 1))])
    end
  end

  defp breakpoint(_format, _body), do: nil

  defp list(l) when is_list(l), do: l
  defp list(_), do: []

  defp system_blocks(l) when is_list(l), do: l
  defp system_blocks(s) when is_binary(s) and s != "", do: [%{"type" => "text", "text" => s}]
  defp system_blocks(_), do: []

  # a message's content blocks, each tagged with its role so a marker splits the history between messages
  defp message_parts(%{"content" => c} = m) when is_list(c),
    do: Enum.map(c, &%{"role" => m["role"], "block" => &1})

  defp message_parts(m) when is_map(m), do: [m]
  defp message_parts(_), do: []

  defp marked?(%{"cache_control" => %{}}), do: true
  defp marked?(%{"block" => %{"cache_control" => %{}}}), do: true
  defp marked?(_), do: false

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
      alias_sticky?(t) and cheaper_read?(t)
  end

  # the target's alias setting (`sticky`, default on); direct targets have none
  defp alias_sticky?(%{mapping: %{sticky: false}}), do: false
  defp alias_sticky?(_t), do: true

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

    case previous(targets, opts) do
      nil ->
        keyed(targets, env_id, key, opts, none)

      t ->
        if Keyword.get(opts, :healthy?, fn _ -> true end).(t),
          do: {[t | List.delete(targets, t)], %{none | sticky: true}},
          else: {targets, %{none | cache_reset_reason: "sticky_unhealthy"}}
    end
  end

  # the conversation's previous target, when it is still one of this request's candidates and may be sticky
  defp previous(targets, opts) do
    with {p, m} <- opts[:last],
         %{} = t <- Enum.find(targets, &(&1.provider.id == p and &1.upstream_model == m)),
         true <- eligible?(t, opts) do
      t
    else
      _ -> nil
    end
  end

  defp keyed(targets, env_id, key, opts, none) do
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
