defmodule Ket.ShardPeer do
  @moduledoc false
  # Runs on `:peer` nodes in Ket.ShardClusterTest: the shard over an in-memory store hosted by one peer (a stand-in for
  # the shared app DB), plus a load generator whose workers count what was acknowledged.
  # test-only code: unchecked boundary
  use Boundary, check: [in: false, out: false]

  alias Ket.Shard

  defmodule Store do
    @moduledoc false
    @behaviour Ket.Shard.Store

    @impl true
    def load(host, key), do: {:ok, Agent.get({__MODULE__, host}, &Map.get(&1, key, {%{}, 0}))}

    @impl true
    def write(host, entries) do
      # a key whose subject is "poison" stands for a row the DB refuses: any write carrying it fails
      if Enum.any?(entries, fn {{_env, subject}, _, _, _} -> subject == "poison" end),
        do: raise("poison row")

      Agent.get_and_update({__MODULE__, host}, fn rows ->
        {conflicts, rows} = Enum.reduce(entries, {[], rows}, &put/2)
        {{:ok, conflicts}, rows}
      end)
    end

    defp put({key, state, expect, new}, {conflicts, rows}) do
      case Map.get(rows, key, {%{}, 0}) do
        {_, ^expect} -> {conflicts, Map.put(rows, key, {state, new})}
        _ -> {[key | conflicts], rows}
      end
    end
  end

  defmodule Hooks do
    @moduledoc false
    # a hooked-event job: counts its runs per event uuid on the host (`hook_runs/0`)
    def ran(:run, _count, host, uuid),
      do: Agent.update({Ket.ShardPeer.HookLog, host}, &Map.update(&1, uuid, 1, fn n -> n + 1 end))

    def ran(_dropped, _count, _host, _uuid), do: :ok
  end

  @doc "pg scope, the store when `host` is this node, and the shard; unlinked so they outlive the `:peer.call`."
  def boot(host) do
    :persistent_term.put({__MODULE__, :host}, host)

    store =
      if host == node(),
        do: [
          %{id: Store, start: {Agent, :start_link, [fn -> %{} end, [name: Store]]}},
          %{id: HookLog, start: {Agent, :start_link, [fn -> %{} end, [name: __MODULE__.HookLog]]}}
        ],
        else: []

    {:ok, sup} =
      Supervisor.start_link([Ket.Cluster] ++ store ++ [{Shard, store: {Store, host}}],
        strategy: :one_for_one,
        name: __MODULE__.Sup
      )

    Process.unlink(sup)
    :ok
  end

  @doc "Graceful leave: the shard subtree stops (member leaves, partitions drain)."
  def stop_shard, do: Supervisor.terminate_child(__MODULE__.Sup, Shard)

  def members, do: Ket.Cluster.members(:state)

  @doc "`%{uuid => runs}` of the hooked-event jobs (on the host)."
  def hook_runs, do: Agent.get(__MODULE__.HookLog, & &1)

  @doc "Dispatches `%{key => [uuid]}` again, one call per key; returns the uuids accepted (not duplicates)."
  def replay(groups) do
    Enum.flat_map(groups, fn {{env, user}, uuids} ->
      {:ok, %{accepted: accepted}} =
        until_ok(fn -> Shard.dispatch_events(env, user, Enum.map(uuids, &hook_entry/1)) end)

      Enum.map(accepted, &elem(&1, 0))
    end)
  end

  @doc "The job entry of hooked event `uuid` (name `ev`) for `dispatch_events/4`."
  def hook_entry(uuid),
    do: {uuid, "ev", nil, {Hooks, :ran, [:persistent_term.get({__MODULE__, :host}), uuid]}}

  def held?(key) do
    :ets.member(Shard.name(Shard.partition(key)), key)
  rescue
    # no shard running here
    ArgumentError -> false
  end

  @doc """
  Starts `workers` processes, each looping over `keys`: one increment of counter "n" and one CAS increment of value
  "c" per step. `idem: true` gives every write an idem key and retries it until acknowledged (with `durable:`);
  otherwise a write that fails is counted under `errors`, or under `maybe_incr`/`maybe_cas` when the error says the
  write may have applied.
  """
  def start_load(keys, workers, opts) do
    counter = :counters.new(1, [])
    :persistent_term.put({__MODULE__, :progress}, counter)

    pid = spawn(fn -> coordinate(keys, workers, opts, counter) end)
    Process.register(pid, __MODULE__.Load)
    :ok
  end

  def progress, do: :counters.get(:persistent_term.get({__MODULE__, :progress}), 1)

  @doc "Stops the workers after their current step; returns `%{key => %{incr: n, cas: n, errors: n, maybe_incr: n, maybe_cas: n}}`."
  def stop_load do
    send(__MODULE__.Load, {:stop, self()})

    receive do
      {:stopped, acc} -> acc
    after
      60_000 -> :timeout
    end
  end

  defp coordinate(keys, workers, opts, counter) do
    me = self()

    acc = if opts[:events], do: [], else: %{}

    pids =
      for w <- 1..workers,
          do: spawn_link(fn -> work(keys, {node(), w}, 0, counter, opts, me, acc) end)

    receive do
      {:stop, from} ->
        Enum.each(pids, &send(&1, :stop))
        results = for pid <- pids, do: receive(do: ({:done, ^pid, acc} -> acc))

        send(from, {:stopped, merge_all(results, opts)})
    end
  end

  defp merge_all(results, opts) do
    if opts[:events], do: Enum.concat(results), else: Enum.reduce(results, %{}, &merge/2)
  end

  defp merge(a, b),
    do: Map.merge(a, b, fn _, x, y -> Map.merge(x, y, fn _, m, n -> m + n end) end)

  defp work(keys, id, i, counter, opts, coord, acc) do
    receive do
      :stop -> send(coord, {:done, self(), acc})
    after
      0 ->
        key = Enum.at(keys, rem(i, length(keys)))
        tag = "#{inspect(id)}-#{i}"

        acc =
          if opts[:events],
            do: event(acc, key, tag),
            else: acc |> incr(key, tag, opts) |> cas(key, tag, 0, opts)

        :counters.add(counter, 1, 1)
        work(keys, id, i + 1, counter, opts, coord, acc)
    end
  end

  # one hooked event, dispatched twice (the second is a duplicate: a client retry); retried until acknowledged.
  # The acc is the list of acknowledged `{uuid, key, acked_at_ms}` (peers share the host clock).
  defp event(acc, {env, user} = key, tag) do
    u = :crypto.hash(:md5, tag)
    entries = [hook_entry(u)]
    for _ <- 1..2, do: until_ok(fn -> Shard.dispatch_events(env, user, entries) end)
    [{u, key, System.os_time(:millisecond)} | acc]
  end

  defp incr(acc, key, tag, opts) do
    if opts[:idem] do
      {:ok, _} = until_ok(fn -> Shard.incr(key, "n", 1, idem: tag, durable: opts[:durable]) end)
      bump(acc, key, :incr)
    else
      case Shard.incr(key, "n", 1, durable: opts[:durable]) do
        {:ok, _} -> bump(acc, key, :incr)
        {:error, error} -> bump(acc, key, failure(error, :maybe_incr))
      end
    end
  end

  # read, then compare-and-set value + 1; a conflict re-reads
  defp cas(acc, key, tag, attempt, opts) do
    {val, ver} =
      case until_ok(fn -> Shard.get(key, "c") end) do
        {:ok, nil} -> {0, 0}
        {:ok, vv} -> vv
      end

    write = fn ->
      if opts[:idem],
        do: Shard.cas(key, "c", ver, val + 1, idem: "#{tag}-#{attempt}", durable: opts[:durable]),
        else: Shard.cas(key, "c", ver, val + 1, durable: opts[:durable])
    end

    result = if opts[:idem], do: until_settled(write), else: write.()

    case result do
      {:ok, _} -> bump(acc, key, :cas)
      {:error, %Ket.Error{code: :conflict}} -> cas(acc, key, tag, attempt + 1, opts)
      {:error, error} -> bump(acc, key, failure(error, :maybe_cas))
    end
  end

  # an error that says the write may have applied is counted apart from one that certainly did not
  defp failure(%Ket.Error{details: %{may_have_applied: true}}, field), do: field
  defp failure(_, _), do: :errors

  defp until_ok(fun) do
    case fun.() do
      {:ok, _} = ok -> ok
      {:error, _} -> until_ok(fun)
    end
  end

  # retried with the same idem key until the owner answers (success or conflict)
  defp until_settled(fun) do
    case fun.() do
      {:error, %Ket.Error{code: :unavailable}} -> until_settled(fun)
      other -> other
    end
  end

  defp bump(acc, key, field),
    do:
      Map.update(
        acc,
        key,
        %{incr: 0, cas: 0, errors: 0, maybe_incr: 0, maybe_cas: 0} |> Map.put(field, 1),
        &Map.update!(&1, field, fn n -> n + 1 end)
      )
end
