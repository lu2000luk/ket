defmodule Ket.Ingest.RateLimit do
  @moduledoc """
  ETS token buckets (02 §6.3): per key (pk 2,000 ev/s sustained, 10,000 burst; sk 20,000/100,000) and per client IP
  for pk (300/1,500). A request costs its event count. Buckets hold millitokens and are updated by compare-and-swap
  (`:ets.select_replace/2` on the exact old row), so concurrent requests never double-spend.

  Limits are per node: the `limit / edge_count` split without Valkey (01 §7.4) is not applied.
  Override with `config :ket, :ingest, rates: %{pk: {rate, burst}, sk: ..., ip: ...}`.
  """

  @table :ket_ingest_rate
  @idle_ms 60_000
  @defaults %{pk: {2_000, 10_000}, sk: {20_000, 100_000}, ip: {300, 1_500}}

  @doc false
  def table, do: @table

  @doc false
  def create, do: :ets.new(@table, [:set, :public, :named_table, write_concurrency: true])

  @doc """
  Takes `cost` events from the key's bucket (and the IP's, for pk). `import?` removes the burst allowance
  (`/i/v1/import`, 02 §5.1). `{:error, seconds}` is the `Retry-After`.
  """
  @spec check(%{kind: :pk | :sk, key_id: String.t()}, String.t(), pos_integer(), boolean()) ::
          :ok | {:error, pos_integer()}
  def check(%{kind: kind, key_id: key_id}, ip, cost, import? \\ false) do
    {rate, burst} = limit(kind)
    burst = if import?, do: rate, else: burst

    with :ok <- take({:key, key_id}, cost, rate, burst) do
      if kind == :pk,
        do: take({:ip, ip}, cost, elem(limit(:ip), 0), elem(limit(:ip), 1)),
        else: :ok
    end
  rescue
    # the table owner is restarting: fail open, the key was authenticated and the WAL still bounds the node
    ArgumentError -> :ok
  end

  @doc false
  def sweep do
    cutoff = now() - @idle_ms
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
  end

  defp limit(kind) do
    rates = Application.get_env(:ket, :ingest, [])[:rates] || %{}
    share(Map.get(rates, kind, @defaults[kind]), max(length(Ket.Cluster.members(:edge)), 1))
  end

  @doc false
  def share({rate, burst}, nodes), do: {max(div(rate, nodes), 1), max(div(burst, nodes), 1)}

  # a batch larger than the burst could never pass: it takes the whole bucket instead
  defp take(key, cost, rate, burst), do: take_milli(key, min(cost, burst) * 1000, rate, burst)

  defp take_milli(key, cost, rate, burst) do
    now = now()

    case :ets.lookup(@table, key) do
      [] ->
        if :ets.insert_new(@table, {key, burst * 1000 - cost, now}),
          do: :ok,
          else: take_milli(key, cost, rate, burst)

      [{_, tokens, last}] ->
        # `rate` events/s = `rate` millitokens/ms
        have = min(burst * 1000, tokens + max(now - last, 0) * rate)

        cond do
          have < cost -> {:error, max(1, ceil((cost - have) / rate / 1000))}
          swap(key, tokens, last, have - cost, now) -> :ok
          true -> take_milli(key, cost, rate, burst)
        end
    end
  end

  defp swap(key, tokens, last, new_tokens, now) do
    ms = [{{:"$1", tokens, last}, [{:"=:=", :"$1", {:const, key}}], [{{:"$1", new_tokens, now}}]}]
    :ets.select_replace(@table, ms) == 1
  end

  defp now, do: System.monotonic_time(:millisecond)
end
