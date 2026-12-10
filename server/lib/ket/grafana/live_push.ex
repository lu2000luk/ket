defmodule Ket.Grafana.LivePush do
  @moduledoc """
  Grafana Live push (26 §17.3, optional, off by default): the KRM points of the `live_metrics` of every `grafana`
  install with `live_push` on go to `POST /api/live/push/ket_<env_id>` as Influx line protocol, once a second, so
  the node dashboard's streaming panels (`Ket.Grafana.Generate`) update without query load.

  Every node runs one: the KRM ingest path (`Ket.Krm.Ingest.published/2`, telemetry `[:ket, :krm, :points]`)
  keeps the newest point of each wanted series in an ETS table, and each tick sends and clears them per env.
  With no live install the handler is one `:persistent_term` lookup per batch. The targets (installs resolved per
  env of their generated dashboards) reload every minute (`Ket.Grafana.live_targets/0`).

  A line: `<metric as a Prometheus name>,monitor=<name>,<label>=<value>… value=<float> <ns>`; tag keys are the
  sanitized label keys, tag values escape `,`, `=` and spaces and drop line breaks. An env whose previous push is
  still running (Grafana slow or down) is skipped on a tick; its newest points stay buffered.
  """
  use GenServer

  require Logger

  alias Ket.Grafana.Generate
  alias Ket.Integrations.Kinds.Grafana, as: Kind
  alias Ket.Obs.PromQL.Compile

  @table __MODULE__
  @envs {__MODULE__, :envs}
  @event [:ket, :krm, :points]
  @tick_ms 1_000
  @refresh_ms 60_000
  @max_lines 5_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Sets the push targets (`%{env_id => [install]}`) now, as the minute reload does (tests)."
  @spec put_targets(map()) :: :ok
  def put_targets(targets), do: GenServer.call(__MODULE__, {:targets, targets})

  @doc "Sends what is buffered now and waits for the pushes: `[{env_id, install name, :ok | {:error, msg}}]`."
  @spec flush() :: list()
  def flush, do: GenServer.call(__MODULE__, :flush, 30_000)

  @doc "The line protocol line of a KRM point (`Ket.Krm.Ingest` series def and point)."
  @spec line(String.t(), map(), tuple()) :: String.t()
  def line(monitor, d, point) do
    ts = elem(point, 0)
    value = elem(point, 1)

    tags =
      [{"monitor", monitor} | Enum.sort(d.labels || %{})]
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Enum.map_join(",", fn {k, v} -> Compile.label_name(to_string(k)) <> "=" <> escape(v) end)

    "#{Compile.sanitize(d.name)},#{tags} value=#{float(value)} #{ts * 1_000_000}"
  end

  defp escape(v),
    do:
      v |> to_string() |> String.replace(~r/[\r\n]/, "") |> String.replace(~r/([,= ])/, "\\\\\\1")

  defp float(v) when is_float(v), do: Float.to_string(v)
  defp float(v) when is_integer(v), do: Float.to_string(v * 1.0)
  defp float(_v), do: "0.0"

  @doc false
  # the telemetry handler: runs in the ingesting process, never raises
  def handle_event(@event, _measurements, %{env_id: env, monitor: monitor, items: items}, _config) do
    case :persistent_term.get(@envs, %{}) do
      %{^env => wanted} ->
        for {d, point} <- items, MapSet.member?(wanted, d.name) do
          :ets.insert(@table, {{env, d.name, d.labels, monitor}, line(monitor, d, point)})
        end

        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  # --- server -------------------------------------------------------------------------------------------------------

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    :telemetry.attach({__MODULE__, :points}, @event, &__MODULE__.handle_event/4, nil)
    if Keyword.get(opts, :load, true), do: Process.send_after(self(), :refresh, 5_000)
    Process.send_after(self(), :tick, @tick_ms)
    {:ok, %{targets: %{}, inflight: %{}}}
  end

  @impl true
  def terminate(_reason, _state) do
    :telemetry.detach({__MODULE__, :points})
    :persistent_term.erase(@envs)
    :ok
  end

  @impl true
  def handle_call({:targets, targets}, _from, state), do: {:reply, :ok, set(state, targets)}

  def handle_call(:flush, _from, state) do
    {:reply, state.targets |> pushes() |> Enum.map(fn {_env, f} -> f.() end) |> List.flatten(),
     state}
  end

  @impl true
  def handle_info(:tick, state) do
    # one push in flight per env: a slow Grafana must not pile up tasks
    idle = Map.drop(state.targets, Map.values(state.inflight))

    inflight =
      for {env, f} <- pushes(idle), into: state.inflight do
        {_pid, ref} = spawn_monitor(f)
        {ref, env}
      end

    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, %{state | inflight: inflight}}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, %{state | inflight: Map.delete(state.inflight, ref)}}

  def handle_info(:refresh, state) do
    Process.send_after(self(), :refresh, @refresh_ms)

    try do
      {:noreply, set(state, Ket.Grafana.live_targets())}
    rescue
      e ->
        Logger.debug("grafana live targets not reloaded: #{Exception.message(e)}")
        {:noreply, state}
    catch
      :exit, _ -> {:noreply, state}
    end
  end

  defp set(state, targets) do
    envs =
      Map.new(targets, fn {env, insts} ->
        {env, insts |> Enum.flat_map(&Ket.Grafana.live_metrics/1) |> MapSet.new()}
      end)

    if :persistent_term.get(@envs, nil) != envs, do: :persistent_term.put(@envs, envs)
    %{state | targets: targets}
  end

  # one function per env with buffered lines, which sends them to each of the env's installs
  defp pushes(targets) do
    for {env, insts} <- targets, lines = take(env), lines != [] do
      body = Enum.join(lines, "\n")
      stream = Generate.stream(env)
      {env, fn -> Enum.map(insts, &{env, &1.name, post(&1, stream, body)}) end}
    end
  end

  defp take(env) do
    :ets.select(@table, [{{{env, :_, :_, :_}, :_}, [], [:"$_"]}], @max_lines)
    |> case do
      :"$end_of_table" ->
        []

      {rows, _cont} ->
        for {key, line} <- rows do
          :ets.delete(@table, key)
          line
        end
    end
  end

  defp post(inst, stream, body) do
    case Kind.api(inst, "POST", "/api/live/push/" <> stream, body, "text/plain") do
      {:ok, s, _} when s in 200..299 -> :ok
      {:ok, s, _} -> {:error, "HTTP #{s}"}
      {:error, msg} -> {:error, msg}
    end
  end
end
