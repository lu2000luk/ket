defmodule Ket.Insights.TileCache do
  @moduledoc """
  The dashboard run cache (15 §5.8): the result of each grouped Op call of `dashboards.run`, per node, keyed by
  the caller (widget, config, variables, env and the caller's permission fingerprint, hashed by the runner).

    * An entry is fresh for 60 s; after that `dashboards.run` with `swr` returns it at once as `stale: true` and
      refreshes it in the background. Entries are dropped 24 h after they were written.
    * `claim/1` lets one process refresh a key at a time (a claim lapses after 2 minutes, so a crashed refresher
      never blocks the key).
    * Bounded per node by bytes and entries (`:erlang.external_size/1` of each result): at most 256 MiB and
      #{20_000} entries; a result over 8 MiB is not kept, and past either bound the oldest entries are dropped
      (down to 90%) so new keys are still cached. Bounds: `config :ket, Ket.Insights.TileCache, max_bytes:,
      max_entry_bytes:, max_entries:`.
  """
  use GenServer

  @table :ket_tile_cache
  @claims :ket_tile_cache_claims
  @keep_ms 86_400_000
  @claim_ms 120_000
  @sweep_ms 3_600_000
  # the byte count lives in the claims table under a key no hashed run key can be
  @bytes :__bytes__
  @limits [max_bytes: 256 * 1024 * 1024, max_entry_bytes: 8 * 1024 * 1024, max_entries: 20_000]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "`{result, computed_at_ms}` (system time) of `key`, or nil."
  @spec get(binary) :: {map, integer} | nil
  def get(key) do
    case :ets.lookup(@table, key) do
      [{_, result, at, _size}] -> {result, at}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Keeps `result` for `key`, computed now."
  @spec put(binary, map) :: :ok
  def put(key, result) do
    l = limits()
    size = :erlang.external_size(result)

    if size <= l[:max_entry_bytes] do
      old =
        case :ets.lookup(@table, key) do
          [{_, _, _, n}] -> n
          [] -> 0
        end

      :ets.insert(@table, {key, result, now(), size})
      total = :ets.update_counter(@claims, @bytes, size - old, {@bytes, 0})

      if total > l[:max_bytes] or :ets.info(@table, :size) > l[:max_entries], do: trim(l)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # drops the oldest entries down to 90% of both bounds and recounts the bytes (concurrent puts may drift it)
  defp trim(l) do
    entries =
      @table
      |> :ets.select([{{:"$1", :_, :"$2", :"$3"}, [], [{{:"$2", :"$1", :"$3"}}]}])
      |> Enum.sort()

    total = entries |> Enum.map(&elem(&1, 2)) |> Enum.sum()
    max_bytes = div(l[:max_bytes] * 9, 10)
    max_entries = div(l[:max_entries] * 9, 10)

    {left, _} =
      Enum.reduce_while(entries, {total, length(entries)}, fn {_at, key, size}, {bytes, count} ->
        if bytes > max_bytes or count > max_entries do
          :ets.delete(@table, key)
          {:cont, {bytes - size, count - 1}}
        else
          {:halt, {bytes, count}}
        end
      end)

    :ets.insert(@claims, {@bytes, left})
  end

  defp limits, do: Keyword.merge(@limits, Application.get_env(:ket, __MODULE__, []))

  @doc false
  def bytes do
    case :ets.lookup(@claims, @bytes) do
      [{_, n}] -> n
      [] -> 0
    end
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
    :ets.select_delete(@table, [{{:_, :_, :"$1", :_}, [{:<, :"$1", cutoff}], [true]}])

    :ets.select_delete(@claims, [
      {{:"$1", :"$2"}, [{:"=/=", :"$1", @bytes}, {:<, :"$2", now() - @claim_ms}], [true]}
    ])

    bytes = :ets.select(@table, [{{:_, :_, :_, :"$1"}, [], [:"$1"]}]) |> Enum.sum()
    :ets.insert(@claims, {@bytes, bytes})
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}
end
