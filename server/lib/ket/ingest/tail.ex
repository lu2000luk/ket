defmodule Ket.Ingest.Tail do
  @moduledoc """
  Live tails (02 §6.9, 08 §2.7): the edge publishes a sample of what an env accepts on the PubSub topic
  `tail:<env_id>:<stream>` while someone, on any node, is subscribed; viewer connections get it through this
  per-node process. Streams: `events` (accepted events), `warnings` (ingestion warnings as they are counted,
  `Ket.Ingest.Warnings`), `crashes` (accepted crash reports), and `ai_requests`, `invocations` (script
  invocations), `scripts` (script log lines, `Ket.Scripts.Observe`), `feedback` for their owners to publish with
  `publish_rows/3`.

  - Publish (`publish/2` for events, `publish_rows/3` for the others; in the request process): one `:pg` lookup of
    the stream's group; with nobody subscribed nothing else happens. Otherwise at most `sample_rate` (1,000) rows
    per second per env and stream per node are sent with `Phoenix.PubSub.broadcast/3` (cluster-wide: the viewer may
    be on an api node) as `{:ket_tail, key, rows, sampled_out}`, `key` being the env id for `events` and
    `{env_id, stream}` for the others, `sampled_out` the rows of this call over the budget.
  - An event row is the event as appended to the WAL (after consent and governance, so anonymized, hashed and
    dropped values stay that way; the event tuple never holds the client IP): `event, ts, uuid, distinct_id,
    anonymous_id, app_user_id, user_id (usr_), session_id, verified, groups (type => key), columns (the promoted
    context `os`, `browser`, `country_code`, `url`, ... that enrichment moved out of properties), properties, set,
    set_once, truncated`. When `properties`, `set` and `set_once` (JSON text) together exceed 1536 bytes they are
    elided (`null`, `truncated: true`), so a row stays under 2 kB.
  - Subscribe (`admit/3`, by the connection process): per node at most `env_max` (20) connections per env (08
    §2.7); cluster-wide at most `per_credential` (5) per member or API key and `cluster_env_max` (100) per env,
    counted through `:pg` groups every node sees (two nodes admitting at the same instant may overshoot by one each),
    else `tail_limit`. The first local connection of a stream joins this process to its `:pg` group and PubSub
    topic, the last one leaves both. Each message goes to the stream's local connections; one whose mailbox already
    holds `max_queue` (100) messages is killed instead (slow consumer).

  Config `config :ket, #{inspect(__MODULE__)}`: `sample_rate`, `env_max`, `per_credential`, `cluster_env_max`,
  `max_queue`. Telemetry: `[:ket, :ingest, :tail, :slow_consumer]` (`%{count: 1}`, `%{env_id}`).
  """
  use GenServer

  alias Ket.Error

  @scope Ket.Ingest.TailScope
  @table :ket_ingest_tail
  @max_props 1536
  @streams ~w(events warnings crashes ai_requests invocations scripts feedback)
  @defaults [
    sample_rate: 1000,
    env_max: 20,
    per_credential: 5,
    cluster_env_max: 100,
    max_queue: 100
  ]
  @columns ~w(os os_version browser browser_version device_type device_model device_manufacturer app_version
    app_build app_namespace lib lib_version locale timezone country_code region city url host pathname referrer
    referring_domain screen_name utm_source utm_medium utm_campaign utm_content utm_term)a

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

  @doc "The tail streams."
  @spec streams() :: [String.t()]
  def streams, do: @streams

  @doc "The PubSub topic of an env's tail stream (01 §7.2)."
  @spec topic(String.t(), String.t()) :: String.t()
  def topic(env_id, stream \\ "events"), do: "tail:" <> env_id <> ":" <> stream

  # the :pg group and message key of a stream: the bare env id for events (the original stream)
  defp key(env_id, "events"), do: env_id
  defp key(env_id, stream), do: {env_id, stream}

  # --- publish (edge) --------------------------------------------------------------------------------------------

  @doc "True when `env_id`'s `stream` has a viewer on some node (one `:pg` read)."
  @spec subscribed?(String.t(), String.t()) :: boolean()
  def subscribed?(env_id, stream \\ "events") do
    :pg.get_members(@scope, key(env_id, stream)) != []
  rescue
    # the scope is not running (a node shutting down, a test without it)
    ArgumentError -> false
  end

  @doc """
  Publishes a sample of `events` (accepted, normalized, or their WAL form `{event, columns}`) when the env's
  events stream has a subscriber on any node.
  """
  @spec publish(String.t(), [Ket.Ingest.event() | {Ket.Ingest.event(), map()}]) :: :ok
  def publish(env_id, events) do
    if subscribed?(env_id), do: send_sample(env_id, "events", events, &event_row(env_id, &1))
    :ok
  end

  @doc """
  Publishes `rows` (JSON-encodable maps the caller keeps under 2 kB each) on `stream` of `env_id` when it has a
  subscriber, under the same per-second sample budget.
  """
  @spec publish_rows(String.t(), String.t(), [map()]) :: :ok
  def publish_rows(env_id, stream, rows) when stream in @streams do
    if subscribed?(env_id, stream), do: send_sample(env_id, stream, rows, & &1)
    :ok
  end

  defp send_sample(env_id, stream, items, to_row) do
    n = length(items)
    allowed = budget({env_id, stream}, n)
    rows = items |> Enum.take(allowed) |> Enum.map(to_row)

    Phoenix.PubSub.broadcast(
      Ket.PubSub,
      topic(env_id, stream),
      {:ket_tail, key(env_id, stream), rows, n - allowed}
    )
  end

  # a per-second window per env and stream; a reset racing at the second boundary only shifts the sample a little
  defp budget(k, n) do
    sec = System.monotonic_time(:second)

    case :ets.lookup(@table, k) do
      [{_, ^sec, _}] -> :ok
      _ -> :ets.insert(@table, {k, sec, 0})
    end

    after_n = :ets.update_counter(@table, k, {3, n})
    n |> min(config(:sample_rate) - (after_n - n)) |> max(0)
  end

  defp event_row(env_id, ev) do
    row = row(ev)
    Map.put(row, :user_id, user_id(env_id, row.anonymous_id, row.app_user_id))
  end

  defp user_id(_env, nil, nil), do: nil
  defp user_id(env, anon, nil), do: Ket.ID.derive_user(env, :anonymous, anon)
  defp user_id(env, _anon, app), do: Ket.ID.derive_user(env, :app_user, app)

  @doc false
  # an event row (see the moduledoc) without `user_id`, which needs the env
  def row({ev, %{} = cols}), do: Map.put(row(ev), :columns, columns(cols))

  def row(
        {name, ts, anon, app, ses, _ctx, _consent, uuid, props, set, once, _unset, groups,
         verified}
      ) do
    big? = size(props) + size(set) + size(once) > @max_props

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
      columns: %{},
      # the JSON text as stored; the stream embeds it without decoding
      properties: if(big?, do: nil, else: props),
      set: if(big? or not is_binary(set), do: nil, else: set),
      set_once: if(big? or not is_binary(once), do: nil, else: once),
      truncated: big?
    }
  end

  defp size(text) when is_binary(text), do: byte_size(text)
  defp size(_), do: 0

  defp columns(cols) do
    for c <- @columns, v = cols[c], is_binary(v) and v != "", into: %{}, do: {c, v}
  end

  @doc false
  # a crash row from the `{:crash_raw, record}` WAL entry of `Ket.Crashes.Ingest`
  def crash_row({:crash_raw, %{columns: c}}) do
    %{
      ts: c.ts |> DateTime.to_iso8601(),
      uuid: uuid(c.uuid),
      distinct_id: c.distinct_id,
      release: c.release,
      platform: c.platform,
      level: c.level,
      handled: c.handled == 1,
      exception_type: c.exception_type,
      message: String.slice(c.message, 0, 500),
      os: c.os,
      app_version: c.app_version,
      verified: c.identity_verified == 1
    }
  end

  defp uuid(<<_::128>> = bin), do: Ecto.UUID.load!(bin)
  defp uuid(_), do: nil

  # --- subscribe (viewer connections) ----------------------------------------------------------------------------

  @doc """
  Admits the calling process as a tail connection of `env_id`'s `stream` for `credential` (the member or key it
  authenticated as) under the caps; it then receives `{:ket_tail, key, rows, sampled_out}` until `release/0` or
  its exit.
  """
  @spec admit(String.t(), term(), String.t()) :: :ok | {:error, Error.t()}
  def admit(env_id, credential, stream \\ "events") when stream in @streams,
    do: GenServer.call(__MODULE__, {:admit, env_id, credential, stream})

  @doc "Undoes `admit/3` for the calling process (it may serve another request on a keep-alive connection)."
  @spec release() :: :ok
  def release, do: GenServer.call(__MODULE__, :release)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    {:ok, %{conns: %{}, groups: %{}, envs: %{}}}
  end

  @impl true
  def handle_call({:admit, env, cred, stream}, {pid, _}, st) do
    st = remove(st, pid)
    k = key(env, stream)
    local = Map.get(st.groups, k, MapSet.new())

    cond do
      Map.get(st.envs, env, 0) >= config(:env_max) ->
        {:reply, {:error, limit("too many live tails of this environment")}, st}

      length(:pg.get_members(@scope, {:tail_env, env})) >= config(:cluster_env_max) ->
        {:reply, {:error, limit("too many live tails of this environment")}, st}

      length(:pg.get_members(@scope, {:tail_cred, cred})) >= config(:per_credential) ->
        {:reply, {:error, limit("too many live tails for this credential")}, st}

      true ->
        if MapSet.size(local) == 0 do
          :ok = :pg.join(@scope, k, self())
          :ok = Phoenix.PubSub.subscribe(Ket.PubSub, topic(env, stream))
        end

        :ok = :pg.join(@scope, {:tail_env, env}, pid)
        :ok = :pg.join(@scope, {:tail_cred, cred}, pid)

        st = %{
          st
          | conns: Map.put(st.conns, pid, {Process.monitor(pid), env, stream, cred}),
            groups: Map.put(st.groups, k, MapSet.put(local, pid)),
            envs: Map.update(st.envs, env, 1, &(&1 + 1))
        }

        {:reply, :ok, st}
    end
  end

  def handle_call(:release, {pid, _}, st), do: {:reply, :ok, remove(st, pid)}

  @impl true
  def handle_info({:ket_tail, k, _rows, _skipped} = msg, st) do
    max = config(:max_queue)

    st =
      st.groups
      |> Map.get(k, [])
      |> Enum.reduce(st, fn pid, st ->
        if deliver(pid, msg, k, max) == :killed, do: remove(st, pid), else: st
      end)

    {:noreply, st}
  end

  def handle_info({:DOWN, _, :process, pid, _}, st), do: {:noreply, remove(st, pid)}
  def handle_info(_msg, st), do: {:noreply, st}

  defp deliver(pid, msg, k, max) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n >= max ->
        Process.exit(pid, :kill)
        env = if is_tuple(k), do: elem(k, 0), else: k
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

      {{ref, env, stream, cred}, conns} ->
        Process.demonitor(ref, [:flush])
        # a dead pid has left its groups already; leaving again is harmless
        :pg.leave(@scope, {:tail_env, env}, pid)
        :pg.leave(@scope, {:tail_cred, cred}, pid)
        k = key(env, stream)
        local = st.groups |> Map.fetch!(k) |> MapSet.delete(pid)

        groups =
          if MapSet.size(local) == 0 do
            :pg.leave(@scope, k, self())
            Phoenix.PubSub.unsubscribe(Ket.PubSub, topic(env, stream))
            Map.delete(st.groups, k)
          else
            Map.put(st.groups, k, local)
          end

        envs =
          case Map.fetch!(st.envs, env) do
            1 -> Map.delete(st.envs, env)
            n -> Map.put(st.envs, env, n - 1)
          end

        %{st | conns: conns, groups: groups, envs: envs}
    end
  end

  defp limit(msg), do: Error.new(:tail_limit, msg)
end
