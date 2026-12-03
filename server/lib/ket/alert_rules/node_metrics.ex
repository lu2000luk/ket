defmodule Ket.AlertRules.NodeMetrics do
  @moduledoc """
  Node metrics for alert rules (12 §4.2): every node publishes a small snapshot of its alertable series over PubSub
  every 15 s (`config :ket, Ket.AlertRules, node_metrics_ms: n`, `false` = never) and keeps every node's snapshots
  of the last 24 h, so the evaluator reads them wherever it runs. A snapshot is `%{metric => [{labels, value}]}`:
  `ingest.wal_fill` (WAL backlog bytes / `KET_WAL_MAX_BYTES`, edge nodes), `ingest.flush_lag` (seconds the oldest
  batch waits), `disk.free_ratio` per volume (`data`, `wal`), `health.unready` (failing readiness checks),
  `analytics.errors` and `scripts.restarts` (counters since the node started), `vm.memory`. Reads add the
  `node` label. The process also attaches the event-rule handler (`Ket.AlertRules.handle_event/4`).
  """
  use GenServer

  require Logger

  @topic "alert_rules:node_metrics"
  @handler "ket-alert-rules-events"
  @keep_s 86_400
  @max_points 5_760

  @doc false
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc false
  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @doc "Stores `snapshot` of `node` taken at `at` (a `DateTime`) on this node (tests, and the PubSub handler)."
  @spec record(node() | String.t(), DateTime.t(), map(), GenServer.server()) :: :ok
  def record(node, at, snapshot, server \\ __MODULE__),
    do: GenServer.call(server, {:record, to_string(node), DateTime.to_unix(at), snapshot})

  @doc "Forgets every snapshot (tests)."
  @spec reset(GenServer.server()) :: :ok
  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  @doc """
  The points of `metric` between `from` and `to` (inclusive) per label set (with `node`): `[{labels,
  [{unix_s, value}]}]`, oldest point first; `[]` when the server is not running.
  """
  @spec series(String.t(), DateTime.t(), DateTime.t(), GenServer.server()) :: [{map(), list()}]
  def series(metric, from, to, server \\ __MODULE__) do
    GenServer.call(server, {:series, metric, DateTime.to_unix(from), DateTime.to_unix(to)})
  catch
    :exit, _ -> []
  end

  @doc "This node's snapshot now."
  @spec snapshot() :: map()
  def snapshot do
    boot = Application.get_env(:ket, :boot, [])

    %{
      "ingest.wal_fill" => wal_fill(boot),
      "ingest.flush_lag" => [{%{}, Ket.Ingest.flush_lag_ms() / 1000}],
      "disk.free_ratio" => disks(boot),
      "health.unready" => unready(),
      "analytics.errors" => [{%{}, Ket.Telemetry.sum("ket.ch.insert.errors.total")}],
      "scripts.restarts" => [{%{}, Ket.Telemetry.sum("ket.scripts.process.restarts.total")}],
      "vm.memory" => [{%{}, :erlang.memory(:total)}]
    }
    |> Map.reject(fn {_k, v} -> v == [] end)
  end

  defp wal_fill(boot) do
    if :edge in Keyword.get(boot, :roles, []) do
      max = boot[:wal_max_bytes] || 20 * 1024 * 1024 * 1024
      [{%{}, Ket.Telemetry.sum("ket.ingest.wal.bytes") / max}]
    else
      []
    end
  end

  defp disks(boot) do
    for {volume, dir} <- [{"data", boot[:data_dir]}, {"wal", boot[:wal_dir]}],
        is_binary(dir),
        ratio = free_ratio(dir),
        ratio != nil,
        do: {%{"volume" => volume}, ratio}
  end

  defp free_ratio(dir) do
    case :disksup.get_disk_info(String.to_charlist(dir)) do
      [{_id, total, avail, _cap}] when total > 0 -> avail / total
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp unready do
    {_ready?, results} = Ket.Health.ready()
    [{%{}, Enum.count(results, fn {_, r} -> r != :ok end)}]
  catch
    _, _ -> []
  end

  # -- server

  @impl true
  def init(opts) do
    every = Keyword.get(opts, :every, config(:node_metrics_ms, 15_000))
    if Keyword.get(opts, :subscribe, true), do: Phoenix.PubSub.subscribe(Ket.PubSub, @topic)

    # event alert rules listen to the internal event bus (`Ket.Webhooks.Dispatch`)
    if Keyword.get(opts, :events, true) do
      :telemetry.detach(@handler)
      :telemetry.attach(@handler, [:ket, :webhooks, :event], &Ket.AlertRules.handle_event/4, nil)
    end

    if every, do: Process.send_after(self(), :publish, every)
    {:ok, %{every: every, nodes: %{}}}
  end

  @impl true
  def handle_call({:record, node, at, snap}, _from, st),
    do: {:reply, :ok, put(st, node, at, snap)}

  def handle_call(:reset, _from, st), do: {:reply, :ok, %{st | nodes: %{}}}

  def handle_call({:series, metric, from, to}, _from, st) do
    series =
      for {node, points} <- st.nodes,
          {at, snap} <- points,
          at >= from and at <= to,
          {labels, v} <- Map.get(snap, metric, []),
          is_number(v) do
        {Map.put(labels, "node", node), {at, v}}
      end
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {labels, pts} -> {labels, Enum.sort(pts)} end)

    {:reply, series, st}
  end

  @impl true
  def handle_info(:publish, st) do
    Process.send_after(self(), :publish, st.every)
    at = System.os_time(:second)

    try do
      snap = snapshot()
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:node_metrics, to_string(node()), at, snap})
    rescue
      e -> Logger.debug("alert node metrics: #{Exception.message(e)}")
    end

    {:noreply, st}
  end

  def handle_info({:node_metrics, node, at, snap}, st), do: {:noreply, put(st, node, at, snap)}
  def handle_info(_msg, st), do: {:noreply, st}

  defp put(st, node, at, snap) do
    cutoff = at - @keep_s

    points =
      [{at, snap} | Map.get(st.nodes, node, [])]
      |> Enum.take_while(fn {t, _} -> t >= cutoff end)
      |> Enum.take(@max_points)

    %{st | nodes: Map.put(st.nodes, node, points)}
  end

  defp config(key, default),
    do: Keyword.get(Application.get_env(:ket, Ket.AlertRules, []), key, default)
end
