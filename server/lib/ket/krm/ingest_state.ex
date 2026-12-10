defmodule Ket.Krm.IngestState do
  @moduledoc """
  The ingest node's KRM bookkeeping (26 §4.1, §8.2), one public ETS table per node:

    * accepted `(batch_id, part)` per monitor for 15 minutes (a resent batch answers `duplicate: true`);
    * the request rate per monitor and second (≤ 10 batches/s);
    * known series per env (`series_hash` → monitor and the hour its `krm_series` row was last written) with counts
      per monitor and per env for the series caps;
    * the newest accepted `seq` per monitor, flushed to `krm_monitors.last_seq` every minute;
    * the agent's last `dropped_batches` per monitor (a rise writes a `krm.buffer.gap` point);
    * running sums of OTLP delta counters (OTLP mode with `temporality = delta`);
    * series and delta sums unseen for 2 hours are swept, so churned series (containers, PIDs) free their cap slots;
    * compiled monitor configs per `krv_` version and env caps (60 s).

  shortcut: every node counts its own series, so the caps hold per ingest node and restart from zero after a restart;
  count from `krm_series` at boot if a cluster needs exact caps.
  """
  use GenServer

  import Ecto.Query

  @table :ket_krm_ingest
  @tick_ms 60_000
  @batch_ttl_s 900
  @env_ttl_s 60
  # a series (and an OTLP delta sum) unseen for 2 full hours stops counting against the caps
  @series_ttl_h 2

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    :ets.new(@table, [
      :set,
      :named_table,
      :public,
      write_concurrency: true,
      read_concurrency: true
    ])

    if Keyword.get(opts, :load, true), do: Process.send_after(self(), :tick, @tick_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:tick, state) do
    Task.start(fn -> sweep(System.os_time(:second)) end)
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, state}
  end

  @doc """
  Drops expired batch ids, rate counters, series unseen for 2 hours (giving their cap slots back) and idle OTLP delta
  sums, and flushes the newest seqs (the tick's work, for tests).
  """
  @spec sweep(integer()) :: :ok
  def sweep(now_s) do
    old_h = div(now_s, 3600) - @series_ttl_h

    :ets.select_delete(@table, [
      {{{:batch, :_, :_, :_}, :"$1"}, [{:<, :"$1", now_s - @batch_ttl_s}], [true]},
      {{{:rate, :_, :"$1"}, :_}, [{:<, :"$1", now_s - 1}], [true]},
      {{{:cum, :_, :_}, :_, :"$1"}, [{:<, :"$1", old_h}], [true]}
    ])

    expire_series(old_h)

    seqs = :ets.match_object(@table, {{:seq, :_}, :_})

    for {{:seq, id}, seq} <- seqs do
      Ket.Repo.update_all(
        from(m in Ket.Krm.Monitor, where: m.id == ^id and m.last_seq < ^seq),
        set: [last_seq: seq]
      )

      :ets.delete_object(@table, {{:seq, id}, seq})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp expire_series(old_h) do
    rows =
      :ets.select(@table, [{{{:series, :_, :_}, :_, :"$1", :_}, [{:<, :"$1", old_h}], [:"$_"]}])

    # delete_object fails on a row `admit/7` just refreshed, so a live series keeps its slot
    for {{:series, env_id, _}, monitor_id, _, _} = row <- rows,
        :ets.select_delete(@table, [{row, [], [true]}]) == 1 do
      :ets.update_counter(@table, {:mcount, monitor_id}, -1, {{:mcount, monitor_id}, 1})
      :ets.update_counter(@table, {:ecount, env_id}, -1, {{:ecount, env_id}, 1})
    end
  end

  @doc "Whether `(batch_id, part)` of `monitor_id` was accepted in the last 15 minutes."
  @spec seen?(String.t(), binary(), non_neg_integer()) :: boolean()
  def seen?(monitor_id, batch_id, part),
    do: :ets.member(@table, {:batch, monitor_id, batch_id, part})

  @doc "Records an accepted batch and its `seq`."
  @spec accepted(String.t(), binary(), non_neg_integer(), non_neg_integer()) :: :ok
  def accepted(monitor_id, batch_id, part, seq) do
    :ets.insert(@table, {{:batch, monitor_id, batch_id, part}, System.os_time(:second)})

    case :ets.lookup(@table, {:seq, monitor_id}) do
      [{_, s}] when s >= seq -> :ok
      _ -> :ets.insert(@table, {{:seq, monitor_id}, seq})
    end

    :ok
  end

  @doc "Counts a request of `monitor_id` in the current second; false past `per_s`."
  @spec rate_ok?(String.t(), pos_integer()) :: boolean()
  def rate_ok?(monitor_id, per_s) do
    key = {:rate, monitor_id, System.os_time(:second)}
    :ets.update_counter(@table, key, 1, {key, 0}) <= per_s
  end

  @doc """
  Admits a series of `monitor_id` in `env_id` under the caps: `{:ok, write_catalog?, first_seen_ms}` (true when its
  `krm_series` row is due this hour; `first_seen_ms` is this node's first sight, `now_ms` for a new series) or
  `:refused` (a new series past `max_monitor` or `max_env`).
  """
  @spec admit(
          String.t(),
          String.t(),
          non_neg_integer(),
          pos_integer(),
          pos_integer(),
          integer(),
          integer()
        ) ::
          {:ok, boolean(), integer()} | :refused
  def admit(env_id, monitor_id, hash, max_monitor, max_env, hour, now_ms) do
    key = {:series, env_id, hash}

    case :ets.lookup(@table, key) do
      [{_, _m, ^hour, first}] ->
        {:ok, false, first}

      [{_, m, _, first}] ->
        :ets.insert(@table, {key, m, hour, first})
        {:ok, true, first}

      [] ->
        new_series(key, {env_id, monitor_id}, {max_monitor, max_env}, hour, now_ms)
    end
  end

  defp new_series(key, {env_id, monitor_id}, {max_monitor, max_env}, hour, now_ms) do
    mk = {:mcount, monitor_id}
    ek = {:ecount, env_id}

    if count(mk) >= max_monitor or count(ek) >= max_env do
      :refused
    else
      # a concurrent first sight of the same series counts once
      if :ets.insert_new(@table, {key, monitor_id, hour, now_ms}) do
        :ets.update_counter(@table, mk, 1, {mk, 0})
        :ets.update_counter(@table, ek, 1, {ek, 0})
      end

      {:ok, true, now_ms}
    end
  end

  defp count(k) do
    case :ets.lookup(@table, k) do
      [{_, n}] -> n
      [] -> 0
    end
  end

  @doc "The agent's previous `dropped_batches` total of `monitor_id` (nil the first time); records `total`."
  @spec dropped(String.t(), non_neg_integer()) :: non_neg_integer() | nil
  def dropped(monitor_id, total) do
    prev =
      case :ets.lookup(@table, {:dropped, monitor_id}) do
        [{_, n}] -> n
        [] -> nil
      end

    :ets.insert(@table, {{:dropped, monitor_id}, total})
    prev
  end

  @doc "Adds `delta` to the running sum of an OTLP delta counter and returns the new sum."
  @spec cumulate(String.t(), non_neg_integer(), number()) :: float()
  def cumulate(monitor_id, hash, delta) do
    key = {:cum, monitor_id, hash}

    sum =
      case :ets.lookup(@table, key) do
        [{_, s, _}] -> s + delta
        [] -> delta * 1.0
      end

    :ets.insert(@table, {key, sum, div(System.os_time(:second), 3600)})
    sum
  end

  @doc "A cached value of `key` (computed by `fun` when absent, or older than `ttl_s` when given)."
  @spec cached(term(), non_neg_integer() | nil, (-> term())) :: term()
  def cached(key, ttl_s \\ nil, fun) do
    now = System.os_time(:second)

    case :ets.lookup(@table, {:cache, key}) do
      [{_, v, at}] when ttl_s == nil or now - at < ttl_s ->
        v

      _ ->
        v = fun.()
        :ets.insert(@table, {{:cache, key}, v, now})
        v
    end
  end

  @doc "The env cap cache period."
  def env_ttl_s, do: @env_ttl_s

  @doc "Forgets everything (tests)."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end
end
