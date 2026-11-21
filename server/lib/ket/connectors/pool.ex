defmodule Ket.Connectors.Pool do
  @moduledoc """
  One node-local pool per `{connector_id, env_id, version}` (03 §12.2): started lazily under
  `Ket.Connectors.Pools`, registered in `Ket.Connectors.Registry` with its entry (driver handle and an atomics
  counter), so callers never go through this process. It owns the driver's connections (linked) and stops after
  `idle_ms` (default 10 min) without calls, or as soon as it is idle once `drain/3` marked it (a newer version
  exists).

  `run/3` bounds the calls in flight on this node at `max_concurrency`: above it the call fails at once with
  `rate_limited` (reason `connector_busy`), so scripts never pile up behind a slow customer DB.
  """
  use GenServer, restart: :temporary

  alias Ket.Connectors.Driver
  alias Ket.Error

  @registry Ket.Connectors.Registry
  @sup Ket.Connectors.Pools
  @check_ms 60_000

  @doc false
  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @doc "The entry of the pool `key`, starting it with `driver` and `cfg` when this node has none."
  def checkout(key, driver, cfg) do
    case Registry.lookup(@registry, key) do
      [{_pid, entry}] ->
        {:ok, entry}

      [] ->
        case DynamicSupervisor.start_child(@sup, {__MODULE__, {key, driver, cfg}}) do
          # registered in init; :ignore when another caller registered it first
          {:ok, _pid} -> checkout(key, driver, cfg)
          :ignore -> checkout(key, driver, cfg)
          {:error, reason} -> {:error, {:connect, Driver.reason(reason)}}
        end
    end
  end

  @doc "The live pool entry of `key`, or nil."
  def lookup(key) do
    case Registry.lookup(@registry, key) do
      [{_pid, entry}] -> entry
      [] -> nil
    end
  end

  @doc "Runs `fun.(handle)` counted against `max` calls in flight on this node."
  def run(entry, max, fun) do
    c = entry.counter

    if :atomics.add_get(c, 1, 1) > max do
      :atomics.sub(c, 1, 1)

      {:error,
       Error.new(:rate_limited, "connector busy: #{max} calls in flight on this node", %{
         reason: "connector_busy"
       })}
    else
      try do
        :atomics.put(c, 2, now())
        fun.(entry.handle)
      after
        :atomics.sub(c, 1, 1)
      end
    end
  end

  @doc "Stops this node's pools of `connector_id` in `env_id` other than `version` once they are idle."
  def drain(connector_id, env_id, version) do
    spec = [{{{connector_id, env_id, :"$1"}, :"$2", :_}, [{:"/=", :"$1", version}], [:"$2"]}]
    for pid <- Registry.select(@registry, spec), do: send(pid, :drain)
    :ok
  end

  @doc "This node's pools: `[%{key, in_flight}]`."
  def list do
    for {key, entry} <- Registry.select(@registry, [{{:"$1", :_, :"$2"}, [], [{{:"$1", :"$2"}}]}]),
        do: %{key: key, in_flight: :atomics.get(entry.counter, 1)}
  end

  @impl true
  def init({key, driver, cfg}) do
    Process.flag(:trap_exit, true)

    case driver.start(cfg) do
      {:ok, handle} -> register(key, driver, handle)
      {:error, reason} -> {:stop, reason}
    end
  end

  defp register(key, driver, handle) do
    counter = :atomics.new(2, signed: true)
    :atomics.put(counter, 2, now())
    entry = %{handle: handle, driver: driver, counter: counter}

    case Registry.register(@registry, key, entry) do
      {:ok, _} ->
        Process.send_after(self(), :idle, @check_ms)
        {:ok, %{entry: entry, draining: false}}

      {:error, {:already_registered, _}} ->
        driver.stop(handle)
        :ignore
    end
  end

  @impl true
  def handle_info(:drain, state), do: idle(%{state | draining: true})
  def handle_info(:idle, state), do: idle(state)
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, {:shutdown, reason}, state}
  def handle_info(_msg, state), do: {:noreply, state}

  defp idle(%{entry: %{counter: c}} = state) do
    idle_ms = if state.draining, do: 0, else: config(:idle_ms, 600_000)

    if :atomics.get(c, 1) == 0 and now() - :atomics.get(c, 2) >= idle_ms do
      {:stop, :normal, state}
    else
      Process.send_after(self(), :idle, if(state.draining, do: 1_000, else: @check_ms))
      {:noreply, state}
    end
  end

  @impl true
  def terminate(_reason, %{entry: entry}), do: entry.driver.stop(entry.handle)

  defp now, do: System.monotonic_time(:millisecond)

  defp config(key, default),
    do: :ket |> Application.get_env(Ket.Connectors, []) |> Keyword.get(key, default)
end
