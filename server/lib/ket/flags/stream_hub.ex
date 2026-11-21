defmodule Ket.Flags.StreamHub do
  @moduledoc """
  The per-node hub of flag streams (05 §6.4): admission under the caps, the patch ring and the fan-out to listeners.

  - Admission is serialized here, so the caps are exact per node: `env_max` streams per env (`503`, Retry-After 60)
    and `max_per_ip` per `ip_key` (the caller passes `{pk key id, client address}`, or nil for no per-IP cap;
    also `503`, so SDKs poll). Each admitted stream is a listener (ETS bag `{env_id, pid}`) and is monitored: it leaves when it exits.
  - The first stream of an env subscribes the node to `"flags_snapshot:" <> env_id` and takes the current payload as
    the base. The subscription stays for the node's life (an install has tens of envs), so the ring outlives the
    streams and a reconnecting SDK can replay.
  - On `{:flags_snapshot, env_id, version}` the new payload is diffed with the last one into one pre-encoded SSE
    `patch` event (`{version, base, upsert, delete, sets, setsDelete}`), kept in ETS for the last #{100} versions of
    the env. A change of `regex` or `segments` (renumbered tables the patch does not carry) empties the env's ring
    instead, so listeners and reconnects get a `put`. Listeners are then sent `{:flags_changed, env_id, version}`
    from a separate process, in batches of #{500} #{5} ms apart; a listener whose mailbox holds `max_queue` messages
    (a slow consumer) is killed instead.

  Config `config :ket, #{inspect(__MODULE__)}`: `env_max`, `max_per_ip`, `max_queue`, and `heartbeat_ms` (read by
  the streams).

  Shortcut: the caps are per node, not cluster-wide; add a cluster count when the F7 budget needs it.
  """
  use GenServer

  alias Ket.Error
  alias Ket.Flags.Snapshot

  @ring_size 100
  @batch 500
  @gap_ms 5
  @ring __MODULE__.Ring
  @listeners __MODULE__.Listeners
  @defaults [heartbeat_ms: 25_000, env_max: 50_000, max_per_ip: 20, max_queue: 1_000]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc false
  def config(name),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), name, @defaults[name])

  @doc "Admits the calling process as a listener of `env_id` under the caps."
  @spec admit(String.t(), term()) :: :ok | {:error, Error.t()}
  def admit(env_id, ip_key), do: GenServer.call(__MODULE__, {:admit, env_id, ip_key})

  @doc "Undoes `admit/2` for the calling process."
  def release, do: GenServer.call(__MODULE__, :release)

  @doc "The ring's patches of `env_id` newer than `version`, oldest first: `[{version, base, sse_event}]`."
  @spec patches(String.t(), integer() | nil) :: [{integer(), integer(), binary()}]
  def patches(env_id, version),
    do:
      :ets.select(@ring, [
        {{{env_id, :"$1"}, :"$2", :"$3"}, [{:>, :"$1", {:const, version}}],
         [{{:"$1", :"$2", :"$3"}}]}
      ])

  @doc """
  The patch from payload `old` to payload `new` (05 §6.4), or `:put` when one cannot express it (no `old`, or the
  `regex` or `segments` tables changed).
  """
  def diff(nil, _new), do: :put

  def diff(old, new) do
    if Map.take(old, ~w(regex segments)) != Map.take(new, ~w(regex segments)) do
      :put
    else
      was = Map.new(old["flags"], &{&1["key"], &1})
      now = MapSet.new(new["flags"], & &1["key"])

      %{
        "version" => new["version"],
        "base" => old["version"],
        "upsert" => for(f <- new["flags"], was[f["key"]] != f, do: f),
        "delete" => for(f <- old["flags"], f["key"] not in now, do: f["key"]),
        "sets" => Map.filter(new["sets"], fn {id, s} -> old["sets"][id] != s end),
        "setsDelete" =>
          old["sets"] |> Map.keys() |> Enum.reject(&Map.has_key?(new["sets"], &1)) |> Enum.sort()
      }
    end
  end

  @impl true
  def init(_) do
    :ets.new(@ring, [:ordered_set, :named_table, :protected, read_concurrency: true])
    :ets.new(@listeners, [:duplicate_bag, :named_table, :protected, read_concurrency: true])
    # feeds: %{env_id => {last payload | nil, ring versions newest first}}
    {:ok, %{conns: %{}, envs: %{}, ips: %{}, feeds: %{}}}
  end

  @impl true
  def handle_call({:admit, env, ip}, {pid, _}, st) do
    st = remove(st, pid)

    cond do
      Map.get(st.envs, env, 0) >= config(:env_max) ->
        {:reply,
         {:error,
          Error.new(:unavailable, "too many flag streams in this environment", %{retry_after: 60})},
         st}

      ip != nil and Map.get(st.ips, ip, 0) >= config(:max_per_ip) ->
        {:reply,
         {:error,
          Error.new(:unavailable, "too many flag streams from this address for this key", %{
            retry_after: 60
          })}, st}

      true ->
        :ets.insert(@listeners, {env, pid})

        st = %{
          feed(st, env)
          | conns: Map.put(st.conns, pid, {Process.monitor(pid), env, ip}),
            envs: Map.update(st.envs, env, 1, &(&1 + 1)),
            ips: if(ip, do: Map.update(st.ips, ip, 1, &(&1 + 1)), else: st.ips)
        }

        {:reply, :ok, st}
    end
  end

  def handle_call(:release, {pid, _}, st), do: {:reply, :ok, remove(st, pid)}

  @impl true
  def handle_info({:flags_snapshot, env, _version}, st) do
    with {last, ring} <- st.feeds[env],
         {:ok, %{payload: new, version: v}} <- Snapshot.payload(env),
         true <- last == nil or v > last["version"] do
      ring = record(env, diff(last, new), v, ring)
      fan_out(env, v)
      {:noreply, %{st | feeds: Map.put(st.feeds, env, {new, ring})}}
    else
      _ -> {:noreply, st}
    end
  end

  def handle_info({:DOWN, _, :process, pid, _}, st), do: {:noreply, remove(st, pid)}
  def handle_info(_msg, st), do: {:noreply, st}

  defp feed(st, env) do
    if Map.has_key?(st.feeds, env) do
      st
    else
      Phoenix.PubSub.subscribe(Ket.PubSub, "flags_snapshot:" <> env)

      base =
        case Snapshot.payload(env) do
          {:ok, %{payload: p}} -> p
          _ -> nil
        end

      %{st | feeds: Map.put(st.feeds, env, {base, []})}
    end
  end

  defp record(env, :put, _v, _ring) do
    :ets.match_delete(@ring, {{env, :_}, :_, :_})
    []
  end

  defp record(env, patch, v, ring) do
    data = ["id: ", Integer.to_string(v), "\nevent: patch\ndata: ", Jason.encode!(patch), "\n\n"]
    :ets.insert(@ring, {{env, v}, patch["base"], IO.iodata_to_binary(data)})
    {keep, drop} = Enum.split([v | ring], @ring_size)
    for old <- drop, do: :ets.delete(@ring, {env, old})
    keep
  end

  defp fan_out(env, v) do
    pids = for {_, pid} <- :ets.lookup(@listeners, env), do: pid
    msg = {:flags_changed, env, v}
    max = config(:max_queue)

    spawn(fn ->
      pids
      |> Enum.chunk_every(@batch)
      |> Enum.intersperse(:gap)
      |> Enum.each(fn
        :gap -> Process.sleep(@gap_ms)
        batch -> Enum.each(batch, &deliver(&1, msg, max))
      end)
    end)
  end

  defp deliver(pid, msg, max) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n >= max -> Process.exit(pid, :kill)
      {:message_queue_len, _} -> send(pid, msg)
      nil -> :ok
    end
  end

  defp remove(st, pid) do
    case Map.pop(st.conns, pid) do
      {nil, _} ->
        st

      {{ref, env, ip}, conns} ->
        Process.demonitor(ref, [:flush])
        :ets.delete_object(@listeners, {env, pid})
        %{st | conns: conns, envs: dec(st.envs, env), ips: dec(st.ips, ip)}
    end
  end

  defp dec(counts, nil), do: counts

  defp dec(counts, k) do
    case Map.fetch!(counts, k) do
      1 -> Map.delete(counts, k)
      n -> Map.put(counts, k, n - 1)
    end
  end
end
