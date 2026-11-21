defmodule Ket.Ingest.Tail do
  @moduledoc """
  Live event tail (02 §6.9, 08 §2.7): the edge publishes a sample of the accepted events of an env on the PubSub topic
  `tail:<env_id>:events` while someone, on any node, is subscribed; viewer connections get them through this per-node
  process.

  - Publish (`publish/2`, in the request process after the response): one `:pg` lookup of the env's group; with
    nobody subscribed nothing else happens. Otherwise at most `sample_rate` (1,000) events per second per env per
    node become rows, sent with `Phoenix.PubSub.broadcast/3` (cluster-wide: the viewer may be on an api node) as
    `{:ket_tail, env_id, rows, sampled_out}`, `sampled_out` being the events of this batch over the budget.
  - A row is the event as appended to the WAL (after consent, so anonymized and hashed values stay that way; the
    event tuple never holds the client IP): `event, ts, uuid, distinct_id, anonymous_id, app_user_id, session_id,
    verified, groups (type => key), properties, truncated`. `properties` (JSON text) over 1536 bytes are elided (`properties: null,
    truncated: true`), so a row stays under 2 kB.
  - Subscribe (`admit/2`, by the connection process): per node at most `env_max` (20) connections per env and
    `per_credential` (5) per member or API key, else `tail_limit`. The first local connection of an env joins this
    process to the env's `:pg` group and PubSub topic, the last one leaves both. Each message goes to the env's local
    connections; one whose mailbox already holds `max_queue` (100) messages is killed instead (slow consumer).

  Config `config :ket, #{inspect(__MODULE__)}`: `sample_rate`, `env_max`, `per_credential`, `max_queue`.
  Telemetry: `[:ket, :ingest, :tail, :slow_consumer]` (`%{count: 1}`, `%{env_id}`).

  Shortcut: the caps are counted per node, not cluster-wide (as computed push); add a cluster count when e2e/tail
  needs it.
  """
  use GenServer

  alias Ket.Error

  @scope Ket.Ingest.TailScope
  @table :ket_ingest_tail
  @max_props 1536
  @defaults [sample_rate: 1000, env_max: 20, per_credential: 5, max_queue: 100]

  @doc "The `:pg` scope and the per-node fan-out process; started on every node by `Ket.Application`."
  def child_spec(_) do
    children = [
      %{id: @scope, start: {:pg, :start_link, [@scope]}},
      %{id: __MODULE__, start: {__MODULE__, :start_link, [nil]}}
    ]

    %{
      id: __MODULE__.Supervisor,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }
  end

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc false
  def config(name),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), name, @defaults[name])

  @doc "The PubSub topic of an env's event tail (01 §7.2)."
  @spec topic(String.t()) :: String.t()
  def topic(env_id), do: "tail:" <> env_id <> ":events"

  # --- publish (edge) --------------------------------------------------------------------------------------------

  @doc "Publishes a sample of `events` (accepted, normalized) when the env has a subscriber on any node."
  @spec publish(String.t(), [Ket.Ingest.event()]) :: :ok
  def publish(env_id, events) do
    if :pg.get_members(@scope, env_id) != [] do
      n = length(events)
      allowed = budget(env_id, n)
      rows = events |> Enum.take(allowed) |> Enum.map(&row/1)

      Phoenix.PubSub.broadcast(
        Ket.PubSub,
        topic(env_id),
        {:ket_tail, env_id, rows, n - allowed}
      )
    end

    :ok
  end

  # a per-second window per env; a reset racing at the second boundary only shifts the sample a little
  defp budget(env_id, n) do
    sec = System.monotonic_time(:second)

    case :ets.lookup(@table, env_id) do
      [{_, ^sec, _}] -> :ok
      _ -> :ets.insert(@table, {env_id, sec, 0})
    end

    after_n = :ets.update_counter(@table, env_id, {3, n})
    n |> min(config(:sample_rate) - (after_n - n)) |> max(0)
  end

  @doc false
  # the WAL form of an event with group columns (`Ket.Groups.enrich/2`) shows as the event itself
  def row({ev, %{}}), do: row(ev)

  def row(
        {name, ts, anon, app, ses, _ctx, _consent, uuid, props, _set, _once, _unset, groups,
         verified}
      ) do
    big? = is_binary(props) and byte_size(props) > @max_props

    %{
      event: name,
      ts: ts |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      uuid: uuid(uuid),
      distinct_id: app || anon,
      anonymous_id: anon,
      app_user_id: app,
      session_id: uuid(ses),
      verified: verified,
      groups: Map.new(groups),
      # the JSON text as stored; the stream embeds it without decoding
      properties: if(big?, do: nil, else: props),
      truncated: big?
    }
  end

  defp uuid(<<_::128>> = bin), do: Ecto.UUID.load!(bin)
  defp uuid(_), do: nil

  # --- subscribe (viewer connections) ----------------------------------------------------------------------------

  @doc """
  Admits the calling process as a tail connection of `env_id` for `credential` (the member or key it authenticated
  as) under the caps; it then receives `{:ket_tail, env_id, rows, sampled_out}` until `release/0` or its exit.
  """
  @spec admit(String.t(), term()) :: :ok | {:error, Error.t()}
  def admit(env_id, credential), do: GenServer.call(__MODULE__, {:admit, env_id, credential})

  @doc "Undoes `admit/2` for the calling process (it may serve another request on a keep-alive connection)."
  @spec release() :: :ok
  def release, do: GenServer.call(__MODULE__, :release)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    {:ok, %{conns: %{}, envs: %{}, creds: %{}}}
  end

  @impl true
  def handle_call({:admit, env, cred}, {pid, _}, st) do
    st = remove(st, pid)
    local = Map.get(st.envs, env, MapSet.new())

    cond do
      MapSet.size(local) >= config(:env_max) ->
        {:reply, {:error, limit("too many live tails of this environment")}, st}

      Map.get(st.creds, cred, 0) >= config(:per_credential) ->
        {:reply, {:error, limit("too many live tails for this credential")}, st}

      true ->
        if MapSet.size(local) == 0 do
          :ok = :pg.join(@scope, env, self())
          :ok = Phoenix.PubSub.subscribe(Ket.PubSub, topic(env))
        end

        st = %{
          st
          | conns: Map.put(st.conns, pid, {Process.monitor(pid), env, cred}),
            envs: Map.put(st.envs, env, MapSet.put(local, pid)),
            creds: Map.update(st.creds, cred, 1, &(&1 + 1))
        }

        {:reply, :ok, st}
    end
  end

  def handle_call(:release, {pid, _}, st), do: {:reply, :ok, remove(st, pid)}

  @impl true
  def handle_info({:ket_tail, env, _rows, _skipped} = msg, st) do
    max = config(:max_queue)

    st =
      st.envs
      |> Map.get(env, [])
      |> Enum.reduce(st, fn pid, st ->
        if deliver(pid, msg, env, max) == :killed, do: remove(st, pid), else: st
      end)

    {:noreply, st}
  end

  def handle_info({:DOWN, _, :process, pid, _}, st), do: {:noreply, remove(st, pid)}
  def handle_info(_msg, st), do: {:noreply, st}

  defp deliver(pid, msg, env, max) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n >= max ->
        Process.exit(pid, :kill)
        :telemetry.execute([:ket, :ingest, :tail, :slow_consumer], %{count: 1}, %{env_id: env})
        :killed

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

      {{ref, env, cred}, conns} ->
        Process.demonitor(ref, [:flush])
        local = st.envs |> Map.fetch!(env) |> MapSet.delete(pid)

        envs =
          if MapSet.size(local) == 0 do
            :pg.leave(@scope, env, self())
            Phoenix.PubSub.unsubscribe(Ket.PubSub, topic(env))
            Map.delete(st.envs, env)
          else
            Map.put(st.envs, env, local)
          end

        creds =
          case Map.fetch!(st.creds, cred) do
            1 -> Map.delete(st.creds, cred)
            n -> Map.put(st.creds, cred, n - 1)
          end

        %{st | conns: conns, envs: envs, creds: creds}
    end
  end

  defp limit(msg), do: Error.new(:tail_limit, msg)
end
