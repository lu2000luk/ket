defmodule Ket.Connectors.Pool do
  @moduledoc """
  One node-local pool per `{connector_id, env_id, version}` (03 §12.2): started lazily under
  `Ket.Connectors.Pools`, registered in `Ket.Connectors.Registry` with its entry (driver handle and an atomics
  counter), so callers never go through this process. It owns the driver's connections (linked) and stops after
  `idle_ms` (default 10 min) without calls, or as soon as it is idle once `drain/3` marked it (a newer version
  exists).

  `run/3` bounds the calls in flight on this node at `max_concurrency`: above it the call fails at once with
  `rate_limited` (reason `connector_busy`), so scripts never pile up behind a slow customer DB. It returns
  `{:error, :gone}` when the pool stopped (or unregistered to stop) between `lookup/1` and the call: the pool
  unregisters before its last in-flight check and `run/3` counts the call before it checks the registration, so a
  call that gets through always finds the handle alive. `reached/1` records that the connector answered (the
  last time is `reached_within?/2`).

  Credentials: the pool resolves its config itself (`resolve`, run in `init/1` after it subscribed to secret
  changes, so a rotation committed while it starts still retires it). The plaintext values (`cfg.secrets`, label ->
  value) stay in this process's state (redacted from `format_status/1`), never in the registry entry or the child
  spec; `secrets/1` asks for them. Exception: the `http` and remote `sqlite` kinds have no connection process, so their
  handle (in the registry entry) is the whole `cfg`, credentials included. A pool whose credentials hold secret refs (`cfg.watch_secrets` = the project id)
  unregisters itself on `{:secrets_changed, project_id}` and drains, so the next call starts a pool with the current
  values while calls in flight finish.
  """
  use GenServer, restart: :temporary

  alias Ket.Connectors.Driver
  alias Ket.Error

  @registry Ket.Connectors.Registry
  @sup Ket.Connectors.Pools
  @check_ms 60_000

  @doc false
  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @doc """
  The entry of the pool `key`, starting it with `driver` when this node has none: `resolve.()` gives the driver
  config (`{:ok, cfg}` or `{:error, %Error{}}`, returned as is), `mask.(text, cfg.secrets)` cleans a connect error.
  """
  def checkout(key, driver, resolve, mask) do
    case Registry.lookup(@registry, key) do
      [{_pid, entry}] ->
        {:ok, entry}

      [] ->
        case DynamicSupervisor.start_child(@sup, {__MODULE__, {key, driver, resolve, mask}}) do
          # registered in init; :ignore when another caller registered it first
          {:ok, _pid} -> checkout(key, driver, resolve, mask)
          :ignore -> checkout(key, driver, resolve, mask)
          {:error, {:connect, _} = failed} -> {:error, failed}
          {:error, %Error{} = err} -> {:error, err}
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
      if registered?(entry) do
        try do
          :atomics.put(c, 2, now())
          fun.(entry.handle)
        after
          :atomics.sub(c, 1, 1)
        end
      else
        :atomics.sub(c, 1, 1)
        {:error, :gone}
      end
    end
  end

  defp registered?(%{pid: pid, key: key}),
    do: match?([{^pid, _}], Registry.lookup(@registry, key))

  @doc "Records that the connector of `entry` answered a call."
  def reached(entry), do: :atomics.put(entry.counter, 3, now())

  @doc "Whether the connector of `entry` answered a call in the last `ms`."
  def reached_within?(entry, ms), do: now() - :atomics.get(entry.counter, 3) <= ms

  @doc "The credential plaintexts (`%{label => value}`) the pool of `entry` was started with."
  def secrets(%{secrets?: true, pid: pid}) do
    GenServer.call(pid, :secrets, 1_000)
  catch
    # the pool stopped meanwhile: the call that follows fails to connect and reports no credentials
    :exit, _ -> %{}
  end

  def secrets(_entry), do: %{}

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
  def init({key, driver, resolve, mask}) do
    Process.flag(:trap_exit, true)
    # before the secrets are read: a change committed after the read is then always seen
    Phoenix.PubSub.subscribe(Ket.PubSub, Ket.Secrets.topic())

    case resolve.() do
      {:ok, cfg} ->
        {secrets, cfg} = Map.pop(cfg, :secrets, %{})
        {watch, cfg} = Map.pop(cfg, :watch_secrets)
        if is_nil(watch), do: Phoenix.PubSub.unsubscribe(Ket.PubSub, Ket.Secrets.topic())

        case driver.start(cfg) do
          {:ok, handle} -> register(key, driver, handle, secrets, watch)
          {:error, reason} -> {:stop, {:connect, mask.(Driver.reason(reason), secrets)}}
        end

      {:error, %Error{}} = err ->
        {:stop, elem(err, 1)}
    end
  end

  defp register(key, driver, handle, secrets, watch) do
    # slots: calls in flight, last call start, last answer (never yet: far in the past)
    counter = :atomics.new(3, signed: true)
    :atomics.put(counter, 2, now())
    :atomics.put(counter, 3, now() - 1_000_000_000_000)

    entry = %{
      handle: handle,
      driver: driver,
      counter: counter,
      pid: self(),
      key: key,
      secrets?: secrets != %{}
    }

    case Registry.register(@registry, key, entry) do
      {:ok, _} ->
        Process.send_after(self(), :idle, @check_ms)
        {:ok, %{entry: entry, draining: false, key: key, secrets: secrets, watch: watch}}

      {:error, {:already_registered, _}} ->
        driver.stop(handle)
        :ignore
    end
  end

  @impl true
  def handle_info(:drain, state), do: idle(%{state | draining: true})

  def handle_info({:secrets_changed, project_id}, %{watch: project_id} = state) do
    Registry.unregister(@registry, state.key)
    idle(%{state | draining: true})
  end

  def handle_info(:idle, state), do: idle(state)
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, {:shutdown, reason}, state}
  def handle_info(_msg, state), do: {:noreply, state}

  defp idle(%{entry: %{counter: c}} = state) do
    idle_ms = if state.draining, do: 0, else: config(:idle_ms, 600_000)

    if :atomics.get(c, 1) == 0 and now() - :atomics.get(c, 2) >= idle_ms do
      # unregister first: a call counted after this sees no entry (`run/3`), one counted before keeps us up
      Registry.unregister(@registry, state.key)

      if :atomics.get(c, 1) == 0,
        do: {:stop, :normal, state},
        else: recheck(%{state | draining: true})
    else
      recheck(state)
    end
  end

  defp recheck(state) do
    Process.send_after(self(), :idle, if(state.draining, do: 1_000, else: @check_ms))
    {:noreply, state}
  end

  @impl true
  def handle_call(:secrets, _from, state), do: {:reply, state.secrets, state}

  # crash reports and :sys.get_status must not print the credential plaintexts or the driver handle
  @impl true
  def format_status(status), do: Map.update(status, :state, nil, fn _ -> :redacted end)

  @impl true
  def terminate(_reason, %{entry: entry}), do: entry.driver.stop(entry.handle)

  defp now, do: System.monotonic_time(:millisecond)

  defp config(key, default),
    do: :ket |> Application.get_env(Ket.Connectors, []) |> Keyword.get(key, default)
end
