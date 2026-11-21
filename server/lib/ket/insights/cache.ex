defmodule Ket.Insights.Cache do
  @moduledoc """
  The query result cache and singleflight (02 §10.1, §10.8; 01 §6.5): an L1 Cachex per node holding one
  `%Ket.Query.Result{}` per compiled statement.

    * Key (`key/3`): sha256 of the env, the SQL and its bound params without `now`, the env's `config_version`
      and its `overrides_epoch`. The SQL is compiled from the validated AST, so JSON key order and spelled-out
      defaults do not split entries. A range with a relative side also keys on `now` cut to the TTL, so the
      resolved range moves with the clock. The actor is never in the key.
    * TTL (`ttl/2`): a range ending in the last hour (or later) 30 s, in the last day 5 min, else 24 h.
    * Singleflight (`fetch/3`): Cachex's courier runs one fallback per key and the concurrent callers wait on it.
      The fallback takes the concurrency slot, so waiters hold none. Errors reach every waiter and are not
      stored; a crashed fallback fails its waiters instead of hanging them.
    * Memory: values carry their external size; every 3 s the least recently written entries are pruned while
      the total is over 512 MB.
    * `overrides_epoch`: identity merges and unmerges broadcast `{:overrides_changed, env_id}` on `Ket.PubSub`
      topic `"insights:overrides"`. The epoch goes up 90 s later, once the `ket_canon` dictionary shows the
      change (02 §8, p99 ≤ 90 s), and at most once per 90 s per env: changes in the meantime wait for the next.
  """
  use GenServer

  alias Ket.Error
  alias Ket.Query.Ctx

  @cache :ket_insights_results
  @epochs :ket_insights_epochs
  @topic "insights:overrides"
  @max_bytes 512 * 1024 * 1024
  @check_ms 3000
  @lag_ms 90_000
  # local time is at most 12 h behind UTC, and `prep.to` reads a local date or datetime as UTC
  @local_slack 12 * 3600

  @doc false
  def child_specs, do: [Supervisor.child_spec({Cachex, [@cache, []]}, id: @cache), __MODULE__]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The PubSub topic of overrides changes."
  def topic, do: @topic

  @doc """
  The TTL in ms for a validated range (`prep` of `Ket.Query.Validate.run/2`: `range: {from, to}` specs and the
  estimated end `to`) at the query clock `now`.
  """
  @spec ttl(map, DateTime.t()) :: pos_integer
  def ttl(%{range: {_, spec}, to: to}, now) do
    to = if local?(spec), do: DateTime.add(to, @local_slack), else: to
    age = DateTime.diff(now, to)

    cond do
      age <= 3600 -> 30_000
      age <= 86_400 -> 300_000
      true -> 86_400_000
    end
  end

  defp local?({kind, _}), do: kind in [:date, :local]
  defp local?(_), do: false

  @doc "True when the range is relative to `now`, so the key carries the clock bucket."
  @spec relative?(map) :: boolean
  def relative?(%{range: {from, to}}),
    do: Enum.any?([from, to], &(&1 == :now or elem(&1, 0) == :rel))

  @doc """
  The cache key of one compiled statement of `env_id`. `opts`: `:config_version` (default 0), `:now_bucket`
  (nil for an absolute range).
  """
  @spec key(String.t(), Ket.Query.Compiled.t(), map | keyword) :: binary
  def key(env_id, %{sql: sql, params: params}, opts) do
    term =
      {env_id, sql, Map.delete(params, "now"), opts[:now_bucket], opts[:config_version] || 0,
       epoch(env_id)}

    :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
  end

  @doc "The env's `overrides_epoch` on this node."
  @spec epoch(String.t()) :: non_neg_integer
  def epoch(env_id) do
    case :ets.lookup(@epochs, env_id) do
      [{_, e}] -> e
      [] -> 0
    end
  end

  @doc """
  The cached result for `key`, else `fun.()` run once for every concurrent caller of the key. `fun` returns
  `{:ok, %Result{}}` (kept for `opts[:ttl]` ms) or `{:error, %Ket.Error{}}` (not kept). `opts[:refresh]` skips
  the read and stores the new result. `meta` gets `cached` and `computed_at` (`opts[:now]`, the query clock).
  """
  @spec fetch(binary, (-> {:ok, Ket.Query.Result.t()} | {:error, Error.t()}), map | keyword) ::
          {:ok, Ket.Query.Result.t()} | {:error, Error.t()}
  def fetch(key, fun, opts) do
    if opts[:refresh] do
      with {:ok, r} <- compute(fun, opts[:now]) do
        {:ok, true} = Cachex.put(@cache, key, {:erlang.external_size(r), r}, expire: opts[:ttl])
        {:ok, r}
      end
    else
      singleflight(key, fun, opts)
    end
  end

  defp singleflight(key, fun, opts) do
    case Cachex.fetch(@cache, key, fn -> commit(compute(fun, opts[:now]), opts[:ttl]) end) do
      {:commit, {_, r}} -> {:ok, r}
      {:ok, {_, r}} -> {:ok, %{r | meta: %{r.meta | cached: true}}}
      {:ignore, {:error, %Error{}} = error} -> error
      # the fallback raised or exited: its waiters get this, nothing is stored
      {:error, _} -> {:error, Error.new(:internal, "query failed")}
    end
  end

  defp compute(fun, now) do
    with {:ok, r} <- fun.(),
         do: {:ok, %{r | meta: Map.merge(r.meta, %{cached: false, computed_at: now})}}
  end

  defp commit({:ok, r}, ttl), do: {:commit, {:erlang.external_size(r), r}, expire: ttl}
  defp commit(error, _), do: {:ignore, error}

  @doc false
  # prunes the least recently written entries until the sizes total at most `max` bytes
  def prune(max \\ @max_bytes) do
    # Cachex 4.1 rows are `{:entry, key, value, modified, expiration}`; select {modified, key, size}
    entries =
      :ets.select(@cache, [
        {{:entry, :"$1", {:"$2", :_}, :"$3", :_}, [], [{{:"$3", :"$1", :"$2"}}]}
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
  end

  # ---- server: epochs and the memory check ----

  @impl true
  def init(_) do
    :ets.new(@epochs, [:named_table, :protected, read_concurrency: true])
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    Process.send_after(self(), :check, @check_ms)
    # env_id => :pending (a bump is scheduled) | :again (another change came in since)
    {:ok, %{}}
  end

  @impl true
  def handle_info({:overrides_changed, env}, pending) do
    case Ctx.new(env_id: env) do
      {:ok, %{env_id: id}} ->
        case pending do
          %{^id => _} ->
            {:noreply, Map.put(pending, id, :again)}

          _ ->
            Process.send_after(self(), {:bump, id}, @lag_ms)
            {:noreply, Map.put(pending, id, :pending)}
        end

      {:error, _} ->
        {:noreply, pending}
    end
  end

  def handle_info({:bump, id}, pending) do
    :ets.update_counter(@epochs, id, 1, {id, 0})

    if pending[id] == :again do
      Process.send_after(self(), {:bump, id}, @lag_ms)
      {:noreply, Map.put(pending, id, :pending)}
    else
      {:noreply, Map.delete(pending, id)}
    end
  end

  def handle_info(:check, pending) do
    prune()
    Process.send_after(self(), :check, @check_ms)
    {:noreply, pending}
  end
end
