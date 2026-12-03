defmodule Ket.Otel.Series do
  @moduledoc """
  The per-metric series cap of the OTLP receiver (12 §6.2): the series (`series_hash`) each `(env, metric)` sent in
  the last hour, in a public ETS table this process owns (edge role). `admit/4` lets a known series through and a
  new one while the metric has fewer than `cap`; past it the point is rejected (`otel_series_limit`). Series not
  seen for an hour are swept every 5 minutes.

  shortcut: the cap is per node and the table holds at most 2,000,000 series (then it admits everything), move it to
  a shared store if a cluster's edges must agree exactly.
  """
  use GenServer

  @table :ket_otel_series
  @ttl_ms 3_600_000
  @sweep_ms 300_000
  @max_entries 2_000_000

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Whether the series may be stored: known, or new while the metric is under `cap` series."
  @spec admit(String.t(), String.t(), non_neg_integer(), pos_integer()) :: boolean()
  def admit(env_id, name, hash, cap) do
    now = System.monotonic_time(:millisecond)
    key = {:s, env_id, name, hash}

    cond do
      :ets.whereis(@table) == :undefined -> true
      :ets.update_element(@table, key, {2, now}) -> true
      :ets.info(@table, :size) >= @max_entries -> true
      true -> add(key, {:n, env_id, name}, now, cap)
    end
  rescue
    ArgumentError -> true
  end

  defp add(key, counter, now, cap) do
    if :ets.update_counter(@table, counter, {2, 1}, {counter, 0}) <= cap do
      # a concurrent request may have added the same series: keep the count exact
      if :ets.insert_new(@table, {key, now}), do: true, else: undo(counter)
    else
      undo(counter)
      false
    end
  end

  defp undo(counter) do
    :ets.update_counter(@table, counter, {2, -1})
    true
  end

  @doc "Forgets every series (tests)."
  def reset do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  @doc "Drops the series not seen within the TTL and recounts (the periodic sweep; tests call it)."
  def sweep(now \\ System.monotonic_time(:millisecond)) do
    cutoff = now - @ttl_ms

    gone =
      :ets.select(@table, [
        {{{:s, :"$1", :"$2", :_}, :"$3"}, [{:<, :"$3", cutoff}], [{{:"$1", :"$2"}}]}
      ])

    :ets.select_delete(@table, [{{{:s, :_, :_, :_}, :"$1"}, [{:<, :"$1", cutoff}], [true]}])

    for {metric, n} <- Enum.frequencies(gone) do
      counter = {:n, elem(metric, 0), elem(metric, 1)}

      if :ets.update_counter(@table, counter, {2, -n}, {counter, n}) <= 0,
        do: :ets.delete(@table, counter)
    end

    :ok
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :set,
      :public,
      :named_table,
      write_concurrency: true,
      read_concurrency: true
    ])

    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule()
    {:noreply, state}
  end

  defp schedule, do: Process.send_after(self(), :sweep, @sweep_ms)
end
