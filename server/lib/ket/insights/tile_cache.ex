defmodule Ket.Insights.TileCache do
  @moduledoc """
  The dashboard run cache (15 §5.8): the result of each grouped Op call of `dashboards.run`, per node, keyed by
  the caller (widget, config, variables, env and the caller's permission fingerprint, hashed by the runner).

    * An entry is fresh for 60 s; after that `dashboards.run` with `swr` returns it at once as `stale: true` and
      refreshes it in the background. Entries are dropped 24 h after they were written.
    * `claim/1` lets one process refresh a key at a time (a claim lapses after 2 minutes, so a crashed refresher
      never blocks the key).
    * At most #{20_000} entries per node: past that, only existing keys are updated until the hourly sweep drops
      day-old ones.
  """
  use GenServer

  @table :ket_tile_cache
  @claims :ket_tile_cache_claims
  @keep_ms 86_400_000
  @claim_ms 120_000
  @sweep_ms 3_600_000
  @max_entries 20_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "`{result, computed_at_ms}` (system time) of `key`, or nil."
  @spec get(binary) :: {map, integer} | nil
  def get(key) do
    case :ets.lookup(@table, key) do
      [{_, result, at}] -> {result, at}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Keeps `result` for `key`, computed now."
  @spec put(binary, map) :: :ok
  def put(key, result) do
    if :ets.info(@table, :size) < @max_entries or :ets.member(@table, key),
      do: :ets.insert(@table, {key, result, now()})

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "True when the caller may refresh `key` (nobody else is); `release/1` when done."
  @spec claim(binary) :: boolean
  def claim(key) do
    now = now()

    :ets.insert_new(@claims, {key, now}) or
      case :ets.lookup(@claims, key) do
        # a lapsed claim: take it over
        [{_, at}] when now - at > @claim_ms ->
          :ets.insert(@claims, {key, now})
          true

        _ ->
          false
      end
  rescue
    ArgumentError -> true
  end

  @spec release(binary) :: :ok
  def release(key) do
    :ets.delete(@claims, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  def clear do
    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@claims)
    :ok
  end

  defp now, do: System.system_time(:millisecond)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true, write_concurrency: true])
    :ets.new(@claims, [:named_table, :public, write_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    cutoff = now() - @keep_ms
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
    :ets.select_delete(@claims, [{{:_, :"$1"}, [{:<, :"$1", now() - @claim_ms}], [true]}])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}
end
