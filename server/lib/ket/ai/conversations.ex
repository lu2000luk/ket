defmodule Ket.AI.Conversations do
  @moduledoc """
  Conversation state (04 §9): identity, the hot entry at its `Ket.Shard` owner, the script view
  (`ctx.conversation`), conversation effects and overrides, the `ai.conversation.*` hooks after the response and on
  idle, and the `ai_conversations` reads of the Ops.

  Identity (§9.1, `identify/5`): an explicit key first (`session_id` in the body, then the `x-session-id` and
  `ket-conversation-id` headers, ≤ 256 bytes; a `cnv_` id names that conversation directly), else the derived hash
  of the first system/developer message and the first other message (canonical JSON, sorted keys), scoped to the
  user (`usr_` id) or else the key. Gemini bodies are not decoded for this, so they need an explicit key. The id is
  `Ket.ID.derive_conversation/2` of the env and the key hash (deterministic, so no minting round trip).

  State (§9.2): the shard key is `{env_id, {:cnv, cnv_id}}`; the entry lives in the owner's state under `:cnv`
  (persisted with the shard's own store). The request path reads it with `open/2` (one `Ket.Shard.read/3`, deadline
  `conversation_timeout_ms`, 5 ms; on timeout the request goes on with no overrides and `state: "timeout"`). Changes
  from sync hooks are casts (`persist/2`), counters after the response are a cast (`record/2`), Op changes are durable
  runs. Every change hands the owner's new entry to `Ket.AI.Conversations.Writer` (`ai_conversations`, 1 s batches).

  Effects (§9.3, `changes/2`): `ai.conversation.set_model` (alias slug, `mdl_` id, `<provider>/<model>` or a
  ModelRef; null clears; drops the `ket.auto` pin), `set_model_reasoning_effort` (a `ReasoningEffort` or null),
  `set_metadata` (≤ 50 keys) and `clear_overrides`.

  Storage (owner item 3i, 04 §9 as built): with "Store conversations" off (`Ket.AI.Settings`, a virtual key's
  `store_conversations`, or `ket-store-conversation: false`) a conversation is still identified (sticky routing,
  the prompt cache, the request rows' `conversation_id`), but its entry lives only in memory at the same shard owner
  (the volatile `:cm` field, so every node reads it; expiring after `conversation_idle_ms` idle, or earlier on idle
  eviction or a handoff): no `ai_conversations` row, no `shard_state`. Hooks see it (`stored: false`); their
  overrides last while it stays in memory; `ai.conversation.ended` never fires for it. `list/2` and `get/2` then read conversations derived from
  the request log (`Ket.AI.Observe.Read.conversations/3`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.AI.{Conversation, Hooks, Snapshot}
  alias Ket.AI.Conversations.Writer
  alias Ket.AI.Observe.Read
  alias Ket.{Error, Repo}
  alias Ket.Scripts.Dispatch
  alias Ket.Scripts.Dispatch.Registry
  alias Ket.Shard.Store.DB, as: ShardDB

  @efforts ~w(none minimal low medium high xhigh max)
  @max_explicit 256
  @max_meta 50
  @system ~w(system developer)
  @timeout_ms 5
  @idle_ms 1_800_000
  @pin_ttl_min 60

  @type ident :: %{
          id: String.t(),
          env_id: String.t(),
          key_hash: binary(),
          external_id: String.t() | nil,
          user_id: String.t() | nil,
          source: String.t()
        }

  @doc "Reasoning effort levels (03 §7 `ReasoningEffort`), lowest first."
  def efforts, do: @efforts

  # --- identity -----------------------------------------------------------------------------------------------------

  @doc """
  The conversation of a request: `body` decoded (nil for Gemini), `headers` lowercased, `user_id` the derived
  `usr_` id or nil, `key_id` the API key. nil when the request carries no explicit key and no messages to hash.
  """
  @spec identify(String.t(), atom(), map() | nil, list(), {String.t() | nil, String.t() | nil}) ::
          ident() | nil
  def identify(env_id, format, body, headers, {user_id, key_id}) do
    explicit =
      [
        is_map(body) && body["session_id"],
        header(headers, "x-session-id"),
        header(headers, "ket-conversation-id")
      ]
      |> Enum.find(&valid_key?/1)

    if explicit,
      do: explicit(env_id, explicit, user_id),
      else: implicit(env_id, format, body, headers, {user_id, user_id || key_id || ""})
  end

  defp implicit(env_id, format, body, headers, {user_id, scope}) do
    cache_key = header(headers, "ket-cache-key")

    cond do
      valid_key?(cache_key) ->
        keyed(env_id, cache_key, user_id, scope)

      d = history(env_id, format, body, user_id, scope) ->
        d

      is_map(body) and valid_key?(body["prompt_cache_key"]) ->
        keyed(env_id, body["prompt_cache_key"], user_id, scope)

      true ->
        nil
    end
  end

  defp history(env_id, format, body, user_id, scope) when format != :gm_gen and is_map(body),
    do: derived(env_id, first_messages(format, body), user_id, scope)

  defp history(_env_id, _format, _body, _user_id, _scope), do: nil

  defp derived(_env_id, {nil, nil}, _user_id, _scope), do: nil

  defp derived(env_id, {sys, first}, user_id, scope) do
    hash = :crypto.hash(:sha256, ["d:", scope, 0, canonical(sys), 0, canonical(first)])
    ident(env_id, hash, user_id, "history")
  end

  # a cache key the client chose (`ket-cache-key`, else the body's `prompt_cache_key` when there is no history to
  # hash), scoped like the derived hash: one app-wide key must not merge every user into one conversation
  defp keyed(env_id, k, user_id, scope),
    do: ident(env_id, :crypto.hash(:sha256, ["k:", scope, 0, k]), user_id, "cache_key")

  defp ident(env_id, hash, user_id, source),
    do: %{
      id: Ket.ID.derive_conversation(env_id, hash),
      env_id: env_id,
      key_hash: hash,
      external_id: nil,
      user_id: user_id,
      source: source
    }

  # headers may carry obs-text: a key that is not UTF-8 or holds NUL would fail the row insert and JSON encoding
  defp valid_key?(k),
    do:
      is_binary(k) and byte_size(k) in 1..@max_explicit and String.valid?(k) and
        not String.contains?(k, <<0>>)

  @doc "The conversation an Op names: a `cnv_` id, or the app's own id (as `ket-conversation-id` would)."
  @spec explicit(String.t(), String.t(), String.t() | nil) :: ident()
  def explicit(env_id, ref, user_id \\ nil) do
    hash = :crypto.hash(:sha256, ["e:", ref])

    {id, external} =
      case Ket.ID.decode(ref, "cnv") do
        {:ok, _} -> {ref, nil}
        :error -> {Ket.ID.derive_conversation(env_id, hash), ref}
      end

    %{
      id: id,
      env_id: env_id,
      key_hash: hash,
      external_id: external,
      user_id: user_id,
      source: "explicit"
    }
  end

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

  @doc """
  JSON with object keys sorted (the canonical bytes of 04 §8.4); `nil` is empty. `cache_control` keys are left out:
  clients move those markers to the latest turn, which would split the conversation.
  """
  @spec canonical(term()) :: iodata()
  def canonical(nil), do: ""
  def canonical(term), do: :json.encode(term, &encoder/2)

  defp encoder(m, enc) when is_map(m),
    do: :json.encode_key_value_list(Enum.sort(Map.to_list(Map.delete(m, "cache_control"))), enc)

  defp encoder(other, enc), do: :json.encode_value(other, enc)

  # --- request path -------------------------------------------------------------------------------------------------

  @doc """
  Reads the entry of `ident` at its owner: `ident` plus `entry` (a fresh one for a new conversation), `state`
  (`ok`, `new`, or `timeout` when the owner did not answer within `conversation_timeout_ms`) and `store`.
  `opts`: `store: false` reads the volatile entry instead (storage off), `now`.
  """
  @spec open(ident() | nil, keyword()) :: map() | nil
  def open(ident, opts \\ [])
  def open(nil, _opts), do: nil

  def open(ident, opts) do
    now = Keyword.get(opts, :now, now_ms())
    store = Keyword.get(opts, :store, true)

    timeout = cfg(:conversation_timeout_ms, @timeout_ms)
    found = if store, do: read(ident, timeout), else: mem_read(ident, timeout)

    {state, entry} =
      case found do
        {:ok, %{} = e} -> {"ok", e}
        {:ok, nil} -> {"new", new_entry(ident, now)}
        _ -> {"timeout", new_entry(ident, now)}
      end

    Map.merge(ident, %{entry: entry, state: state, store: store})
  end

  # --- volatile owner entry (storage off) -------------------------------------------------------------------------

  # the entry sits at the same shard owner under the volatile `:cm` (`Ket.Shard.State`): every node sees it, it is
  # never flushed (no `shard_state` row) and is dropped by idle eviction or a handoff
  defp mem_read(ident, timeout) do
    Ket.Shard.read(key(ident), {__MODULE__, :peek_mem, [now_ms()]}, timeout: timeout)
  catch
    _, _ -> :timeout
  end

  defp mem_update(conv, op, args),
    do: Ket.Shard.cast(key(conv), {__MODULE__, op, [ident(conv) | args] ++ [now_ms()]})

  @doc false
  def peek_mem(state, now), do: {{:ok, live_mem(state, now)}, state}

  defp live_mem(state, now) do
    case Map.get(state, :cm) do
      %{last_seen_ms: seen} = e -> if now - seen < cfg(:conversation_idle_ms, @idle_ms), do: e
      _ -> nil
    end
  end

  @doc false
  def change_mem(state, ident, changes, now) do
    e = put_changes(live_mem(state, now) || new_entry(ident, now), changes)
    {:ok, Map.put(state, :cm, %{e | last_seen_ms: now})}
  end

  @doc false
  def add_mem(state, ident, delta, now),
    do:
      {:ok,
       Map.put(
         state,
         :cm,
         counted(live_mem(state, now) || new_entry(ident, now), ident, delta, now)
       )}

  defp stored?(conv), do: Map.get(conv, :store, true) != false

  defp read(ident, timeout) do
    Ket.Shard.read(key(ident), {__MODULE__, :peek, []}, timeout: timeout)
  catch
    _, _ -> :timeout
  end

  @doc false
  def key(%{env_id: env, id: id}), do: {env, {:cnv, id}}

  defp new_entry(ident, now),
    do: %{
      id: ident.id,
      env_id: ident.env_id,
      key_hash: ident.key_hash,
      external_id: ident.external_id,
      user_id: ident.user_id,
      source: Map.get(ident, :source),
      cache_hits: 0,
      key_id: nil,
      alias_id: nil,
      provider: nil,
      first_seen_ms: now,
      last_seen_ms: now,
      turns: 0,
      messages: 0,
      tokens_in: 0,
      tokens_out: 0,
      cache_read: 0,
      cache_write: 0,
      cost_micros: 0,
      model_override: nil,
      effort_override: nil,
      params_override: %{},
      metadata: %{},
      auto_pin: nil,
      last_target: nil,
      last_message_id: nil,
      ended_ms: nil
    }

  @doc """
  Override changes of conversation `effects` (other effects are skipped), as entry fields. `aliases` (the snapshot's
  alias map) turns an alias slug into its `mdl_` id when it has one; a ModelRef's placeholder `$$ket:alias=<alias>`
  is kept as is (R-27: the router's stage 4b resolves it on every request, so a retargeted alias applies at once).
  """
  @spec changes([map()], map()) :: map()
  def changes(effects, aliases \\ %{}) do
    Enum.reduce(effects, %{}, fn e, acc -> fx_change(e["t"], e, acc, aliases) end)
  end

  defp fx_change("ai.conversation.set_model", e, acc, aliases) do
    case model_ref(Map.get(e, "model", e["v"])) do
      nil ->
        Map.put(acc, :model_override, nil)

      m ->
        id = with %{id: id} when is_binary(id) <- aliases[m], do: id
        Map.merge(acc, %{model_override: if(is_binary(id), do: id, else: m), auto_pin: nil})
    end
  end

  defp fx_change("ai.conversation.set_model_reasoning_effort", e, acc, _aliases) do
    case Map.get(e, "v", e["effort"]) do
      v when v in @efforts -> Map.put(acc, :effort_override, v)
      v when v in [nil, :null] -> Map.put(acc, :effort_override, nil)
      _ -> acc
    end
  end

  defp fx_change("ai.conversation.set_metadata", %{"key" => k} = e, acc, _aliases)
       when is_binary(k) and byte_size(k) in 1..100 do
    # scalars only: a map or list from a script would raise in to_string/1 on the request path
    case e["value"] do
      v when is_binary(v) or is_number(v) or is_boolean(v) ->
        v = v |> to_string() |> String.slice(0, 1_000)
        Map.update(acc, :metadata, %{k => v}, &Map.put(&1, k, v))

      _ ->
        acc
    end
  end

  defp fx_change("ai.conversation.clear_overrides", _e, acc, _aliases),
    do: Map.merge(acc, %{model_override: nil, effort_override: nil, params_override: %{}})

  defp fx_change(_t, _e, acc, _aliases), do: acc

  defp model_ref("raw:" <> direct), do: model_ref(direct)
  defp model_ref(s) when is_binary(s) and byte_size(s) in 1..512, do: s
  defp model_ref(%{"id" => "$$ket:alias=" <> _ = id}), do: model_ref(id)
  defp model_ref(%{"alias" => a}) when is_binary(a) and a != "", do: model_ref(a)
  defp model_ref(%{"id" => id}) when is_binary(id), do: model_ref(id)
  defp model_ref(_), do: nil

  @doc "The entry with `changes` applied (`metadata` is merged, at most #{@max_meta} keys)."
  @spec put_changes(map(), map()) :: map()
  def put_changes(entry, changes) do
    Enum.reduce(changes, entry, fn
      {:metadata, m}, e ->
        merged = Map.merge(e.metadata, m)
        %{e | metadata: if(map_size(merged) > @max_meta, do: e.metadata, else: merged)}

      {k, v}, e ->
        Map.put(e, k, v)
    end)
  end

  @doc "Sends override `changes` to the owner (fire and forget); `conv` with them applied locally."
  @spec persist(map(), map()) :: map()
  def persist(conv, changes) when changes == %{}, do: conv

  def persist(conv, changes) do
    if stored?(conv),
      do: Ket.Shard.cast(key(conv), {__MODULE__, :change, [ident(conv), changes, now_ms()]}),
      else: mem_update(conv, :change_mem, [changes])

    %{conv | entry: put_changes(conv.entry, changes)}
  end

  @doc """
  After the response (cast to the owner; its volatile entry with storage off): counters (`usage` normalized,
  `cost_micros`), `messages` (the request's conversation length), `target` (`{prv_id, upstream_model}`),
  `provider` (its slug), `key_id`, `alias_id`, `user_id` (the request's verified `usr_` id), `message_id`, and
  optional entry `changes`.
  """
  @spec record(map(), map()) :: :ok
  def record(conv, delta) do
    if stored?(conv) do
      Ket.Shard.cast(key(conv), {__MODULE__, :add, [ident(conv), delta, now_ms()]})
    else
      mem_update(conv, :add_mem, [delta])
    end
  end

  defp ident(conv), do: Map.take(conv, [:id, :env_id, :key_hash, :external_id, :user_id, :source])

  # --- owner ops (`Ket.Shard.run/3`) --------------------------------------------------------------------------------

  @doc false
  def peek(state), do: {{:ok, Map.get(state, :cnv)}, state}

  @doc false
  def change(state, ident, changes, now) do
    e = put_changes(Map.get(state, :cnv) || new_entry(ident, now), changes)
    Writer.put(row(e))
    {{:ok, e}, Map.put(state, :cnv, e)}
  end

  @doc false
  def add(state, ident, delta, now) do
    e = counted(Map.get(state, :cnv) || new_entry(ident, now), ident, delta, now)
    Writer.put(row(e))
    {:ok, Map.put(state, :cnv, e)}
  end

  # the entry after one response; entries persisted before 3i lack the routing fields
  defp counted(e, ident, delta, now) do
    e = Map.merge(%{source: nil, cache_hits: 0, key_id: nil, alias_id: nil, provider: nil}, e)
    u = delta[:usage] || %{}

    %{
      e
      | turns: e.turns + 1,
        messages: max(delta[:messages] || 0, e.messages),
        tokens_in: e.tokens_in + int(u[:input]),
        tokens_out: e.tokens_out + int(u[:output]),
        cache_read: e.cache_read + int(u[:cache_read]),
        cache_write: e.cache_write + int(u[:cache_write_5m]) + int(u[:cache_write_1h]),
        cost_micros: e.cost_micros + int(delta[:cost_micros]),
        last_seen_ms: max(now, e.last_seen_ms),
        last_target: delta[:target] || e.last_target,
        last_message_id: delta[:message_id] || e.last_message_id
    }
    |> Map.merge(routed(e, ident, delta, u))
    |> Map.put(:ended_ms, nil)
    |> put_changes(delta[:changes] || %{})
  end

  # who, how identified, where served and whether the turn read the prompt cache
  defp routed(e, ident, delta, u),
    do: %{
      user_id: e.user_id || delta[:user_id] || ident.user_id,
      source: e.source || Map.get(ident, :source),
      cache_hits: e.cache_hits + if(int(u[:cache_read]) > 0, do: 1, else: 0),
      provider: delta[:provider] || e.provider,
      key_id: delta[:key_id] || e.key_id,
      alias_id: Map.get(delta, :alias_id, e.alias_id)
    }

  defp int(n) when is_integer(n) and n > 0, do: n
  defp int(_), do: 0

  defp row(e),
    do:
      %{
        id: e.id,
        env_id: e.env_id,
        key_hash: e.key_hash,
        external_id: e.external_id,
        user_id: e.user_id,
        model_override: e.model_override,
        effort_override: e.effort_override,
        params_override: e.params_override,
        metadata: e.metadata,
        turns: e.turns,
        messages: e.messages,
        tokens_in: e.tokens_in,
        tokens_out: e.tokens_out,
        cache_read: e.cache_read,
        cache_write: e.cache_write,
        cost_micros: e.cost_micros,
        first_seen_at: dt(e.first_seen_ms),
        last_seen_at: dt(e.last_seen_ms),
        ended_at: Map.get(e, :ended_ms) && dt(e.ended_ms)
      }
      |> Map.merge(routing(e))

  # how the conversation was identified and the target it is pinned to (its last turn's)
  defp routing(e) do
    {prv, model} = e.last_target || {nil, nil}

    %{
      identified_by: Map.get(e, :source),
      provider_id: id_or_nil(prv, "prv"),
      provider: Map.get(e, :provider),
      upstream_model: model,
      key_id: id_or_nil(Map.get(e, :key_id), "key"),
      alias_id: id_or_nil(Map.get(e, :alias_id), "mdl"),
      cache_hits: Map.get(e, :cache_hits, 0)
    }
  end

  # a reserved alias has no `mdl_` row: a value that is not an id of its kind would fail the row's insert
  defp id_or_nil(v, prefix) when is_binary(v) do
    case Ket.ID.decode(v, prefix) do
      {:ok, _} -> v
      _ -> nil
    end
  end

  defp id_or_nil(_v, _prefix), do: nil

  defp dt(ms), do: DateTime.from_unix!(ms * 1000, :microsecond)

  # --- script view --------------------------------------------------------------------------------------------------

  @doc """
  `ctx.conversation` (03 §7 `Conversation`) of `conv` with `models` (the env's ModelRefs): `turns` includes this
  request, `usage` is cumulative up to the previous one (`extra` usage, normalized, adds this request's for the
  `.background` hooks).
  """
  @spec view(map() | nil, [map()], map() | nil) :: map() | nil
  def view(conv, models, extra \\ nil)
  def view(nil, _models, _extra), do: nil

  def view(conv, models, extra) do
    e = conv.entry
    u = extra || %{}
    tin = e.tokens_in + int(u[:input])
    tout = e.tokens_out + int(u[:output])
    cr = e.cache_read + int(u[:cache_read])
    cw = e.cache_write + int(u[:cache_write_5m]) + int(u[:cache_write_1h])

    %{
      "id" => conv.id,
      "externalId" => conv.external_id || e.external_id,
      "length" => Map.get(conv, :length, e.messages),
      "turns" => e.turns + 1,
      "usage" => %{
        "tokens" => tin + tout + cr + cw,
        "inputTokens" => tin,
        "outputTokens" => tout,
        "cacheReadTokens" => cr,
        "cacheWriteTokens" => cw,
        "costMicros" => e.cost_micros + int(u[:cost_micros]),
        "requests" => e.turns + if(extra, do: 1, else: 0)
      },
      "model" => model_view(e.model_override, models),
      "reasoningEffort" => e.effort_override,
      "metadata" => e.metadata,
      "startedAt" => e.first_seen_ms,
      "lastMessageAt" => e.last_seen_ms,
      "stored" => stored?(conv),
      "identifiedBy" => Map.get(conv, :source) || Map.get(e, :source)
    }
  end

  defp model_view(nil, _models), do: nil

  defp model_view(ref, models) do
    Enum.find(models, &(ref in [&1["alias"], &1["id"], &1["resolvedId"]])) ||
      case String.split(ref, "/", parts: 2) do
        [p, m] -> %{"alias" => nil, "id" => "raw:" <> ref, "provider" => p, "model" => m}
        _ -> nil
      end
  end

  # --- hooks after the response and on idle ---------------------------------------------------------------------------

  @background ~w(ai.conversation.started.background ai.conversation.newMessage.background)

  @doc "Whether `env_id` has a handler of any of `hooks`."
  @spec handled?(String.t(), [String.t()]) :: boolean()
  def handled?(env_id, hooks), do: Enum.any?(hooks, &(Registry.handlers(env_id, &1) != []))

  @doc "Whether `env_id` has a `.background` conversation hook (so the router keeps the ctx for `background/4`)."
  @spec background?(String.t()) :: boolean()
  def background?(env_id), do: handled?(env_id, @background)

  @doc """
  Runs the `.background` conversation hooks (`started` only for a new conversation) with `ctx` and this request's
  `usage` counted in `ctx.conversation.usage`; their conversation effects apply from the next request.
  """
  @spec background(map(), map(), map() | nil, keyword()) :: :ok
  def background(conv, ctx, usage, opts) do
    ctx = put_in(ctx["conversation"], view(conv, ctx["models"] || [], usage || %{}))

    hooks =
      if conv.state == "new", do: @background, else: ["ai.conversation.newMessage.background"]

    sink = fn effects -> persist(conv, changes(effects, opts[:aliases] || %{})) end

    for h <- hooks do
      Dispatch.run(conv.env_id, h, fn -> ctx end,
        trigger_id: opts[:rid],
        request_id: opts[:rid],
        user: conv.user_id,
        on_effects: sink
      )
    end

    :ok
  end

  @doc """
  `ai.conversation.ended` (03 §6.2): conversations idle for `conversation_idle_ms` (30 min) and not ended yet are
  marked ended (at most `limit` per call), and the hook runs for each one of an env that handles it, its
  conversation effects applying from the next request. A later request reopens the conversation.
  """
  @spec end_idle(keyword()) :: {:ok, non_neg_integer()}
  def end_idle(opts \\ []) do
    now = DateTime.utc_now()

    cutoff =
      DateTime.add(
        now,
        -Keyword.get(opts, :idle_ms, cfg(:conversation_idle_ms, @idle_ms)),
        :millisecond
      )

    rows =
      Repo.all(
        from c in Conversation,
          where: is_nil(c.ended_at) and c.last_seen_at < ^cutoff,
          order_by: [asc: c.last_seen_at],
          limit: ^Keyword.get(opts, :limit, 1_000)
      )

    cutoff_ms = DateTime.to_unix(cutoff, :millisecond)
    now_ms = DateTime.to_unix(now, :millisecond)

    {:ok, Enum.count(rows, &end_row(&1, cutoff_ms, now_ms))}
  end

  defp end_row(r, cutoff_ms, now_ms) do
    ident = %{
      id: r.id,
      env_id: r.env_id,
      key_hash: r.key_hash,
      external_id: r.external_id,
      user_id: r.user_id
    }

    # the owner decides: a request since the row was written keeps the conversation open
    case Ket.Shard.run(
           key(ident),
           {__MODULE__, :end_op, [entry_of(r), cutoff_ms, now_ms]},
           timeout: 5_000
         ) do
      {:ok, %{} = e} ->
        if handled?(r.env_id, ["ai.conversation.ended"]),
          do: ended(Map.merge(ident, %{entry: e, state: "ok"}))

        true

      _ ->
        false
    end
  end

  @doc """
  Retention: deletes conversations ended more than `KET_AI_CONVERSATION_RETENTION_DAYS` (default 90) ago, their `ai_conversations`
  row and their `shard_state` entry, at most `limit` per call. Untrusted session ids would otherwise grow both tables
  forever.
  """
  @spec purge(keyword()) :: {:ok, non_neg_integer()}
  def purge(opts \\ []) do
    cutoff =
      DateTime.add(
        DateTime.utc_now(),
        -Keyword.get(opts, :retention_ms, retention_ms()),
        :millisecond
      )

    rows =
      Repo.all(
        from c in Conversation,
          where: c.ended_at < ^cutoff,
          select: {c.env_id, c.id},
          limit: ^Keyword.get(opts, :limit, 1_000)
      )

    :ok = ShardDB.delete(for {env, id} <- rows, do: {env, {:cnv, id}})
    ids = Enum.map(rows, &elem(&1, 1))
    {n, _} = Repo.delete_all(from c in Conversation, where: c.id in ^ids)
    {:ok, n}
  end

  defp retention_ms, do: Ket.Config.setting(:ai_conversation_retention_days) * 86_400_000

  @doc false
  def end_op(state, fallback, cutoff_ms, now) do
    e = Map.get(state, :cnv) || fallback

    if e.last_seen_ms < cutoff_ms and Map.get(e, :ended_ms) == nil do
      e = Map.put(e, :ended_ms, now)
      Writer.put(row(e))
      {{:ok, e}, Map.put(state, :cnv, e)}
    else
      # already ended (the row missed it) or active again: the row catches up
      Writer.put(row(e))
      {{:ok, nil}, state}
    end
  end

  defp ended(conv) do
    r = conv.entry

    snap = Snapshot.get(r.env_id)
    models = Hooks.model_refs(snap)

    ctx = %{
      "request" => nil,
      "requestedModel" => nil,
      "models" => models,
      "user" => r.user_id && %{"id" => r.user_id},
      "client" => nil,
      "conversation" => Map.put(view(conv, models), "turns", r.turns),
      "spending" => Hooks.spending(),
      "virtualKey" => nil
    }

    case Dispatch.run(r.env_id, "ai.conversation.ended", fn -> ctx end,
           # per end: a reopened conversation ends again, and its bridge writes must not dedupe as replays
           trigger_id: "#{r.id}:ended:#{r.ended_ms}",
           user: r.user_id
         ) do
      %Task{} = t ->
        case Task.yield(t, 35_000) || Task.shutdown(t) do
          {:ok, {:ok, %{effects: fx}}} -> persist(conv, changes(fx, Map.get(snap, :aliases, %{})))
          _ -> :ok
        end

      {:ok, %{effects: fx}} ->
        persist(conv, changes(fx, Map.get(snap, :aliases, %{})))

      _ ->
        :ok
    end
  end

  defp entry_of(%Conversation{} = r) do
    %{
      new_entry(
        %{
          id: r.id,
          env_id: r.env_id,
          key_hash: r.key_hash,
          external_id: r.external_id,
          user_id: r.user_id
        },
        0
      )
      | first_seen_ms: DateTime.to_unix(r.first_seen_at, :millisecond),
        last_seen_ms: DateTime.to_unix(r.last_seen_at, :millisecond),
        turns: r.turns,
        messages: r.messages,
        tokens_in: r.tokens_in,
        tokens_out: r.tokens_out,
        cache_read: r.cache_read,
        cache_write: r.cache_write,
        cost_micros: r.cost_micros,
        model_override: r.model_override,
        effort_override: r.effort_override,
        params_override: r.params_override || %{},
        metadata: r.metadata || %{}
    }
  end

  # --- ket.auto pin (04 §8.4) ---------------------------------------------------------------------------------------

  @doc "The pinned `ket.auto` alias of `conv` if still valid at `now` and in `candidates`, else nil."
  @spec pinned(map() | nil, [String.t()], integer()) :: String.t() | nil
  def pinned(%{entry: %{auto_pin: {a, until}}}, candidates, now) when until > now,
    do: if(a in candidates, do: a)

  def pinned(_conv, _candidates, _now), do: nil

  @doc "The pin change for alias `a` chosen at `now` (`auto_pin_ttl_min`, 60)."
  @spec pin(String.t(), integer()) :: map()
  def pin(a, now), do: %{auto_pin: {a, now + cfg(:auto_pin_ttl_min, @pin_ttl_min) * 60_000}}

  # --- Ops --------------------------------------------------------------------------------------------------------

  @doc """
  A page of `env_id`'s conversations, newest first: `{:ok, {rows, next, source}}`. `opts`: `limit`, `after`,
  filters `user_id`, `key_id`, `alias_id`, `provider_id`, `q` (a `cnv_` id, or a substring of the app's id), and
  `source`: `:stored` (the `ai_conversations` rows), `:requests` (derived from the request log, last 30 days or
  `from`; `conn` is the ClickHouse connection) or `:auto` (default: stored while the env's "Store conversations" is
  on, else requests).
  """
  @spec list(String.t(), keyword()) ::
          {:ok, {[map()], String.t() | nil, :stored | :requests}} | {:error, Error.t()}
  def list(env_id, opts) do
    case source(env_id, opts[:source]) do
      :requests ->
        with {:ok, %{conversations: rows, next: next}} <-
               Read.conversations(env_id, read_filters(opts), Keyword.take(opts, [:conn])),
             do: {:ok, {rows, next, :requests}}

      :stored ->
        with {:ok, {rows, next}} <-
               Repo.Page.query(
                 stored_query(env_id, opts),
                 [desc: :first_seen_at, desc: :id],
                 opts[:limit],
                 opts[:after]
               ),
             do: {:ok, {Enum.map(rows, &row_view/1), next, :stored}}
    end
  end

  defp source(env_id, s) when s in [nil, :auto],
    do:
      if(Map.get(Snapshot.get(env_id), :store_conversations, true), do: :stored, else: :requests)

  defp source(_env_id, s), do: s

  defp stored_query(env_id, opts) do
    q = from(c in Conversation, where: c.env_id == ^env_id)

    q =
      Enum.reduce([:user_id, :key_id, :alias_id, :provider_id], q, fn f, q ->
        case opts[f] do
          nil -> q
          v -> from(c in q, where: field(c, ^f) == ^v)
        end
      end)

    case opts[:q] && Ket.ID.decode(String.trim(opts[:q]), "cnv") do
      {:ok, _} -> from(c in q, where: c.id == ^String.trim(opts[:q]))
      _ -> Repo.Page.search(q, [:external_id], opts[:q])
    end
  end

  defp read_filters(opts) do
    q = opts[:q] && String.trim(opts[:q])

    opts
    |> Keyword.take([:user_id, :key_id, :alias_id, :provider_id, :limit, :after, :from])
    |> Map.new()
    |> Map.put(:conversation_id, if(q not in [nil, ""], do: q))
  end

  @doc """
  One conversation (`ref`: a `cnv_` id or the app's id): the owner's entry, else the stored row, else the one
  derived from the request log (storage off; `opts` `conn`).
  """
  @spec get(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def get(env_id, ref, opts \\ []) do
    with {:ok, ident} <- ref(env_id, ref) do
      case Ket.Shard.read(key(ident), {__MODULE__, :peek, []}, timeout: 2_000) do
        {:ok, %{} = e} ->
          {:ok, entry_view(e, Repo.get_by(Conversation, id: ident.id, env_id: env_id))}

        _ ->
          stored(env_id, ident, ref, opts)
      end
    end
  end

  defp stored(env_id, ident, ref, opts) do
    case Repo.get_by(Conversation, id: ident.id, env_id: env_id) do
      nil -> derived_row(env_id, ident, ref, opts)
      r -> {:ok, row_view(r)}
    end
  end

  defp derived_row(env_id, ident, ref, opts) do
    case Read.conversations(
           env_id,
           %{conversation_id: ident.id, limit: 1},
           Keyword.take(opts, [:conn])
         ) do
      {:ok, %{conversations: [c]}} -> {:ok, c}
      _ -> {:error, Error.new(:not_found, "no conversation #{ref} in this environment")}
    end
  end

  @doc """
  Sets overrides of a conversation (it need not have started: an app id pre-sets it). `attrs`: `model` (an alias of
  the environment or a direct `<provider>/<model>`; null clears), `effort` (`ReasoningEffort` or null), `params`
  (`temperature`, `maxTokens`). Durable at the owner before it returns.
  """
  @spec set_override(String.t(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def set_override(env_id, ref, attrs) do
    snap = Snapshot.get(env_id)

    with {:ok, ident} <- ref(env_id, ref),
         :ok <- storable(snap, ident),
         {:ok, changes} <- override_changes(snap, attrs) do
      write(ident, changes)
    end
  end

  @doc "Clears the model, effort and params overrides of a conversation."
  @spec clear_override(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def clear_override(env_id, ref) do
    with {:ok, ident} <- ref(env_id, ref),
         :ok <- storable(Snapshot.get(env_id), ident),
         do: write(ident, changes([%{"t" => "ai.conversation.clear_overrides"}]))
  end

  # an override is durable state: with storage off only a conversation already stored (a key or request that
  # stores) takes one, the others would never read it back
  defp storable(snap, ident) do
    if Map.get(snap, :store_conversations, true) or
         Repo.exists?(
           from c in Conversation, where: c.id == ^ident.id and c.env_id == ^ident.env_id
         ),
       do: :ok,
       else:
         {:error,
          Error.new(
            :conflict,
            "Store conversations is off in this environment: overrides need a stored conversation"
          )}
  end

  defp write(ident, changes) do
    case Ket.Shard.run(key(ident), {__MODULE__, :change, [ident, changes, now_ms()]},
           durable: true
         ) do
      {:ok, e} -> {:ok, entry_view(e, nil)}
      {:error, _} = err -> err
    end
  end

  defp ref(env_id, ref) when is_binary(ref) and byte_size(ref) in 1..@max_explicit,
    do: {:ok, explicit(env_id, ref)}

  defp ref(_env_id, _ref),
    do:
      {:error,
       Error.new(:invalid_input, "conversation is a cnv_ id or the app's id (≤ 256 bytes)")}

  defp override_changes(snap, attrs) do
    Enum.reduce_while(attrs, {:ok, %{}}, fn
      {:model, nil}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, :model_override, nil)}}

      {:model, m}, {:ok, acc} ->
        case Snapshot.resolve(snap, m, :sk) do
          {:ok, _} ->
            fx = [%{"t" => "ai.conversation.set_model", "model" => m}]
            {:cont, {:ok, Map.merge(acc, changes(fx, Map.get(snap, :aliases, %{})))}}

          {:error, e} ->
            {:halt, {:error, e}}
        end

      {:effort, e}, {:ok, acc} when e in [nil | @efforts] ->
        {:cont, {:ok, Map.put(acc, :effort_override, e)}}

      {:effort, _}, _ ->
        {:halt,
         {:error,
          Error.new(:invalid_input, "effort is one of #{Enum.join(@efforts, ", ")} or null")}}

      {:params, p}, {:ok, acc} ->
        case params(p) do
          {:ok, p} -> {:cont, {:ok, Map.put(acc, :params_override, p)}}
          e -> {:halt, e}
        end

      _, acc ->
        {:cont, acc}
    end)
  end

  defp params(nil), do: {:ok, %{}}

  defp params(p) when is_map(p) do
    p = Map.new(p, fn {k, v} -> {to_string(k), v} end)

    if Enum.all?(p, fn
         {"temperature", v} -> is_number(v)
         {"maxTokens", v} -> is_integer(v) and v > 0
         _ -> false
       end),
       do: {:ok, p},
       else:
         {:error,
          Error.new(
            :invalid_input,
            "params takes temperature (number) and maxTokens (integer > 0)"
          )}
  end

  defp params(_), do: {:error, Error.new(:invalid_input, "params is an object")}

  @doc false
  def entry_view(e, row) do
    %{
      id: e.id,
      env_id: e.env_id,
      external_id: e.external_id,
      user_id: e.user_id,
      turns: e.turns,
      messages: e.messages,
      usage: usage(e),
      model_override: e.model_override,
      effort_override: e.effort_override,
      params_override: e.params_override,
      metadata: e.metadata,
      first_seen_at: dt(e.first_seen_ms),
      last_seen_at: dt(e.last_seen_ms),
      ended_at: row && row.ended_at,
      stored: true
    }
    |> Map.merge(routing(e))
  end

  defp row_view(r),
    do: %{
      id: r.id,
      env_id: r.env_id,
      external_id: r.external_id,
      user_id: r.user_id,
      turns: r.turns,
      messages: r.messages,
      usage: usage(r),
      model_override: r.model_override,
      effort_override: r.effort_override,
      params_override: r.params_override || %{},
      metadata: r.metadata || %{},
      first_seen_at: r.first_seen_at,
      last_seen_at: r.last_seen_at,
      ended_at: r.ended_at,
      stored: true,
      identified_by: r.identified_by,
      provider_id: r.provider_id,
      provider: r.provider,
      upstream_model: r.upstream_model,
      key_id: r.key_id,
      alias_id: r.alias_id,
      cache_hits: r.cache_hits || 0
    }

  defp usage(e),
    do: %{
      tokens: e.tokens_in + e.tokens_out + e.cache_read + e.cache_write,
      input_tokens: e.tokens_in,
      output_tokens: e.tokens_out,
      cache_read_tokens: e.cache_read,
      cache_write_tokens: e.cache_write,
      cost_micros: e.cost_micros
    }

  # --- helpers ----------------------------------------------------------------------------------------------------

  @doc false
  def cfg(k, default), do: Keyword.get(Application.get_env(:ket, Ket.AI, []), k, default)

  defp now_ms, do: System.os_time(:millisecond)

  defp header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end
end
