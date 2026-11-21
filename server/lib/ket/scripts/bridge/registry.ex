defmodule Ket.Scripts.Bridge.Registry do
  @moduledoc false
  # Owns the bridge tables: `:ket_bridge_ctx` `{inv, ctx, put_at_ms}`, `:ket_bridge_calls` `{inv, n}`,
  # `:ket_bridge_bundles` `{key, bundle}`. Rows of finished invocations are swept (the in-flight row is gone).
  use GenServer

  @ctx :ket_bridge_ctx
  @calls :ket_bridge_calls
  @bundles :ket_bridge_bundles
  @sweep_ms 5_000
  # the dispatcher may register the context a moment before it inserts the in-flight row
  @young_ms 10_000
  @required [:env_id, :project_id, :org_id, :scv_id]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  def put_context(inv, ctx) when is_binary(inv) and is_map(ctx) do
    for k <- @required, not is_binary(ctx[k]), do: raise(ArgumentError, "context needs #{k}")
    ctx = Map.merge(%{capabilities: [], variant: :sync}, ctx)

    unless ctx.variant in [:sync, :background, :durable],
      do: raise(ArgumentError, "unknown variant #{inspect(ctx.variant)}")

    :ets.insert(@ctx, {inv, ctx, System.monotonic_time(:millisecond)})
    :ok
  end

  def context(inv) do
    case :ets.lookup(@ctx, inv) do
      [{_, ctx, _}] -> {:ok, ctx}
      [] -> :error
    end
  end

  @doc "Counts one call of `inv` and returns the new total."
  def count_call(inv), do: :ets.update_counter(@calls, inv, 1, {inv, 0})

  def put_bundle(key, bundle) do
    :ets.insert(@bundles, {key, bundle})
    :ok
  end

  def bundle(key) do
    case :ets.lookup(@bundles, key) do
      [{_, b}] -> {:ok, b}
      [] -> :error
    end
  end

  @impl true
  def init(_) do
    opts = [:named_table, :public, :set, read_concurrency: true]
    for t <- [@ctx, @calls, @bundles], do: :ets.new(t, [{:write_concurrency, true} | opts])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, st) do
    now = System.monotonic_time(:millisecond)

    for {inv, _, at} <- :ets.tab2list(@ctx), now - at > @young_ms, not live?(inv) do
      :ets.delete(@ctx, inv)
      :ets.delete(@calls, inv)
    end

    # a call counted just after its context was swept leaves a counter with no context
    for {inv, _} <- :ets.tab2list(@calls),
        not :ets.member(@ctx, inv),
        not live?(inv),
        do: :ets.delete(@calls, inv)

    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp live?(inv), do: :ets.member(:ket_inflight, inv)
end
