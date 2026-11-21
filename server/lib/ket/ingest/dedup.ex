defmodule Ket.Ingest.Dedup do
  @moduledoc """
  The edge `batch_id` cache (02 §6.7 layer a): a retried batch within 5 minutes answers `duplicate: true` without
  decoding. An id is recorded only after the WAL acknowledged the batch.

  shortcut: no 2M-entry cap (02 §6.3); the 5-minute sweep and the per-key rate limit bound it, add the cap with the WAL.
  """

  @table :ket_ingest_dedup
  @window_ms 300_000
  @slice_ms 60_000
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

  @spec seen?(String.t(), binary() | nil) :: boolean()
  def seen?(_env_id, nil), do: false

  def seen?(env_id, batch_id) do
    case :ets.lookup(@table, {env_id, batch_id}) do
      [{_, expires}] -> expires > now()
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  @spec put(String.t(), binary() | nil) :: :ok
  def put(_env_id, nil), do: :ok

  def put(env_id, batch_id) do
    shed()
    :ets.insert(@table, {{env_id, batch_id}, now() + @window_ms})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # an entry's expiry orders by insertion, so "oldest slice" is a rising expiry cutoff
  defp shed do
    max = Application.get_env(:ket, :ingest, [])[:dedup_max] || @default_max

    if :ets.info(@table, :size) >= max do
      now = now()

      Enum.find(1..div(@window_ms, @slice_ms), fn k ->
        :ets.select_delete(@table, [{{:_, :"$1"}, [{:"=<", :"$1", now + k * @slice_ms}], [true]}])
        :ets.info(@table, :size) < max
      end)
    end
  end

  @doc false
  def sweep, do: :ets.select_delete(@table, [{{:_, :"$1"}, [{:<, :"$1", now()}], [true]}])

  defp now, do: System.monotonic_time(:millisecond)
end
