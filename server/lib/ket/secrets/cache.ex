defmodule Ket.Secrets.Cache do
  @moduledoc """
  The per-node plaintext cache of `Ket.Secrets.value/3` (03 §11): `{project_id, env_id, name} => value` for 60 s,
  held in this process's state only (no ETS table other processes could read). Change messages on
  `Ket.Secrets.topic/0` drop a project's entries. Not running (a node without it, some tests): every read misses.
  """
  use GenServer

  @ttl_ms 60_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The cached value of `key`, or `:miss`."
  def fetch(key) do
    if GenServer.whereis(__MODULE__), do: GenServer.call(__MODULE__, {:fetch, key}), else: :miss
  catch
    :exit, _ -> :miss
  end

  @doc "Caches `value` under `key` for 60 s."
  def put(key, value), do: send_if_running({:put, key, value})

  @doc "Drops every cached value of `project_id` on this node (synchronously, so the next read is fresh)."
  def drop(project_id) do
    if GenServer.whereis(__MODULE__), do: GenServer.call(__MODULE__, {:drop, project_id})
    :ok
  catch
    :exit, _ -> :ok
  end

  defp send_if_running(msg) do
    if pid = GenServer.whereis(__MODULE__), do: GenServer.cast(pid, msg)
    :ok
  end

  @impl true
  def init(_) do
    Phoenix.PubSub.subscribe(Ket.PubSub, Ket.Secrets.topic())
    Process.send_after(self(), :purge, @ttl_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_call({:fetch, key}, _from, st) do
    now = System.monotonic_time(:millisecond)

    case st do
      %{^key => {v, exp}} when exp > now -> {:reply, {:ok, v}, st}
      _ -> {:reply, :miss, Map.delete(st, key)}
    end
  end

  def handle_call({:drop, project_id}, _from, st), do: {:reply, :ok, drop_project(st, project_id)}

  @impl true
  def handle_cast({:put, key, value}, st),
    do: {:noreply, Map.put(st, key, {value, System.monotonic_time(:millisecond) + @ttl_ms})}

  @impl true
  def handle_info({:secrets_changed, project_id}, st),
    do: {:noreply, drop_project(st, project_id)}

  def handle_info(:purge, st) do
    now = System.monotonic_time(:millisecond)
    Process.send_after(self(), :purge, @ttl_ms)
    {:noreply, Map.reject(st, fn {_, {_, exp}} -> exp <= now end)}
  end

  def handle_info(_, st), do: {:noreply, st}

  # plaintext never shows up in crash reports or :sys.get_state dumps
  @impl true
  def format_status(status), do: Map.update(status, :state, nil, fn _ -> :redacted end)

  defp drop_project(st, project_id), do: Map.reject(st, fn {{p, _, _}, _} -> p == project_id end)
end
