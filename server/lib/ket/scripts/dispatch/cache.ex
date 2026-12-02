defmodule Ket.Scripts.Dispatch.Cache do
  @moduledoc """
  The hook output cache (03 §6.4, R-27): the result and returned effects of a sync handler that declares
  `hook({deps})`, reused while the declared ctx paths keep their values.

    * Key (`key/4`): `sha1(version key ‖ hook id ‖ registration index ‖ env id ‖ fingerprint)`. The version key
      (`scv_<id>:<bundle sha12>:<env>`) changes on every deploy, so a redeploy misses and nothing is invalidated by
      hand. The fingerprint is the SHA-256 of the canonical JSON (sorted keys) of `%{path => value}` for the
      declared paths, read from the ctx the invocation carries (`fingerprint/3`); `user.flags[.key]` re-evaluates
      the flags for the ctx user in memory (`Ket.Flags.Snapshot`, with the env's `flags.evaluate:<key>` hooks, as
      the bridge does), `user.kv[.k]` reads the user's KV (`Ket.UserKV`), `config[.k]` reads the env's config
      snapshot; `user.cohorts` / `user.counts` bypass when the ctx does not carry them.
    * Store: one node-local Cachex `:ket_hook_cache` (entries tagged with env and script, so `clear/2` drops one
      env's or one script's), bounded by `KET_HOOK_CACHE_MAX_MB` (default 64): every 3 s the least recently used
      entries go while the total is over (a hit touches its entry). An entry holds its own absolute expiry
      (`cacheTtlMs`, default 24 h, at most 7 d), so touching never extends it. Entries over 256 KB (or a sixteenth
      of the bound) are not stored.
    * Counters: `[:ket, :scripts, :hook_cache]` (`outcome: :hit | :miss | :bypass`) and the per-hook counts of
      `Ket.Scripts.Dispatch.Stats` (the script page's hit rate).

  `Ket.Scripts.Dispatch` asks `lookup/4` before invoking and `put/5` after a successful one; it never caches an
  error, a timeout or an invocation a bridge call was refused in.
  """
  use GenServer

  alias Ket.Flags.Snapshot
  alias Ket.Scripts.Dispatch.Stats
  alias Ket.Scripts.FlagHook
  alias Ket.UserKV

  @cache :ket_hook_cache
  @check_ms 3_000
  @default_ttl_ms 86_400_000
  @max_ttl_ms 604_800_000
  @entry_max 256 * 1024
  # the key, the ETS record and the tuple around the value: counted so small entries do not overshoot the bound
  @entry_overhead 200

  @doc "The Cachex and this process (pruning), started by `Ket.Scripts.Dispatch` on `scripts` nodes."
  @spec children() :: [Supervisor.child_spec()]
  def children,
    do: [
      %{id: @cache, start: {Cachex, :start_link, [@cache, []]}},
      %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, nil, [name: __MODULE__]]}}
    ]

  @doc "Whether the cache runs on this node."
  @spec running?() :: boolean()
  def running?, do: Process.whereis(__MODULE__) != nil

  defp max_bytes,
    do: (Application.get_env(:ket, __MODULE__, [])[:max_mb] || 64) * 1024 * 1024

  @doc "The TTL of handler `h`'s entries in ms."
  @spec ttl_ms(map()) :: pos_integer()
  def ttl_ms(h), do: min(h[:cache_ttl_ms] || @default_ttl_ms, @max_ttl_ms)

  # --- key ----------------------------------------------------------------------------------------------------

  @doc """
  The cache key of one invocation, or `:error` when a declared path cannot be fingerprinted (the invocation then
  bypasses the cache). `t` is the handler's target (its `version_key`), `s` carries `env_id` and `hook`.
  """
  @spec key(map(), map(), map(), map()) :: {:ok, binary()} | :error
  # sha1 is the key R-27 names: a cache key over Ket's own data, not a security boundary
  # sobelow_skip ["Crypto.WeakHash"]
  def key(h, t, ctx, s) do
    with {:ok, fp} <- fingerprint(implicit_deps(s.hook, h.deps), ctx, s.env_id, flag_hook(s)) do
      bin =
        :erlang.term_to_binary(
          {t.version_key, s.hook, h[:reg_index] || 0, s.env_id, fp},
          [:deterministic]
        )

      {:ok, :crypto.hash(:sha, bin)}
    end
  end

  # resolveAlias's alias is its primary input (04 §7.3b): always part of the key, declared or not
  defp implicit_deps("ai.onRequest.resolveAlias", deps), do: Enum.uniq(["input.alias" | deps])
  defp implicit_deps(_hook, deps), do: deps

  @doc """
  SHA-256 of the canonical JSON of `%{path => value}` for `deps`, the values as `ctx` carries them (string or
  atom keys); `:error` when a value is not JSON or the flags cannot be evaluated.
  """
  @spec fingerprint([String.t()], map(), String.t(), term()) :: {:ok, binary()} | :error
  def fingerprint(deps, ctx, env_id, hook \\ nil) do
    # the flags.evaluate:<key> hook (05 §4.4 step 9) applies as in the bridge's flags.evaluate
    env = {env_id, hook}
    values = Map.new(deps, &{&1, value(&1, ctx, env)})

    if Enum.any?(values, fn {_, v} -> v == :error end) do
      :error
    else
      case Jason.encode(canonical(values)) do
        {:ok, json} -> {:ok, :crypto.hash(:sha256, json)}
        {:error, _} -> :error
      end
    end
  end

  defp value("user", ctx, env) do
    with %{} = flags <- flags(ctx, env, nil) do
      case get(ctx, "user") do
        %{} = u -> u |> stringify() |> Map.put("flags", flags)
        other -> other
      end
    end
  end

  defp value("user.flags", ctx, env), do: flags(ctx, env, nil)

  defp value("user.flags." <> key, ctx, env) do
    with %{} = flags <- flags(ctx, env, [key]), do: Map.get(flags, key)
  end

  # ctx.user.kv is read through the bridge, not carried in the ctx: the fingerprint reads the user's KV itself
  defp value("user.kv", ctx, {env_id, _}), do: kv(ctx, env_id, &UserKV.list(&1, &2))

  defp value("user.kv." <> key, ctx, {env_id, _}),
    do: kv(ctx, env_id, &UserKV.get_many(&1, &2, [key]))

  # only some families' ctx carry these (the AI router profile); without them the dep cannot be fingerprinted
  defp value("user." <> field, ctx, _env) when field in ["cohorts", "counts"] do
    case get(get(ctx, "user"), field) do
      nil -> :error
      v -> v
    end
  end

  defp value("user." <> rest, ctx, _env) do
    user = get(ctx, "user")

    case String.split(rest, ".", parts: 2) do
      [field] -> get(user, field)
      [field, key] -> user |> get(field) |> get(key)
    end
  end

  defp value("config", _ctx, {env_id, _}), do: config(env_id)

  defp value("config." <> key, _ctx, {env_id, _}) do
    with %{} = vars <- config(env_id), do: get(vars, key)
  end

  defp value("env", ctx, {env_id, _}), do: get(ctx, "env") || env_id
  defp value("conversation", ctx, _env), do: get(ctx, "conversation")

  defp value("conversation." <> rest, ctx, _env),
    do: dig(get(ctx, "conversation"), String.split(rest, "."))

  defp value("request." <> rest, ctx, _env),
    do: dig(get(ctx, "request"), String.split(rest, "."))

  defp value("input." <> rest, ctx, _env), do: dig(ctx, String.split(rest, "."))
  defp value(_, _ctx, _env), do: :error

  defp dig(v, []), do: v
  defp dig(v, [k | rest]), do: dig(get(v, k), rest)

  # call sites build string-keyed (JSON) or atom-keyed ctx maps (Ket.Scripts.HookUser)
  defp get(%{} = m, k) do
    case Map.fetch(m, k) do
      {:ok, v} -> v
      :error -> atom_key(m, k)
    end
  end

  defp get(_, _), do: nil

  defp atom_key(m, k) do
    case Enum.find(m, fn {mk, _} -> is_atom(mk) and Atom.to_string(mk) == k end) do
      {_, v} -> v
      nil -> nil
    end
  end

  defp config(env_id) do
    case Ket.ConfigVars.snapshot(env_id) do
      %{vars: vars} -> vars
      _ -> %{}
    end
  rescue
    _ -> :error
  end

  # a flags.evaluate hook reading flags must not recurse (as in the bridge's flags.evaluate)
  defp flag_hook(%{hook: "flags.evaluate" <> _}), do: nil
  defp flag_hook(%{env_id: env_id}), do: FlagHook.fun(env_id)

  # `{key => %{value, version}}` of the ctx user's live KV entries (`get_many`) or all of them (`list`)
  defp kv(ctx, env_id, read) do
    case read.(env_id, get(get(ctx, "user"), "id")) do
      {:ok, entries} when is_list(entries) -> Map.new(entries, &{&1.key, kv_entry(&1)})
      {:ok, %{} = found} -> Map.new(found, fn {k, e} -> {k, kv_entry(e)} end)
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp kv_entry(e), do: %{"value" => e.value, "version" => e.version}

  # the evaluated variant per flag key for the ctx user (05 §4.4, trusted, the env's flags.evaluate hooks)
  defp flags(ctx, {env_id, hook}, keys) do
    user = get(ctx, "user")

    fctx =
      case {get(user, "appId"), get(user, "id")} do
        {app, _} when is_binary(app) and app != "" ->
          %{"user" => %{"appId" => app, "verified" => true}}

        {_, id} when is_binary(id) ->
          %{"user" => %{"id" => id}}

        _ ->
          %{}
      end

    case Snapshot.evaluate_all(env_id, fctx, keys: keys, trusted: true, hook: hook) do
      {:ok, _version, %{} = results} -> Map.new(results, fn {k, r} -> {k, r.variant} end)
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  # JSON with sorted object keys at every level, so key order never splits entries
  defp canonical(%_{} = struct), do: struct

  defp canonical(%{} = m) do
    m
    |> Enum.map(fn {k, v} -> {to_string(k), canonical(v)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Jason.OrderedObject.new()
  end

  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v

  # --- entries ------------------------------------------------------------------------------------------------

  @doc "The cached `{result, effects}` under `key`, or nil (absent or past its TTL)."
  @spec get(binary()) :: {term(), [map()]} | nil
  def get(key) do
    case Cachex.get(@cache, key) do
      {:ok, {_size, _env, _script, exp, value}} ->
        if exp > now() do
          # least recently used goes first when the cache is over its bound
          Cachex.touch(@cache, key)
          value
        else
          Cachex.del(@cache, key)
          nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc "Stores `{result, effects}` under `key` for `ttl_ms`, tagged with the env and script (`clear/2`)."
  @spec put(binary(), String.t(), String.t() | nil, {term(), [map()]}, pos_integer()) :: :ok
  def put(key, env_id, script_id, value, ttl_ms) do
    size = :erlang.external_size(value) + @entry_overhead

    if size <= min(@entry_max, div(max_bytes(), 16)) do
      Cachex.put(@cache, key, {size, env_id, script_id, now() + ttl_ms, value}, expire: ttl_ms)
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc "Counts one lookup outcome for `env_id` / `hook` (telemetry and the per-hook stats)."
  @spec count(String.t(), String.t(), :hit | :miss | :bypass) :: :ok
  def count(env_id, hook, outcome) do
    :telemetry.execute([:ket, :scripts, :hook_cache], %{count: 1}, %{
      env_id: env_id,
      hook: hook,
      outcome: outcome
    })

    Stats.record_cache(env_id, hook, outcome)
  end

  @doc """
  Drops the entries of `env_id` (all, or only those of script `script_id`) on every scripts node. Returns how many
  were dropped, summed over the nodes that answered.
  """
  @spec clear(String.t(), String.t() | nil) :: non_neg_integer()
  def clear(env_id, script_id) do
    [node() | Ket.Cluster.members(:scripts)]
    |> Enum.uniq()
    |> :erpc.multicall(__MODULE__, :clear_local, [env_id, script_id], 5_000)
    |> Enum.reduce(0, fn
      {:ok, n}, acc when is_integer(n) -> acc + n
      _, acc -> acc
    end)
  end

  @doc false
  def clear_local(env_id, script_id) do
    if running?() do
      keys =
        :ets.select(@cache, [
          {{:entry, :"$1", {:_, env_id, :"$2", :_, :_}, :_, :_}, [], [{{:"$1", :"$2"}}]}
        ])

      for({k, s} <- keys, script_id in [nil, s], do: Cachex.del(@cache, k)) |> length()
    else
      0
    end
  rescue
    ArgumentError -> 0
  end

  @doc "This node's entries and bytes of `env_id`."
  @spec size(String.t()) :: %{entries: non_neg_integer(), bytes: non_neg_integer()}
  def size(env_id) do
    sizes =
      :ets.select(@cache, [{{:entry, :_, {:"$1", env_id, :_, :_, :_}, :_, :_}, [], [:"$1"]}])

    %{entries: length(sizes), bytes: Enum.sum(sizes)}
  rescue
    ArgumentError -> %{entries: 0, bytes: 0}
  end

  defp now, do: System.system_time(:millisecond)

  # --- pruning ------------------------------------------------------------------------------------------------

  @impl true
  def init(nil) do
    Process.send_after(self(), :check, @check_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:check, s) do
    prune(max_bytes())
    Process.send_after(self(), :check, @check_ms)
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  @doc false
  # drops the least recently used entries until their sizes total at most `max` bytes
  def prune(max) do
    entries =
      :ets.select(@cache, [
        {{:entry, :"$1", {:"$2", :_, :_, :_, :_}, :"$3", :_}, [], [{{:"$3", :"$1", :"$2"}}]}
      ])

    total = entries |> Enum.map(&elem(&1, 2)) |> Enum.sum()

    if total > max do
      _ =
        entries
        |> Enum.sort()
        |> Enum.reduce_while(total, fn
          _, t when t <= max ->
            {:halt, t}

          {_, key, size}, t ->
            Cachex.del(@cache, key)
            {:cont, t - size}
        end)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end
end
