defmodule KetWeb.Edge.ComputedSubscriptions do
  @moduledoc """
  The per-node fan-out and admission process of computed push (02 §11.3 `Ket.Computed.Subscriptions`).

  - Admission is serialized here, so the caps of `KetWeb.Edge.ComputedStream` are exact per node: connections per env
    and per `(pk key, client address)` (an IPv6 address counts by its /64). Every admitted connection is monitored and
    its counts drop when it exits.
  - The node subscribes once to `Ket.Computed.topic/1` of each env with at least one local connection, and sends each
    change only to the connections registered (in the `KetWeb.Edge.ComputedStream` registry) under
    `{env_id, key, usr_ | nil}`.
  - A connection whose mailbox holds more than `max_queue` messages (a blocked or slow consumer) is killed instead of
    being sent more.

  Deviation: the writer still broadcasts on the env's PubSub topic, so every node gets one message per write (not only
  the `:pg` members of 02 §11.3); each node then dispatches only to interested connections.
  """
  use GenServer

  alias Ket.{Computed, Error}
  alias KetWeb.Edge.ComputedStream

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Admits the calling process under the caps (again on a re-`auth`, replacing its earlier accounting)."
  @spec admit(map(), String.t()) :: :ok | {:error, Error.t()}
  def admit(auth, ip), do: GenServer.call(__MODULE__, {:admit, auth.env_id, ip_key(auth, ip)})

  @doc "Undoes `admit/2` for the calling process."
  def release, do: GenServer.call(__MODULE__, :release)

  defp ip_key(%{kind: :pk, key_id: key_id}, ip), do: {key_id, prefix(ip)}
  defp ip_key(_auth, _ip), do: nil

  # an IPv6 client usually owns a whole /64
  @doc false
  def prefix(ip) do
    case :inet.parse_strict_address(String.to_charlist(ip)) do
      {:ok, {a, b, c, d, _, _, _, _}} -> "#{:inet.ntoa({a, b, c, d, 0, 0, 0, 0})}/64"
      _ -> ip
    end
  end

  @impl true
  def init(_), do: {:ok, %{conns: %{}, envs: %{}, ips: %{}}}

  @impl true
  def handle_call({:admit, env, ip}, {pid, _}, st) do
    st = remove(st, pid)

    cond do
      Map.get(st.envs, env, 0) >= ComputedStream.config(:env_max) ->
        {:reply,
         {:error,
          Error.new(:unavailable, "too many computed streams in this environment", %{
            retry_after: 60
          })}, st}

      ip != nil and Map.get(st.ips, ip, 0) >= ComputedStream.config(:max_per_ip) ->
        {:reply,
         {:error,
          Error.new(:rate_limited, "too many computed streams from this address for this key")},
         st}

      true ->
        if not Map.has_key?(st.envs, env),
          do: Phoenix.PubSub.subscribe(Ket.PubSub, Computed.topic(env))

        st = %{
          st
          | conns: Map.put(st.conns, pid, {Process.monitor(pid), env, ip}),
            envs: Map.update(st.envs, env, 1, &(&1 + 1)),
            ips: if(ip, do: Map.update(st.ips, ip, 1, &(&1 + 1)), else: st.ips)
        }

        {:reply, :ok, st}
    end
  end

  def handle_call(:release, {pid, _}, st), do: {:reply, :ok, remove(st, pid)}

  @impl true
  def handle_info({:computed_changed, %{env_id: env, key: key, user_id: user}} = msg, st) do
    max = ComputedStream.config(:max_queue)

    Registry.dispatch(ComputedStream, {env, key, user}, fn entries ->
      for {pid, _} <- entries, do: deliver(pid, msg, env, max)
    end)

    {:noreply, st}
  end

  def handle_info({:DOWN, _, :process, pid, _}, st), do: {:noreply, remove(st, pid)}
  def handle_info(_msg, st), do: {:noreply, st}

  defp deliver(pid, msg, env, max) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n >= max ->
        Process.exit(pid, :kill)

        :telemetry.execute([:ket, :computed, :stream, :rejected], %{count: 1}, %{
          env_id: env,
          pid: pid,
          reason: :slow_consumer
        })

      {:message_queue_len, _} ->
        send(pid, msg)

      nil ->
        :ok
    end
  end

  defp remove(st, pid) do
    case Map.pop(st.conns, pid) do
      {nil, _} ->
        st

      {{ref, env, ip}, conns} ->
        Process.demonitor(ref, [:flush])
        %{st | conns: conns, envs: dec(st.envs, env, true), ips: dec(st.ips, ip, false)}
    end
  end

  defp dec(counts, nil, _topic?), do: counts

  defp dec(counts, k, topic?) do
    case Map.fetch!(counts, k) do
      1 ->
        if topic?, do: Phoenix.PubSub.unsubscribe(Ket.PubSub, Computed.topic(k))
        Map.delete(counts, k)

      n ->
        Map.put(counts, k, n - 1)
    end
  end
end
