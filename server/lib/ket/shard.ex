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

  Handoff (no increment lost or applied twice): before an owner loads a key it asks every `state` member it sees, the
  members the caller saw, and the nodes that left the group moments ago (a stopping node leaves first and then
  drains) to release it; a holder flushes the key, drops it and acknowledges only after the commit. Owners also flush
  and drop keys they stop owning whenever membership changes. Callers retry `moved`/`noproc` until the deadline (01
  §7.3). A write whose owner died or timed out mid-call may have applied: without `idem:` it returns an `unavailable`
  error with `details.may_have_applied: true` instead of retrying (a retry could apply it twice); with `idem:` the
  retry is safe and happens. Retries back off exponentially with jitter, bounded by the deadline. Residual gap: a
  holder that neither the owner nor the caller knows about is not asked; the version check then rejects the stale
  flush (its unflushed writes are lost, durable writes are retried by their callers).

  Netsplit: each side routes by its own view, so both may own a key for a while. Durable writes stay correct: the
  store's version check lets one side win and the other's flush is rejected, so its callers get `moved`/`unavailable`
  and reload. Non-durable acknowledged writes on the losing side are lost (the same window as a crash).

  Limits: the owner keeps the last 64 idem replies per key, so a retry whose idem id is older than 64 later writes
  to that key is applied again; `merge_user/4` avoids this by pinning its two ids (`keep: true`) until the merge is
  complete. `shard_state` retention: per-user rows (`{env, usr}`, `{env, {:kv, usr}}`) of envs with a `user_kv`
  inactive-days policy are deleted by `Ket.UserKV.purge_inactive/3` (06 §5.5.1, `Store.DB.stale/4`), AI
  conversations by `Ket.AI.Conversations.purge/1`; identity partitions are kept. Idle keys are evicted from memory
  (`idle_ttl_ms`, default 10 min) and each partition is capped at `max_keys` (default 10_000, least recently used
  clean keys first); dirty keys, keys with a durable waiter and keys loading are never evicted. Both are options
  of `child_spec/1` or `config :ket, Ket.Shard`.

  Hooked events (03 §6.3): `dispatch_events/4` dedupes a user's events by uuid, counts them per name and queues
  their hook jobs on the user's lane at the owner (`Ket.Shard.Events`; lanes and the commit-before-start rule in
  `Ket.Shard.Partition`). Ops may return `{reply, state, jobs}` for that.

  Stores: `Ket.Shard.Store` is a behaviour that receives the key, so a family of keys (e.g. UserKV's per-key rows with
  expiry, #28) can have its own store: pass a `store:` module that routes by subject namespace and delegates the rest
  to `Ket.Shard.Store.DB`.
  """
  use Boundary,
    deps: [Ket.Cluster, Ket.Error, Ket.ID, Ket.Repo],
    exports: [State, Store, Store.DB, ProfileSource]

  import Bitwise, only: [<<<: 2]

  alias Ket.Shard.{Events, Flusher, Member, Partition, State}

  @partitions 256
  @names List.to_tuple(for i <- 0..(@partitions - 1), do: :"ket_shard_#{i}")
  @hash_range 4_294_967_296
  @timeout 5_000
  @retry_ms 2
  @retry_cap_ms 50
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

    limits = %{
      idle_ttl_ms: Keyword.get(opts, :idle_ttl_ms, 600_000),
      max_keys: Keyword.get(opts, :max_keys, 10_000),
      sweep_ms: Keyword.get(opts, :sweep_ms, 30_000)
    }

    partitions =
      for i <- 0..(@partitions - 1),
          do: Supervisor.child_spec({Partition, {i, store, limits}}, id: i)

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
    req = %{deadline: deadline, safe: opts[:idem] != nil or opts[:safe] == true, n: 0}
    route(key, {:run, key, op, Keyword.take(opts, [:idem, :durable, :keep])}, req, nil)
  end

  @doc "Like `run/3` for an `op` that does not change state (so a lost reply is retried): a local owner answers from ETS without a message."
  @spec read(key(), op(), keyword()) :: term()
  def read(key, {m, f, a} = op, opts \\ []) do
    opts = Keyword.put(opts, :safe, true)

    with true <- owner(key) == node(),
         [{_, state, _, _}] <- lookup(key) do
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
  @spec incr(key(), String.t(), integer(), keyword()) ::
          {:ok, integer()} | {:error, Ket.Error.t()}
  def incr(key, name, by \\ 1, opts \\ []) when is_binary(name),
    do: run(key, {State, :incr, [name, by]}, opts)

  @doc "The counter `name` of `key` (0 if never incremented)."
  @spec count(key(), String.t(), keyword()) :: {:ok, integer()} | {:error, Ket.Error.t()}
  def count(key, name, opts \\ []) when is_binary(name),
    do: read(key, {State, :count, [name]}, opts)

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
  Hooked-event dispatch at the user's owner (03 §6.3, 02 §6.9), one call per user per batch. `entries` are
  `[{uuid, name, lane_job, spawn_job}]` (uuid: 16 bytes; jobs `{m, f, a}` or nil): an entry whose uuid the user's
  recent set holds (4,096 uuids or 24 h in memory, the last 10 min persisted with the state) is a duplicate and changes nothing; every other
  one increments the counter of its name and its jobs are called with the post-increment count prepended, `:run`
  first: `apply(m, f, [:run, count | a])` once the state is committed (lane jobs one at a time per user, in order;
  spawn jobs at once), or `apply(m, f, [{:dropped, reason}, count | a])` when it will not run (`Ket.Shard.Partition`).

  Returns `{:ok, %{accepted: [{uuid, count}], duplicate: [uuid]}}`. Retrying is safe: a repeat is a duplicate.
  Options: `:counts` (`([name] -> %{name => n})`, asked once for names whose counter does not exist yet: the
  bootstrap from stored history, 03 §19), `:timeout` (ms, default #{@timeout}, one deadline for the whole call).
  """
  @spec dispatch_events(String.t(), String.t(), [Events.entry()], keyword()) ::
          {:ok, %{accepted: [{binary(), pos_integer()}], duplicate: [binary()]}}
          | {:error, Ket.Error.t()}
  def dispatch_events(env_id, user_id, entries, opts \\ []) do
    key = {env_id, user_id}
    counts = opts[:counts]
    # one deadline for both runs of a seeded call (and the count source between them)
    deadline = now() + Keyword.get(opts, :timeout, @timeout)
    op = fn seed -> {Events, :dispatch, [entries, wall(), seed]} end
    run_opts = fn -> [safe: true, timeout: max(0, deadline - now())] end

    case run(key, op.(if(counts, do: :ask, else: :skip)), run_opts.()) do
      {:seed, names} -> seeded(key, op, seed(counts, names, deadline - now()), run_opts.())
      other -> other
    end
  end

  # a source that does not answer by the deadline changes nothing (the next call asks again)
  defp seeded(_key, _op, :timeout, _opts), do: unavailable(false)
  defp seeded(key, op, seed, opts), do: run(key, op.(seed), opts)

  # a failing count source starts the counters at 0
  defp seed(counts, names, left) do
    {pid, ref} = spawn_monitor(fn -> exit({:ket_counts, ask(counts, names)}) end)

    receive do
      {:DOWN, ^ref, :process, _, {:ket_counts, %{} = m}} -> m
      {:DOWN, ^ref, :process, _, _} -> %{}
    after
      max(0, left) ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        :timeout
    end
  end

  defp ask(counts, names) do
    counts.(names)
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  @doc "How many events `name` of the user `dispatch_events/4` has counted (0 if none): `ctx.userTriggerCount`."
  @spec trigger_count(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Ket.Error.t()}
  def trigger_count(env_id, user_id, name, opts \\ []),
    do: count({env_id, user_id}, Events.counter(name), opts)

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
  failed merge with the same id; their idem entries are pinned (`keep: true`, outside the 64-reply cap) until the
  merge completes. Shortcut: a crash between the two steps loses `from`'s state unless retried with the same
  `idem`; #27 passes the override id.
  """
  @spec merge_user(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, Ket.Error.t()}
  def merge_user(env_id, from, to, opts \\ []) do
    idem = Keyword.get_lazy(opts, :idem, fn -> Base.encode16(:crypto.strong_rand_bytes(8)) end)
    opts = Keyword.merge(opts, durable: true, keep: true)
    {take, merge} = {"take:" <> idem, "merge:" <> idem}

    with {:ok, taken} <- run({env_id, from}, {State, :take, []}, [{:idem, take} | opts]),
         {:ok, _} <- run({env_id, to}, {State, :absorb, [taken]}, [{:idem, merge} | opts]) do
      # best effort: a leftover pinned entry only costs a few bytes until the next merge retry
      run({env_id, from}, {State, :forget, [take]}, safe: true)
      run({env_id, to}, {State, :forget, [merge]}, safe: true)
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

    case run(
           key,
           {State, :profile, [wall()]},
           opts |> Keyword.put_new(:timeout, @profile_timeout) |> Keyword.put(:safe, true)
         ) do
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

  defp put_profile(key, {:ok, profile}),
    do: run(key, {State, :put_profile, [profile, wall()]}, safe: true)

  # a failed fetch: the claim expires and the next lookup tries again
  defp put_profile(_key, _), do: :ok

  @doc "Commits every dirty key of this node's partitions; returns once committed."
  @spec flush() :: :ok
  def flush do
    deadline = now() + @drain_ms

    for(i <- 0..(@partitions - 1), do: :gen_server.send_request(name(i), :drain))
    |> Enum.each(&:gen_server.receive_response(&1, {:abs, deadline}))
  end

  @doc false
  # tells local partitions to drop keys they no longer own
  def ring_changed do
    for i <- 0..(@partitions - 1), pid = Process.whereis(name(i)), do: send(pid, :ring_changed)
    :ok
  end

  defp route(key, msg, req, hint) do
    left = req.deadline - now()
    view = Ket.Cluster.members(:state)
    target = hint || owner(key, view)

    # the owner also asks the caller's members to release the key: a just-joined owner may not be connected to all yet;
    # ttl lets the owner drop a durable waiter whose caller has given up
    msg = put_elem(msg, 3, msg |> elem(3) |> Keyword.merge(view: view, ttl: left))

    cond do
      left <= 0 -> unavailable(false)
      target == nil -> retry(key, msg, req, nil)
      true -> call(key, msg, req, target, left)
    end
  end

  defp call(key, msg, req, target, left) do
    case GenServer.call({name(partition(key)), target}, msg, left) do
      {:reply, reply} -> reply
      {:moved, hint} -> retry(key, msg, req, hint)
    end
  catch
    # the owner never saw it
    :exit, {:noproc, _} -> retry(key, msg, req, nil)
    # timeout, nodedown, noconnection, shutdown: it may have applied; only an idem key (or a read) makes a retry safe
    :exit, {:timeout, _} -> unavailable(true)
    :exit, _ -> if req.safe, do: retry(key, msg, req, nil), else: unavailable(true)
  end

  # exponential with jitter (2 ms doubling to 50 ms), never past the deadline
  defp retry(key, msg, req, hint) do
    cap = min(@retry_ms <<< min(req.n, 6), @retry_cap_ms)
    Process.sleep(max(0, min(1 + :rand.uniform(cap), req.deadline - now())))
    route(key, msg, %{req | n: req.n + 1}, hint)
  end

  defp unavailable(maybe_applied) do
    msg =
      if maybe_applied,
        do: "no shard owner confirmed the write; it may have applied",
        else: "no shard owner answered in time"

    {:error, Ket.Error.new(:unavailable, msg, %{may_have_applied: maybe_applied})}
  end

  defp lookup(key) do
    :ets.lookup(name(partition(key)), key)
  rescue
    ArgumentError -> []
  end

  defp now, do: System.monotonic_time(:millisecond)
  # profile fetch times cross nodes (the fetch runs on the caller)
  defp wall, do: System.system_time(:millisecond)
end
