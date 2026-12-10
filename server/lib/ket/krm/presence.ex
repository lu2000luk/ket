defmodule Ket.Krm.Presence do
  @moduledoc """
  Monitor liveness per node (26 §9.1): every agent request records `{monitor_id, seen_us}` in this node's ETS table
  (`seen/1`, never a DB write per request). Every 15 s (`tick_ms`; tests call `flush/0`) the node writes the newest
  times to `krm_monitors.last_seen_at` and then marks `online`/`degraded` monitors `offline` once they were not seen
  for their `offline_after` (the monitor's `offline_after_s`, else the env setting, else 3 × the flush interval and
  at least 60 s) plus one flush period, since other nodes write their times up to 15 s late. Every node runs the
  sweep; the conditional update makes only one of them change a monitor's state (`Ket.Krm.set_state/4` broadcasts).
  """
  use GenServer

  @table :ket_krm_seen
  @tick_ms 15_000

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Records a contact from `monitor_id` now."
  @spec seen(String.t()) :: :ok
  def seen(monitor_id) do
    :ets.insert(@table, {monitor_id, System.os_time(:microsecond)})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "This node's newest contact of `monitor_id` (not yet flushed), as a `DateTime`, or nil."
  @spec last_seen(String.t()) :: DateTime.t() | nil
  def last_seen(monitor_id) do
    case :ets.lookup(@table, monitor_id) do
      [{_, us}] -> DateTime.from_unix!(us, :microsecond)
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Writes this node's contacts to the app DB and runs the offline sweep (the tick's work, for tests)."
  @spec flush() :: :ok
  def flush do
    seen =
      try do
        :ets.tab2list(@table)
      rescue
        ArgumentError -> []
      end

    Ket.Krm.flush_seen(seen)

    # keep a newer contact that arrived during the write
    for {id, us} <- seen, do: :ets.delete_object(@table, {id, us})

    Ket.Krm.sweep_offline(DateTime.utc_now(), div(@tick_ms, 1000))
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(opts) do
    :ets.new(@table, [:set, :named_table, :public, write_concurrency: true])
    if Keyword.get(opts, :load, true), do: schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:tick, state) do
    # a slow or failing DB write must not stop the ticks
    Task.start(fn -> flush() end)
    schedule()
    {:noreply, state}
  end

  defp schedule do
    case tick_ms() do
      :infinity -> :ok
      ms -> Process.send_after(self(), :tick, ms)
    end
  end

  defp tick_ms, do: Application.get_env(:ket, __MODULE__, [])[:tick_ms] || @tick_ms
end
