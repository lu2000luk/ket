defmodule Ket.Scripts.Dispatch.Breaker do
  @moduledoc false
  # Circuit breaker per `{deployment_id, hook_id}` (03 §6.2 rule 5), per node. It opens for 30 s on 5 consecutive
  # failures, or on more than 50 % failures over at least 20 calls of the current 10 s window; then one probe goes
  # through (half-open): its success closes it, its failure reopens it for 30 s. While it is open, only a success
  # after the probe was handed out closes it (not a call that started before it opened), and a probe that ends
  # uncounted (shed, rejected) hands the next caller a new probe at once.
  # Rows `{key, consecutive_failures, open_until_ms | nil, window_start_ms, calls, failures, probing}`. A key
  # without row is closed and has no calls in its window.

  @table :ket_dispatch_breaker
  @failures 5
  @open_ms 30_000
  @window_ms 10_000
  @min_calls 20
  # shed, rejected and circuit_open are load or the breaker itself, not the script failing
  @counted [:error, :timeout, :killed, :effect_rejected, :invalid_result]

  def create do
    if :ets.whereis(@table) == :undefined,
      do:
        :ets.new(@table, [
          :set,
          :public,
          :named_table,
          read_concurrency: true,
          write_concurrency: true
        ])
  end

  def allow?(key) do
    case lookup(key) do
      [] ->
        true

      [{_, _, nil, _, _, _, _}] ->
        true

      [{_, n, until, ws, c, f, p}] ->
        now = now_ms()
        # the one caller that moves open_until forward is the half-open probe
        now >= until and
          :ets.select_replace(@table, [
            {{key, n, until, ws, c, f, p}, [],
             [{{{:const, key}, n, now + @open_ms, ws, c, f, true}}]}
          ]) == 1
    end
  end

  def record(key, :ok) do
    case lookup(key) do
      [{_, _, until, _, _, _, probing}] ->
        roll(key)
        :ets.update_counter(@table, key, {5, 1})

        # a success while closed ends the streak; while open, only one after the probe started closes it
        if until == nil or probing,
          do: :ets.update_element(@table, key, [{2, 0}, {3, nil}, {7, false}])

      [] ->
        :ets.insert_new(@table, {key, 0, nil, now_ms(), 1, 0, false})
    end

    :ok
  rescue
    # an admin reset deleted the row between the steps: losing one count beats crashing the request path
    ArgumentError -> :ok
  end

  def record(key, status) when status in @counted do
    :ets.insert_new(@table, {key, 0, nil, now_ms(), 0, 0, false})
    roll(key)
    [n, calls, fails] = :ets.update_counter(@table, key, [{2, 1}, {5, 1}, {6, 1}])

    if n >= @failures or (calls >= @min_calls and fails * 2 > calls),
      do: :ets.update_element(@table, key, [{3, now_ms() + @open_ms}, {7, false}])

    :ok
  rescue
    ArgumentError -> :ok
  end

  # a probe that never ran the script (shed, rejected) proves nothing: half-open again right away
  def record(key, _status) do
    case lookup(key) do
      [{_, _, until, _, _, _, true}] when until != nil ->
        :ets.update_element(@table, key, [{3, now_ms()}, {7, false}])

      _ ->
        :ok
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  # `%{state: :closed | :open | :half_open, consecutive_failures, open_until_ms, window_calls, window_failures}`
  def state(key) do
    case lookup(key) do
      [] ->
        %{
          state: :closed,
          consecutive_failures: 0,
          open_for_ms: nil,
          window_calls: 0,
          window_failures: 0
        }

      [{_, n, until, _ws, c, f, _p}] ->
        state =
          cond do
            until == nil -> :closed
            now_ms() < until -> :open
            true -> :half_open
          end

        # monotonic ms are node-local: report the time left instead
        %{
          state: state,
          consecutive_failures: n,
          open_for_ms: if(until, do: max(until - now_ms(), 0)),
          window_calls: c,
          window_failures: f
        }
    end
  end

  @doc false
  def reset(key), do: :ets.delete(@table, key)

  @doc "Breakers open on this node now (0 before the table exists)."
  @spec open_count() :: non_neg_integer()
  def open_count do
    now = now_ms()

    :ets.select_count(@table, [
      {{:_, :_, :"$1", :_, :_, :_, :_}, [{:is_integer, :"$1"}, {:>, :"$1", now}], [true]}
    ])
  rescue
    ArgumentError -> 0
  end

  # a new window: start it once (the exact old row), the counts restart
  defp roll(key) do
    now = now_ms()

    case lookup(key) do
      [{_, n, until, ws, c, f, p}] when now - ws >= @window_ms ->
        :ets.select_replace(@table, [
          {{key, n, until, ws, c, f, p}, [], [{{{:const, key}, n, until, now, 0, 0, p}}]}
        ])

      _ ->
        0
    end
  end

  defp lookup(key) do
    :ets.lookup(@table, key)
  rescue
    ArgumentError -> []
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
