defmodule Ket.Scripts.Bridge.Registry do
  @moduledoc false
  # Owns the bridge tables: `:ket_bridge_ctx` `{inv, ctx, put_at_ms}`,
  # `:ket_bridge_calls` `{inv, calls, net_fetch, appdb_query, response_bytes, secrets, failed}` (03 §5.3 counters;
  # `secrets` counts the secret values handed to or substituted for the invocation, `failed` the calls that
  # returned an error, for the hook output cache), `:ket_bridge_bundles` `{key, bundle}`
  # and the script egress policy cache (`Ket.Scripts.EgressPolicy`). Rows of finished invocations are swept (the
  # in-flight row is gone).
  #
  # The plaintext of those secret values (03 §11 log redaction) lives only in this process's state,
  # `%{inv => %{name => value}}`, never in an ETS table; it is swept with the invocation's rows.
  use GenServer

  alias Ket.Scripts.EgressPolicy

  @ctx :ket_bridge_ctx
  @calls :ket_bridge_calls
  @bundles :ket_bridge_bundles
  @sweep_ms 5_000
  # the dispatcher may register the context a moment before it inserts the in-flight row
  @young_ms 10_000
  @required [:env_id, :project_id, :org_id, :scv_id]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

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

  @counters %{
    bridge_calls: 2,
    net_fetch: 3,
    appdb_query: 4,
    response_bytes: 5,
    secrets: 6,
    failed: 7
  }

  @doc "Counts one call of `inv` and returns the new total."
  def count_call(inv), do: count(inv, :bridge_calls, 1)

  @doc "Adds `by` to counter `name` (#{inspect(Map.keys(@counters))}) of `inv`; returns the new total."
  def count(inv, name, by),
    do:
      :ets.update_counter(@calls, inv, {Map.fetch!(@counters, name), by}, {inv, 0, 0, 0, 0, 0, 0})

  @doc "Records secret values (`%{name => value}`) that reached invocation `inv`, for `secrets/1`; every value is kept."
  def track_secrets(_inv, subs) when map_size(subs) == 0, do: :ok

  def track_secrets(inv, subs) do
    :ok = GenServer.call(__MODULE__, {:track, inv, subs})
    count(inv, :secrets, map_size(subs))
    :ok
  catch
    # the exit reason quotes the call args (the plaintexts), so it must never reach a crash log
    :exit, _ ->
      {:error,
       Ket.Error.new(:unavailable, "the bridge registry did not record the secret values")}
  end

  @doc """
  The secret values that reached `inv` as `%{value => name}` (keyed by value: a rotated secret keeps its older
  value too); a counter lookup when there are none.
  """
  def secrets(inv) do
    case :ets.lookup(@calls, inv) do
      [{_, _, _, _, _, n, _}] when n > 0 -> GenServer.call(__MODULE__, {:secrets, inv})
      _ -> %{}
    end
  rescue
    ArgumentError -> %{}
  catch
    :exit, _ -> %{}
  end

  @doc "Whether a bridge call of `inv` returned an error (03 §6.4: its result is not cached)."
  def failed?(inv) do
    case :ets.lookup(@calls, inv) do
      [{_, _, _, _, _, _, n}] -> n > 0
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  def put_bundle(key, bundle) do
    :ets.insert(@bundles, {key, bundle})
    :ok
  end

  def drop_bundle(key) do
    :ets.delete(@bundles, key)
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
    :ets.new(EgressPolicy.table(), opts)
    Phoenix.PubSub.subscribe(Ket.PubSub, EgressPolicy.topic())
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_call({:track, inv, subs}, _from, st),
    do: {:reply, :ok, Map.update(st, inv, by_value(subs), &Map.merge(&1, by_value(subs)))}

  def handle_call({:secrets, inv}, _from, st), do: {:reply, Map.get(st, inv, %{}), st}

  defp by_value(subs), do: Map.new(subs, fn {name, v} -> {v, name} end)

  @impl true
  def handle_info(:sweep, st) do
    now = System.monotonic_time(:millisecond)

    for {inv, _, at} <- :ets.tab2list(@ctx), now - at > @young_ms, not live?(inv) do
      :ets.delete(@ctx, inv)
      :ets.delete(@calls, inv)
    end

    # a call counted just after its context was swept leaves a counter with no context
    for {inv, _, _, _, _, _, _} <- :ets.tab2list(@calls),
        not :ets.member(@ctx, inv),
        not live?(inv),
        do: :ets.delete(@calls, inv)

    # secrets go with the counters: a live counter row keeps them, so a late log line is still scrubbed
    st = Map.filter(st, fn {inv, _} -> :ets.member(@calls, inv) or live?(inv) end)

    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, st}
  end

  def handle_info({:script_egress, project_id}, st) do
    EgressPolicy.invalidate(project_id)
    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}

  # plaintext secrets never show up in crash reports or :sys.get_state dumps
  @impl true
  def format_status(status), do: Map.update(status, :state, nil, fn _ -> :redacted end)

  defp live?(inv), do: :ets.member(:ket_inflight, inv)
end
