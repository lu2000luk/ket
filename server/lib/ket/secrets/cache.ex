defmodule Ket.Secrets.Cache do
  @moduledoc """
  The per-node plaintext cache of `Ket.Secrets.value/3` (03 §11): `{project_id, env_id, name} => value` for 60 s,
  held in this process's state only (no ETS table other processes could read). Change messages on
  `Ket.Secrets.topic/0` drop a project's entries. Not running (a node without it, some tests): every read misses.

  Every drop bumps the project's generation; a miss returns the current one and `put/3` is ignored when a drop happened since,
  so a read that started before a rotation committed cannot cache the replaced value.
  """
  use GenServer

  @ttl_ms 60_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The cached value of `key`, or `{:miss, generation}` (pass it to `put/3`)."
  def fetch(key) do
    if GenServer.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:fetch, key}),
      else: {:miss, nil}
  catch
    :exit, _ -> {:miss, nil}
  end

  @doc "Caches `value` under `key` for 60 s, unless a drop happened after the `fetch/1` that returned `gen`."
  def put(_key, _value, nil), do: :ok
  def put(key, value, gen), do: send_if_running({:put, key, value, gen})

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
    {:ok, {%{}, %{}}}
  end

  @impl true
  def handle_call({:fetch, {p, _, _} = key}, _from, {gens, entries} = st) do
    now = System.monotonic_time(:millisecond)

    case entries do
      %{^key => {v, exp}} when exp > now -> {:reply, {:ok, v}, st}
      _ -> {:reply, {:miss, Map.get(gens, p, 0)}, {gens, Map.delete(entries, key)}}
    end
  end

  def handle_call({:drop, project_id}, _from, st), do: {:reply, :ok, drop_project(st, project_id)}

  @impl true
  def handle_cast({:put, {p, _, _} = key, value, gen}, {gens, entries} = st) do
    # a drop happened since the read began: the value may be the replaced one
    if Map.get(gens, p, 0) == gen,
      do:
        {:noreply,
         {gens, Map.put(entries, key, {value, System.monotonic_time(:millisecond) + @ttl_ms})}},
      else: {:noreply, st}
  end

  @impl true
  def handle_info({:secrets_changed, project_id}, st),
    do: {:noreply, drop_project(st, project_id)}

  def handle_info(:purge, {gens, entries}) do
    now = System.monotonic_time(:millisecond)
    Process.send_after(self(), :purge, @ttl_ms)
    {:noreply, {gens, Map.reject(entries, fn {_, {_, exp}} -> exp <= now end)}}
  end

  def handle_info(_, st), do: {:noreply, st}

  # plaintext never shows up in crash reports or :sys.get_state dumps
  @impl true
  def format_status(status), do: Map.update(status, :state, nil, fn _ -> :redacted end)

  defp drop_project({gens, entries}, project_id),
    do:
      {Map.update(gens, project_id, 1, &(&1 + 1)),
       Map.reject(entries, fn {{p, _, _}, _} -> p == project_id end)}
end
