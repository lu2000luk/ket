defmodule Ket.Scripts.Dispatch.Breaker do
  @moduledoc false
  # Circuit breaker per `{deployment_id, hook_id}` (03 §6.2 rule 5): 5 consecutive failures open it for 30 s, then
  # one probe goes through (half-open); its success closes it, its failure reopens it for 30 s.
  # Rows `{key, consecutive_failures, open_until_ms | nil}`; a closed, healthy key has no row.
  # shortcut: the "> 50 % failures over >= 20 calls in 10 s" trigger is not implemented; add a windowed counter
  # if consecutive failures miss real incidents.

  @table :ket_dispatch_breaker
  @failures 5
  @open_ms 30_000
  # shed, rejected and circuit_open are load or the breaker itself, not the script failing
  @counted [:error, :timeout, :killed, :effect_rejected]

  def create,
    do:
      :ets.new(@table, [
        :set,
        :public,
        :named_table,
        read_concurrency: true,
        write_concurrency: true
      ])

  def allow?(key) do
    case :ets.lookup(@table, key) do
      [] ->
        true

      [{_, _, nil}] ->
        true

      [{_, n, until}] ->
        now = now_ms()
        # the one caller that moves open_until forward is the half-open probe
        now >= until and
          :ets.select_replace(@table, [
            {{key, n, until}, [], [{{{:const, key}, n, now + @open_ms}}]}
          ]) == 1
    end
  end

  def record(key, :ok) do
    if :ets.member(@table, key), do: :ets.delete(@table, key)
    :ok
  end

  def record(key, status) when status in @counted do
    if :ets.update_counter(@table, key, {2, 1}, {key, 0, nil}) >= @failures,
      do: :ets.update_element(@table, key, {3, now_ms() + @open_ms})

    :ok
  end

  def record(_key, _status), do: :ok

  defp now_ms, do: System.monotonic_time(:millisecond)
end
