defmodule Ket.ConfigVars.Cache do
  @moduledoc """
  The per-node snapshot cache of `Ket.ConfigVars.snapshot/1` (03 §5.4 `config.get`: ETS, no process hop): ETS
  `:ket_config_vars` `{env_id, snapshot, expires_mono_ms}`, owned by this process. Change messages on
  `Ket.ConfigVars.topic/0` drop an env's row; rows also expire after 10 s, which bounds a missed message or a
  snapshot loaded while a change committed. Config vars are not secret, so a shared table is fine. Not running:
  every read loads from the app DB.
  """
  use GenServer

  @table :ket_config_vars
  @ttl_ms 10_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The cached snapshot of `env_id`, or `:miss`."
  def fetch(env_id) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, env_id) do
      [{_, snap, exp}] when exp > now -> {:ok, snap}
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "Caches `snap` for `env_id`."
  def put(env_id, snap) do
    :ets.insert(@table, {env_id, snap, System.monotonic_time(:millisecond) + @ttl_ms})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Drops the cached snapshots of `env_ids` on this node."
  def drop(env_ids) do
    Enum.each(env_ids, &:ets.delete(@table, &1))
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(_) do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    Phoenix.PubSub.subscribe(Ket.PubSub, Ket.ConfigVars.topic())
    {:ok, nil}
  end

  @impl true
  def handle_info({:config_changed, env_ids}, st) do
    drop(env_ids)
    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}
end
