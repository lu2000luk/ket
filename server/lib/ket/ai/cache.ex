defmodule Ket.AI.Cache do
  @moduledoc """
  The exact-match response cache (04 §8.7). Opt in per request with `ket-cache: on` (`on;ttl=<s>`, `refresh` reads
  nothing but stores the result, `off`); `options/1` parses it.

    * Key (`key/7`): `sha256(env_id ‖ provider_id ‖ upstream_model ‖ format ‖ op ‖ stream? ‖ canonical(body − {user,
      metadata, stream_options, session_id}))`, computed after routing, so a hit is for the target routing chose and
      an alias remap is a natural invalidation (owner rule A8). Canonical = maps as sorted key lists, so JSON key order
      does not split entries.
    * L1: Cachex `:ket_ai_resp` per node, entries ≤ 256 KB, total ≤ `KET_AI_RESP_CACHE_MB` (default 256; the least
      recently written entries are pruned every 3 s while over). A stream entry is its raw SSE chunks; a hit replays
      them at full speed.
    * L2 (optional, `KET_VALKEY_URL`): the same entry zstd-compressed under `ket:aic:<env_id>:<model hash>:<key>`
      with the TTL; read on an L1 miss (50 ms budget, a timeout is a miss), written in the background.
    * `purge/3` (Op `ai_cache.purge`): by env, requested model name, or key prefix, on every node and in L2.
    * `stats/1`, `cluster_stats/1`: per-node entries, bytes and hit / miss / write / bypass counters per env, plus
      the semantic cache's (`Ket.AI.SemanticCache`, #167) hit / miss / write counters.

  The ttl defaults to 1 h and is capped at 7 days. Values are `%{status, content_type, body | chunks, usage}`.
  """
  use GenServer

  import Cachex.Spec, only: [hook: 1]

  @cache :ket_ai_resp
  @stats :ket_ai_resp_stats
  @topic "ai:resp_cache"
  @valkey Ket.AI.Cache.Valkey
  @entry_max 256 * 1024
  @check_ms 3000
  @default_ttl_s 3600
  @max_ttl_s 7 * 86_400
  @l2_timeout 50
  @dropped ~w(user metadata stream_options session_id)

  @type opts :: %{read: boolean(), write: boolean(), ttl_ms: pos_integer()}

  @doc "The children of the `ai` role: the L1 Cachex, this process (stats, pruning, purges) and the Valkey client."
  @spec children() :: [Supervisor.child_spec() | module()]
  def children do
    l2 =
      case settings()[:valkey_url] do
        url when is_binary(url) ->
          [
            %{
              id: @valkey,
              start: {Redix, :start_link, [url, [name: @valkey, sync_connect: false]]}
            }
          ]

        _ ->
          []
      end

    [
      %{
        id: @cache,
        start:
          {Cachex, :start_link,
           [@cache, [hooks: [hook(module: Cachex.Limit.Scheduled, args: {100_000, [], []})]]]}
      },
      __MODULE__
    ] ++ l2
  end

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  defp settings, do: Application.get_env(:ket, __MODULE__, [])
  defp max_bytes, do: (settings()[:max_mb] || 256) * 1024 * 1024

  @doc """
  The cache options of a `ket-cache` header value: nil (absent or unknown), `:off` (no caching at all, also not
  the alias's), else `%{read, write, ttl_ms, semantic}` (`semantic` false with `;semantic=off`). A bad ttl falls
  back to the default.
  """
  @spec options(String.t() | nil) :: opts() | nil | :off
  def options(nil), do: nil

  def options(header) do
    [mode | params] = header |> String.downcase() |> String.split(";") |> Enum.map(&String.trim/1)

    ttl =
      Enum.find_value(params, @default_ttl_s, fn
        "ttl=" <> n ->
          case Integer.parse(n) do
            {s, ""} when s > 0 -> min(s, @max_ttl_s)
            _ -> nil
          end

        _ ->
          nil
      end)

    semantic = "semantic=off" not in params

    case mode do
      "on" -> %{read: true, write: true, ttl_ms: ttl * 1000, semantic: semantic}
      "refresh" -> %{read: false, write: true, ttl_ms: ttl * 1000, semantic: semantic}
      "off" -> :off
      _ -> nil
    end
  end

  @doc """
  The cache key (hex sha256) of a routed request; `body` is the decoded client body, `headers` the forwarded
  client headers that change the answer (`anthropic-version`, `anthropic-beta`).
  """
  @spec key(String.t(), String.t(), String.t(), atom(), atom(), boolean(), map(), [
          {String.t(), String.t()}
        ]) :: String.t()
  def key(env_id, provider_id, upstream_model, format, op, stream, body, headers \\ []) do
    # `include_usage` changes the replayed stream (a usage chunk or not); the rest of stream_options does not
    usage? = match?(%{"stream_options" => %{"include_usage" => true}}, body)
    canon = body |> Map.drop(@dropped) |> canonical()

    bin =
      :erlang.term_to_binary({format, op, stream, canon, usage?, Enum.sort(headers)}, [
        :deterministic
      ])

    :crypto.hash(:sha256, [env_id, 0, provider_id, 0, upstream_model, 0, bin])
    |> Base.encode16(case: :lower)
  end

  defp canonical(%{} = m), do: m |> Enum.map(fn {k, v} -> {k, canonical(v)} end) |> Enum.sort()
  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v

  @doc "The cached value of `key` (L1, then L2), or nil."
  @spec get(String.t(), String.t(), String.t() | nil) :: map() | nil
  def get(key, env_id, model) do
    case lookup(key) do
      {:ok, {_size, _env, _model, value}} ->
        value

      _ ->
        case l2_get(l2_key(env_id, model, key)) do
          {:ok, value, ttl_ms} ->
            local_put(key, env_id, model, value, ttl_ms)
            value

          _ ->
            nil
        end
    end
  end

  defp lookup(key) do
    Cachex.get(@cache, key)
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  @doc "Stores `value` for `ttl_ms` (L1 now, L2 in the background). Values over 256 KB are not stored."
  @spec put(String.t(), String.t(), String.t() | nil, map(), pos_integer()) :: :ok
  def put(key, env_id, model, value, ttl_ms) do
    if :erlang.external_size(value) <= @entry_max, do: store(key, env_id, model, value, ttl_ms)
    :ok
  end

  defp store(key, env_id, model, value, ttl_ms) do
    local_put(key, env_id, model, value, ttl_ms)
    count(env_id, :write)

    if l2?() do
      Task.start(fn -> l2_put(l2_key(env_id, model, key), value, ttl_ms) end)
    end
  end

  defp local_put(key, env_id, model, value, ttl_ms) do
    Cachex.put(@cache, key, {:erlang.external_size(value), env_id, model, value}, expire: ttl_ms)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @counters %{
    hit: 2,
    miss: 3,
    write: 4,
    bypass: 5,
    semantic_hit: 6,
    semantic_miss: 7,
    semantic_write: 8
  }

  @doc """
  Counts a lookup result (`:hit | :miss | :write | :bypass`, or the semantic cache's `:semantic_hit |
  :semantic_miss | :semantic_write`, `Ket.AI.SemanticCache`) for the env on this node.
  """
  @spec count(String.t(), atom()) :: :ok
  def count(env_id, result) do
    pos = Map.fetch!(@counters, result)

    if :ets.whereis(@stats) != :undefined,
      do: :ets.update_counter(@stats, env_id, {pos, 1}, {env_id, 0, 0, 0, 0, 0, 0, 0})

    :ok
  end

  @doc "This node's entries, bytes and counters for the env."
  @spec stats(String.t()) :: map()
  def stats(env_id) do
    sizes =
      try do
        :ets.select(@cache, [{{:entry, :_, {:"$1", env_id, :_, :_}, :_, :_}, [], [:"$1"]}])
      rescue
        ArgumentError -> []
      end

    {h, m, w, b, sh, sm, sw} =
      try do
        case :ets.lookup(@stats, env_id) do
          [{_, h, m, w, b, sh, sm, sw}] -> {h, m, w, b, sh, sm, sw}
          [] -> {0, 0, 0, 0, 0, 0, 0}
        end
      rescue
        ArgumentError -> {0, 0, 0, 0, 0, 0, 0}
      end

    %{
      node: Atom.to_string(node()),
      entries: length(sizes),
      bytes: Enum.sum(sizes),
      hits: h,
      misses: m,
      writes: w,
      bypasses: b,
      semantic_hits: sh,
      semantic_misses: sm,
      semantic_writes: sw
    }
  end

  @doc "`stats/1` of every connected node (a node that does not answer in 2 s is left out)."
  @spec cluster_stats(String.t()) :: [map()]
  def cluster_stats(env_id) do
    [node() | Node.list()]
    |> :erpc.multicall(__MODULE__, :stats, [env_id], 2000)
    |> Enum.flat_map(fn
      {:ok, s} -> [s]
      _ -> []
    end)
  end

  @doc """
  Drops the env's entries (all, or those of requested model name `model`, or whose key starts with `prefix`) on
  every node and in L2. Returns how many this node and L2 dropped.
  """
  @spec purge(String.t(), String.t() | nil, String.t() | nil) :: non_neg_integer()
  def purge(env_id, model, prefix) do
    n = purge_local(env_id, model, prefix)
    Phoenix.PubSub.broadcast_from(Ket.PubSub, self(), @topic, {:purge, env_id, model, prefix})
    n + l2_purge(env_id, model, prefix)
  end

  @doc false
  def purge_local(env_id, model, prefix) do
    keys =
      try do
        :ets.select(@cache, [
          {{:entry, :"$1", {:_, env_id, :"$2", :_}, :_, :_}, [], [{{:"$1", :"$2"}}]}
        ])
      rescue
        ArgumentError -> []
      end

    dropped =
      for {k, m} <- keys,
          model == nil or m == model,
          prefix == nil or String.starts_with?(k, prefix),
          do: Cachex.del(@cache, k)

    length(dropped)
  end

  # --- L2 (Valkey) ------------------------------------------------------------------------------------------------

  defp l2?, do: Process.whereis(@valkey) != nil

  defp l2_key(env_id, model, key), do: "ket:aic:#{env_id}:#{model_hash(model)}:#{key}"

  defp model_hash(model),
    do: :crypto.hash(:sha256, model || "") |> binary_part(0, 4) |> Base.encode16(case: :lower)

  # the value carries its expiry (system ms), so a read needs no PTTL round trip
  # decoded with [:safe] from Ket's own Valkey entries (l2_put/3), never request input
  # sobelow_skip ["Misc.BinToTerm"]
  defp l2_get(k) do
    if l2?() do
      with {:ok, bin} when is_binary(bin) <-
             Redix.command(@valkey, ["GET", k], timeout: @l2_timeout),
           {exp, value} <-
             :erlang.binary_to_term(IO.iodata_to_binary(:zstd.decompress(bin)), [:safe]),
           ttl when ttl > 0 <- exp - System.system_time(:millisecond) do
        {:ok, value, ttl}
      else
        _ -> :miss
      end
    else
      :miss
    end
  rescue
    _ -> :miss
  catch
    :exit, _ -> :miss
  end

  defp l2_put(k, value, ttl_ms) do
    exp = System.system_time(:millisecond) + ttl_ms
    bin = IO.iodata_to_binary(:zstd.compress(:erlang.term_to_binary({exp, value})))
    Redix.command(@valkey, ["SET", k, bin, "PX", Integer.to_string(ttl_ms)], timeout: 1000)
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp l2_purge(env_id, model, prefix) do
    if l2?() do
      m = if model, do: model_hash(model), else: "*"
      pattern = "ket:aic:#{env_id}:#{m}:#{prefix || ""}*"
      scan_del(pattern, &l2_match?(&1, env_id, model && model_hash(model), prefix), "0", 0)
    else
      0
    end
  rescue
    _ -> 0
  catch
    :exit, _ -> 0
  end

  # the same test as the MATCH pattern, client side (a server may return more than it matched)
  defp l2_match?(k, env_id, mhash, prefix) do
    case String.split(k, ":") do
      ["ket", "aic", ^env_id, h, key] ->
        (mhash == nil or h == mhash) and (prefix == nil or String.starts_with?(key, prefix))

      _ ->
        false
    end
  end

  defp scan_del(pattern, match?, cursor, n) do
    case Redix.command(@valkey, ["SCAN", cursor, "MATCH", pattern, "COUNT", "500"], timeout: 5000) do
      {:ok, [next, keys]} ->
        keys = Enum.filter(keys, match?)

        n =
          if keys == [],
            do: n,
            else: n + elem(Redix.command(@valkey, ["DEL" | keys], timeout: 5000), 1)

        if next == "0", do: n, else: scan_del(pattern, match?, next, n)

      _ ->
        n
    end
  end

  # --- server -----------------------------------------------------------------------------------------------------

  @impl true
  def init(nil) do
    :ets.new(@stats, [:named_table, :public, write_concurrency: true])
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    Process.send_after(self(), :check, @check_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info({:purge, env_id, model, prefix}, s) do
    purge_local(env_id, model, prefix)
    {:noreply, s}
  end

  def handle_info(:check, s) do
    prune(max_bytes())
    Process.send_after(self(), :check, @check_ms)
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  @doc false
  # drops the least recently written entries until the sizes total at most `max` bytes
  def prune(max) do
    entries =
      :ets.select(@cache, [
        {{:entry, :"$1", {:"$2", :_, :_, :_}, :"$3", :_}, [], [{{:"$3", :"$1", :"$2"}}]}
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
