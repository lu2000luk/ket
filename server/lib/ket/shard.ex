defmodule Ket.Shard do
  @moduledoc """
  Owner-routed per-key state on the `state` role (01 §7.3, D19).

  A key is `{env_id, subject}`: `{env_id, user_id}` for user state, or a generic subject (`{:cnv, id}`, `{:iss, id}`,
  `{:identity, p}`). Its owner is the `state` node with the highest `phash2({key, node})` (rendezvous hashing; the
  plan's 64-vnode ring is replaced by this: the same minimal movement on join/leave, no ring to build). Inside the
  owner the key maps to one of 256 partition GenServers (`phash2(key, 256)`), which holds the state in ETS and runs
  every operation on it one at a time, so counters are exact and CAS is a version compare.

  Operations are `{module, fun, args}` run as `apply(module, fun, [state | args])`, returning `{reply, state}`
  (`Ket.Shard.State` has the built-in ones). Options for writes:

    * `idem:` an id; the owner keeps the last 64 replies per key (persisted with the state), so a retry with the same
      id gets the first reply and applies nothing (02 §9.5, 03 §6.3).
    * `durable: true` replies only after the state is committed to the store. The default replies at once and the
      batched flush (≤ 50 ms or 500 dirty keys per partition) follows, so a crash of the owner loses at most that
      window (02 §9.5).
    * `timeout:` total ms including retries (default 5000).

  Persistence: the persisted part of each key's state (counters, versioned values, idem replies) is one row of the app
  DB table `shard_state` (`Ket.Shard.Store.DB`), written with a version check (a stale owner can never overwrite a
  newer row). Volatile parts (activity, profile cache) are never written and start empty after a handoff.

  Handoff (no increment lost or applied twice): before an owner loads a key it asks every other node it is
  connected to, plus every `state` member the caller sees (a node that just joined may not be connected to all yet),
  to release it; a holder flushes the key, drops it and acknowledges only after the commit. Owners also flush and drop
  keys they stop owning whenever membership changes, and a stopping node leaves the group first and then drains, so
  callers move on at once. Callers retry `moved`/`noproc`/`nodedown` until the deadline (01 §7.3); a timeout is
  returned, never retried, since the write may have applied. Residual gap: a holder that neither the owner nor the caller
  knows about is not asked; the version check then rejects the stale flush (its unflushed writes are lost, durable
  writes are retried by their callers).
  """
  use Boundary,
    deps: [Ket.Cluster, Ket.Error, Ket.ID, Ket.Repo],
    exports: [State, Store, ProfileSource]

  alias Ket.Shard.{Flusher, Member, Partition, State}

  @partitions 256
  @names List.to_tuple(for i <- 0..(@partitions - 1), do: :"ket_shard_#{i}")
  @hash_range 4_294_967_296
  @timeout 5_000
  @retry_ms 2
  @drain_ms 5_000
  @profile_timeout 5

  @type key :: {env_id :: String.t(), subject :: term()}
  @type op :: {module(), atom(), list()}

  @doc """
  The shard subtree: flusher, partitions, then the member process that joins the `state` group (so traffic only
  arrives once partitions run). Options (merged over `config :ket, Ket.Shard`): `store: {module, arg}` implementing
  `Ket.Shard.Store` (default `{Ket.Shard.Store.DB, []}`).
  """
  def child_spec(opts) do
    opts = Keyword.merge(Application.get_env(:ket, __MODULE__, []), opts)
    store = Keyword.get(opts, :store, {Ket.Shard.Store.DB, []})

    partitions =
      for i <- 0..(@partitions - 1), do: Supervisor.child_spec({Partition, {i, store}}, id: i)

    children = [
      {Flusher, store},
      %{
        id: :partitions,
        type: :supervisor,
        start: {Supervisor, :start_link, [partitions, [strategy: :one_for_one]]}
      },
      Member
    ]

    %{
      id: __MODULE__,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }
  end

  @doc "The owner node of `key` among `nodes` (default: this node's view of the `state` group), or nil if none."
  @spec owner(key(), [node()]) :: node() | nil
  def owner(key, nodes \\ Ket.Cluster.members(:state)) do
    case nodes do
      [] -> nil
      nodes -> Enum.max_by(nodes, &:erlang.phash2({key, &1}, @hash_range))
    end
  end

  @doc false
  def partition(key), do: :erlang.phash2(key, @partitions)
  @doc false
  def name(i), do: elem(@names, i)

  @doc "Runs `op` on the key's state at its owner, serialized with every other operation on that key."
  @spec run(key(), op(), keyword()) :: term()
  def run(key, op, opts \\ []) do
    deadline = now() + Keyword.get(opts, :timeout, @timeout)
    route(key, {:run, key, op, Keyword.take(opts, [:idem, :durable])}, deadline, nil)
  end

  @doc "Like `run/3` for an `op` that does not change state: a local owner answers from ETS without a message."
  @spec read(key(), op(), keyword()) :: term()
  def read(key, {m, f, a} = op, opts \\ []) do
    with true <- owner(key) == node(),
         [{_, state, _}] <- lookup(key) do
      m |> apply(f, [state | a]) |> elem(0)
    else
      _ -> run(key, op, opts)
    end
  end

  @doc "Fire-and-forget `run/3` (no reply, no retry; lost if the owner moves meanwhile)."
  @spec cast(key(), op()) :: :ok
  def cast(key, op) do
    view = Ket.Cluster.members(:state)

    case owner(key, view) do
      nil -> :ok
      node -> GenServer.cast({name(partition(key)), node}, {:run, key, op, [view: view]})
    end
  end

  @doc "Adds `by` to the counter `name` of `key`; returns the new value. Exact: one owner applies every increment."
  @spec incr(key(), term(), integer(), keyword()) :: {:ok, integer()} | {:error, Ket.Error.t()}
  def incr(key, name, by \\ 1, opts \\ []), do: run(key, {State, :incr, [name, by]}, opts)

  @doc "The counter `name` of `key` (0 if never incremented)."
  @spec count(key(), term(), keyword()) :: {:ok, integer()} | {:error, Ket.Error.t()}
  def count(key, name, opts \\ []), do: read(key, {State, :count, [name]}, opts)

  @doc "The versioned value `field` of `key`: `{value, version}`, or nil."
  @spec get(key(), term(), keyword()) ::
          {:ok, {term(), pos_integer()} | nil} | {:error, Ket.Error.t()}
  def get(key, field, opts \\ []), do: read(key, {State, :fetch, [field]}, opts)

  @doc """
  Sets `field` to `value` if its version is `expect` (0: the field must not exist). Returns the new version, or a
  `conflict` error with the current version in `details.version`.
  """
  @spec cas(key(), term(), non_neg_integer(), term(), keyword()) ::
          {:ok, pos_integer()} | {:error, Ket.Error.t()}
  def cas(key, field, expect, value, opts \\ []),
    do: run(key, {State, :cas, [field, expect, value]}, opts)

  @doc """
  Per-request activity aggregates (02 §6.9): `[{user_id, event, count, last_ts}]`, one cast per user. Volatile and
  lossy by design: it feeds `user_profile/3` and is repaired from ClickHouse when the profile is refetched.
  """
  @spec record_activity(String.t(), [{String.t(), String.t(), pos_integer(), integer()}]) :: :ok
  def record_activity(env_id, rows) do
    rows
    |> Enum.group_by(&elem(&1, 0), fn {_, event, count, ts} -> {event, count, ts} end)
    |> Enum.each(fn {user_id, events} ->
      cast({env_id, user_id}, {State, :activity, [events]})
    end)
  end

  @doc """
  Moves `from`'s counters and values into `to` (02 §8.3): counters add up, a value `to` already has wins (02 §9.5).
  Both steps are durable and idempotent under `opts[:idem]` (default: random), so the identity owner can retry a
  failed merge with the same id. Shortcut: a crash between the two steps loses `from`'s state unless retried with the
  same `idem`; #27 passes the override id.
  """
  @spec merge_user(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, Ket.Error.t()}
  def merge_user(env_id, from, to, opts \\ []) do
    idem = Keyword.get_lazy(opts, :idem, fn -> Base.encode16(:crypto.strong_rand_bytes(8)) end)
    opts = Keyword.put(opts, :durable, true)

    with {:ok, taken} <-
           run({env_id, from}, {State, :take, []}, [{:idem, "take:" <> idem} | opts]),
         {:ok, _} <-
           run({env_id, to}, {State, :absorb, [taken]}, [{:idem, "merge:" <> idem} | opts]) do
      :ok
    end
  end

  @doc """
  The user's cached evaluation profile (02 §9.3) with activity since it was fetched applied, or `:miss`. A miss starts
  one async fetch from the configured `Ket.Shard.ProfileSource` (`config :ket, Ket.Shard, profile_source: mod`), so
  the caller falls back to request props. Default timeout #{@profile_timeout} ms (01 §2.3).
  """
  @spec user_profile(String.t(), String.t(), keyword()) ::
          {:ok, map()} | :miss | {:error, Ket.Error.t()}
  def user_profile(env_id, user_id, opts \\ []) do
    key = {env_id, user_id}

    case run(key, {State, :profile, [wall()]}, Keyword.put_new(opts, :timeout, @profile_timeout)) do
      :fill -> fill(key)
      other -> other
    end
  end

  defp fill({env_id, user_id} = key) do
    source = Application.get_env(:ket, __MODULE__, [])[:profile_source]

    if source,
      do: Task.start(fn -> put_profile(key, source.profile_for_eval(env_id, user_id)) end)

    :miss
  end

  defp put_profile(key, {:ok, profile}), do: run(key, {State, :put_profile, [profile, wall()]})
  # a failed fetch: the claim expires and the next lookup tries again
  defp put_profile(_key, _), do: :ok

  @doc "Commits every dirty key of this node's partitions; returns once committed."
  @spec flush() :: :ok
  def flush do
    for(i <- 0..(@partitions - 1), do: :gen_server.send_request(name(i), :drain))
    |> Enum.each(&:gen_server.receive_response(&1, @drain_ms))
  end

  @doc false
  # tells local partitions to drop keys they no longer own
  def ring_changed do
    for i <- 0..(@partitions - 1), pid = Process.whereis(name(i)), do: send(pid, :ring_changed)
    :ok
  end

  defp route(key, msg, deadline, hint) do
    left = deadline - now()
    view = Ket.Cluster.members(:state)
    target = hint || owner(key, view)

    # the owner also asks the caller's members to release the key: a just-joined owner may not be connected to all yet
    msg = put_elem(msg, 3, Keyword.put(elem(msg, 3), :view, view))

    cond do
      left <= 0 -> unavailable()
      target == nil -> retry(key, msg, deadline, nil)
      true -> call(key, msg, deadline, target, left)
    end
  end

  defp call(key, msg, deadline, target, left) do
    case GenServer.call({name(partition(key)), target}, msg, left) do
      {:reply, reply} -> reply
      {:moved, hint} -> retry(key, msg, deadline, hint)
    end
  catch
    # may have applied: the caller decides (with an idem key a retry is safe)
    :exit, {:timeout, _} -> unavailable()
    # noproc, nodedown, noconnection, shutdown: the op was not applied, or died with its owner's memory
    :exit, _ -> retry(key, msg, deadline, nil)
  end

  defp retry(key, msg, deadline, hint) do
    Process.sleep(@retry_ms)
    route(key, msg, deadline, hint)
  end

  defp unavailable, do: {:error, Ket.Error.new(:unavailable, "no shard owner answered in time")}

  defp lookup(key) do
    :ets.lookup(name(partition(key)), key)
  rescue
    ArgumentError -> []
  end

  defp now, do: System.monotonic_time(:millisecond)
  # profile fetch times cross nodes (the fetch runs on the caller)
  defp wall, do: System.system_time(:millisecond)
end
