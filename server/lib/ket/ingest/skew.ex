defmodule Ket.Ingest.Skew do
  @moduledoc """
  Retry-stable clock-skew offsets (02 §6.5 step 2, §6.7). A skewed client's offset is `received_at - sent_at`, and
  a retried batch (same bytes, so the same `sent_at` and `batch_id`) arrives later, which would shift every `ts`
  and change the dedup sort key. The first offset applied to a `(env, batch_id)` is memoized for 1 h and reused
  by its retries on this node; past the memo it is rounded to whole seconds, so a retry elsewhere moves `ts` by
  at most the change in transit time rounded (layer (a) and (b) dedup still catch exact retries).

  Only skewed batches (offset ≠ 0) are stored, at most 200,000 (a new one past that is not memoized). Swept by
  `Ket.Ingest.Tables`.
  """

  @table :ket_ingest_skew
  @ttl_ms 3_600_000
  @max 200_000

  @doc false
  def create, do: :ets.new(@table, [:set, :public, :named_table, write_concurrency: true])

  @doc "The offset to apply: the memoized one of `batch_id`, else `offset` (memoized when non-zero)."
  @spec stable(String.t(), binary() | nil, integer()) :: integer()
  def stable(_env_id, _batch_id, 0), do: 0
  def stable(_env_id, nil, offset), do: round_s(offset)

  def stable(env_id, batch_id, offset) do
    key = {env_id, batch_id}
    offset = round_s(offset)

    case :ets.lookup(@table, key) do
      [{_, memo, _}] ->
        memo

      [] ->
        if :ets.info(@table, :size) < @max,
          do: :ets.insert_new(@table, {key, offset, System.monotonic_time(:millisecond)})

        case :ets.lookup(@table, key) do
          [{_, memo, _}] -> memo
          [] -> offset
        end
    end
  rescue
    ArgumentError -> round_s(offset)
  end

  defp round_s(offset), do: div(offset + if(offset < 0, do: -500, else: 500), 1000) * 1000

  @doc false
  def sweep do
    cutoff = System.monotonic_time(:millisecond) - @ttl_ms
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
  rescue
    ArgumentError -> 0
  end
end
