defmodule Ket.Computed.Cache do
  @moduledoc """
  Per-node read cache of `Ket.Computed` (02 §11.2, ETS `:ket_cmp_global`): env → project, definitions and global
  values, as `{key, version, data, loaded_at_ms}`.

  A miss loads from the app DB. A committed write is applied locally and broadcast on `cmp:all` (deviation from the
  per-env `cmp:<env_id>` topic of 02 §11.2, as for `keys:all`: one subscription per node), and every node replaces
  its row only when the incoming version is not older, so a slow miss load can never overwrite a newer write. Rows are
  reloaded after #{div(60_000, 1000)} s, which bounds the staleness after a missed broadcast (netsplit).
  """
  use GenServer

  @table :ket_cmp_global
  @topic "cmp:all"
  @fresh_ms 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The cached data of `key`, or `loader.()` (`{version, data}`) stored and returned on a miss or a stale row. A nil
  `version` returns `data` without storing it.
  """
  def fetch(key, loader) do
    now = System.monotonic_time(:millisecond)

    case lookup(key) do
      [{_, _, data, at}] when now - at < @fresh_ms ->
        data

      _ ->
        {version, data} = loader.()
        if version, do: put(key, version, data, now)
        data
    end
  end

  @doc "Applies `{key, version, data}` on this node now and on every node through PubSub."
  def publish(key, version, data) do
    put(key, version, data, System.monotonic_time(:millisecond))
    Phoenix.PubSub.broadcast_from(Ket.PubSub, self(), @topic, {:cmp_put, key, version, data})
  end

  defp lookup(key) do
    :ets.lookup(@table, key)
  rescue
    ArgumentError -> []
  end

  # insert, or replace a row whose version is not newer (atomic: select_replace)
  defp put(key, version, data, at) do
    row = {key, version, data, at}

    unless :ets.insert_new(@table, row) do
      :ets.select_replace(@table, [
        {{key, :"$1", :_, :_}, [{:"=<", :"$1", version}],
         [{{{:const, key}, version, {:const, data}, at}}]}
      ])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    {:ok, nil}
  end

  @impl true
  def handle_info({:cmp_put, key, version, data}, state) do
    put(key, version, data, System.monotonic_time(:millisecond))
    {:noreply, state}
  end
end
