defmodule Ket.Ingest.Dedup do
  @moduledoc """
  The edge `batch_id` cache (02 §6.7 layer a): a retried batch within 5 minutes answers `duplicate: true` without
  decoding. An id is recorded only after the WAL acknowledged the batch. At most `dedup_max` (2M, 02 §6.3) entries:
  at the cap the oldest are dropped early.
  """

  @table :ket_ingest_dedup
  @window_ms 300_000
  @lock_ms 60_000
  @sample 1000
  @default_max 2_000_000

  @doc false
  def create,
    do:
      :ets.new(@table, [
        :set,
        :public,
        :named_table,
        read_concurrency: true,
        write_concurrency: true
      ])

  @spec seen?(String.t(), term()) :: boolean()
  def seen?(_env_id, nil), do: false

  def seen?(env_id, batch_id) do
    case :ets.lookup(@table, {env_id, batch_id}) do
      [{_, expires}] -> expires > now()
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc "Records `id` (a batch id, or any term another edge cache keys by) for `window_ms` (default 5 min)."
  @spec put(String.t(), term(), pos_integer()) :: :ok
  def put(env_id, id, window_ms \\ @window_ms)
  def put(_env_id, nil, _window_ms), do: :ok

  def put(env_id, batch_id, window_ms) do
    shed()
    :ets.insert(@table, {{env_id, batch_id}, now() + window_ms})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # At the cap one caller at a time (the `:shed` row is the lock; it expires, so the sweep frees it after a crash)
  # drops the oldest entries down to 90 % of the cap: an expiry orders by insertion, and the cutoff is estimated from
  # a sample in hash order, so it is one sample and one scan, not a scan per request.
  defp shed do
    max = Application.get_env(:ket, :ingest, [])[:dedup_max] || @default_max
    size = :ets.info(@table, :size)

    if size >= max and :ets.insert_new(@table, {:shed, now() + @lock_ms}) do
      try do
        drop(size, size - div(max * 9, 10))
      after
        :ets.delete(@table, :shed)
      end
    end
  end

  defp drop(size, n) do
    case :ets.select(@table, [{{{:_, :_}, :"$1"}, [], [:"$1"]}], @sample) do
      {sample, _} ->
        sample = Enum.sort(sample)
        cutoff = Enum.at(sample, min(ceil(length(sample) * n / size), length(sample)) - 1)
        :ets.select_delete(@table, [{{{:_, :_}, :"$1"}, [{:"=<", :"$1", cutoff}], [true]}])

      :"$end_of_table" ->
        0
    end
  end

  @doc false
  def sweep, do: :ets.select_delete(@table, [{{:_, :"$1"}, [{:<, :"$1", now()}], [true]}])

  defp now, do: System.monotonic_time(:millisecond)
end
