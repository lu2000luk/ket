defmodule Ket.ShardEventsTest do
  # Hooked-event dispatch at the owner (03 §6.3): uuid dedupe, counters, lanes, commit before start. Single node, the
  # application's own `state` role with the app DB store.
  use Ket.RepoCase, async: false

  alias Ket.Shard
  alias Ket.Shard.Store.DB

  defmodule Jobs do
    @moduledoc false
    # every job reports `{:job, signal, count, tag}` to the test
    def record(signal, count, test, tag), do: send(test, {:job, signal, count, tag})

    # a lane job that waits for `:go` before it finishes
    def block(:run, count, test, tag) do
      send(test, {:started, tag, count, self()})

      receive do
        :go -> send(test, {:finished, tag})
      end
    end

    def block(signal, count, test, tag), do: send(test, {:job, signal, count, tag})

    # what the store holds for the key when the job starts
    def committed(:run, _count, test, key, uuid) do
      {:ok, {state, _}} = DB.load([], key)
      send(test, {:committed, Map.has_key?(Map.get(state, :u, %{}), uuid)})
    end
  end

  setup do
    on_exit(&Shard.flush/0)
  end

  defp key, do: {Ket.ID.generate("env"), Ket.ID.generate("usr")}
  defp uuid, do: Ket.ID.uuid7()

  defp lane(tag), do: {Jobs, :record, [self(), tag]}
  defp entry(u, name, tag), do: {u, name, lane(tag), nil}

  defp dispatch({env, user}, entries, opts \\ []),
    do: Shard.dispatch_events(env, user, entries, opts)

  defp ran(tag) do
    assert_receive {:job, :run, count, ^tag}, 2_000
    count
  end

  test "a replayed batch never re-runs a job or re-counts; duplicates within a call count once" do
    k = key()
    [a, b, c] = for _ <- 1..3, do: uuid()
    batch = [entry(a, "buy", :a), entry(b, "buy", :b), entry(a, "buy", :a2), entry(c, "view", :c)]

    assert {:ok, %{accepted: [{^a, 1}, {^b, 2}, {^c, 1}], duplicate: [^a]}} = dispatch(k, batch)
    assert ran(:a) == 1
    assert ran(:b) == 2
    assert ran(:c) == 1

    # the same batch again (an SDK retry, a retry to another edge node, a WAL replay)
    assert {:ok, %{accepted: [], duplicate: [^a, ^b, ^a, ^c]}} = dispatch(k, batch)

    # interleaved with a new event: only the new one runs, counted after the others
    d = uuid()
    assert {:ok, %{accepted: [{^d, 3}]}} = dispatch(k, [entry(b, "buy", :b), entry(d, "buy", :d)])
    assert ran(:d) == 3
    refute_receive {:job, :run, _, _}, 100

    {env, user} = k
    assert Shard.trigger_count(env, user, "buy") == {:ok, 3}
    assert Shard.trigger_count(env, user, "view") == {:ok, 1}
    assert Shard.trigger_count(env, user, "never") == {:ok, 0}
  end

  test "spawn jobs get the same count as the lane job of their event and run without the lane" do
    k = key()
    u = uuid()
    spawn_job = {Jobs, :record, [self(), :bg]}

    assert {:ok, %{accepted: [{^u, 1}]}} = dispatch(k, [{u, "x", lane(:sync), spawn_job}])
    assert ran(:sync) == 1
    assert ran(:bg) == 1
    assert {:ok, %{accepted: []}} = dispatch(k, [{u, "x", nil, spawn_job}])
    refute_receive {:job, :run, _, _}, 100
  end

  test "a job starts only after the state recording its uuid is committed" do
    k = key()
    u = uuid()
    job = {Jobs, :committed, [self(), k, u]}
    {:ok, _} = dispatch(k, [{u, "x", job, nil}])
    assert_receive {:committed, true}, 2_000
  end

  test "a user's lane runs one job at a time in trigger order; other users are not held back" do
    k = key()
    other = key()
    test = self()
    block = fn tag -> {Jobs, :block, [test, tag]} end
    [a, b, c] = for _ <- 1..3, do: uuid()

    {:ok, _} = dispatch(k, [{a, "e", block.(:a), nil}, {b, "e", block.(:b), nil}])
    {:ok, _} = dispatch(k, [{c, "e", block.(:c), nil}])
    {:ok, _} = dispatch(other, [{uuid(), "e", lane(:other), nil}])

    assert_receive {:started, :a, 1, pa}, 2_000
    assert ran(:other) == 1
    refute_receive {:started, _, _, _}, 100

    send(pa, :go)
    assert_receive {:finished, :a}
    assert_receive {:started, :b, 2, pb}, 2_000
    refute_receive {:started, :c, _, _}, 100
    send(pb, :go)
    assert_receive {:started, :c, 3, pc}, 2_000
    send(pc, :go)
    assert_receive {:finished, :c}
  end

  test "a lane holds at most 64 queued jobs; the overflow is told it was shed" do
    k = key()
    test = self()
    head = uuid()
    {:ok, _} = dispatch(k, [{head, "e", {Jobs, :block, [test, :head]}, nil}])
    assert_receive {:started, :head, 1, pid}, 2_000

    entries = for i <- 1..70, do: {uuid(), "e", lane(i), nil}
    {:ok, %{accepted: accepted}} = dispatch(k, entries)
    # shed entries are still counted (they happened) and deduped (at-most-once)
    assert length(accepted) == 70

    for i <- 65..70, do: assert_receive({:job, {:dropped, :shed}, _, ^i}, 2_000)
    send(pid, :go)
    for i <- 1..64, do: assert(ran(i) == i + 1)
  end

  test "handoff during dispatch: queued jobs are dropped, the running one finishes, and the new owner dedupes" do
    {env, user} = k = key()
    test = self()
    [a, b, c] = for _ <- 1..3, do: uuid()
    block = fn tag -> {Jobs, :block, [test, tag]} end
    batch = [{a, "e", block.(:a), nil}, {b, "e", block.(:b), nil}, {c, "e", block.(:c), nil}]

    {:ok, %{accepted: [_, _, _]}} = dispatch(k, batch)
    assert_receive {:started, :a, 1, pa}, 2_000

    # another node takes the key over: it asks this owner to release it (commit, then drop)
    :ok = GenServer.call(Shard.name(Shard.partition(k)), {:release, k})
    assert_receive {:job, {:dropped, :moved}, 2, :b}
    assert_receive {:job, {:dropped, :moved}, 3, :c}

    # the running invocation completes; the store has every uuid and the count
    send(pa, :go)
    assert_receive {:finished, :a}
    assert {:ok, {%{u: seen, c: %{"e:e" => 3}}, _}} = DB.load([], k)
    assert Map.keys(seen) |> Enum.sort() == Enum.sort([a, b, c])

    # the batch replayed at the next owner (here: this node reloading from the store) runs nothing
    assert {:ok, %{accepted: [], duplicate: [^a, ^b, ^c]}} = dispatch(k, batch)
    refute_receive {:started, _, _, _}, 100
    assert Shard.trigger_count(env, user, "e") == {:ok, 3}
  end

  test "node restart: dedupe and counts survive a restart of the state role" do
    {env, user} = k = key()
    [a, b] = for _ <- 1..2, do: uuid()
    {:ok, _} = dispatch(k, [entry(a, "e", :a), entry(b, "e", :b)])
    assert ran(:a) == 1
    assert ran(:b) == 2

    :ok = Supervisor.terminate_child(Ket.Supervisor, {:role, :state})
    {:ok, _} = Supervisor.restart_child(Ket.Supervisor, {:role, :state})

    c = uuid()

    assert {:ok, %{accepted: [{^c, 3}], duplicate: [^a, ^b]}} =
             dispatch(k, [entry(a, "e", :a), entry(b, "e", :b), entry(c, "e", :c)])

    assert ran(:c) == 3
    refute_receive {:job, :run, _, _}, 100
    assert Shard.trigger_count(env, user, "e") == {:ok, 3}
  end

  test "dedupe survives eviction of the key from memory" do
    k = key()
    u = uuid()
    {:ok, _} = dispatch(k, [entry(u, "e", :a)])
    assert ran(:a) == 1
    :ok = Shard.flush()

    part = Shard.partition(k)
    pid = Process.whereis(Shard.name(part))
    :sys.replace_state(pid, &put_in(&1.limits.idle_ttl_ms, 0))
    send(pid, :sweep)
    :sys.get_state(pid)
    on_exit(fn -> :sys.replace_state(pid, &put_in(&1.limits.idle_ttl_ms, 600_000)) end)
    refute :ets.member(Shard.name(part), k)

    assert {:ok, %{accepted: [], duplicate: [^u]}} = dispatch(k, [entry(u, "e", :a)])
  end

  test "a missing counter is seeded once from the count source; an existing one never asks" do
    {env, user} = k = key()
    test = self()

    counts = fn names ->
      send(test, {:asked, names})
      %{"buy" => 41}
    end

    [a, b, c] = for _ <- 1..3, do: uuid()

    assert {:ok, %{accepted: [{^a, 42}, {^b, 1}]}} =
             dispatch(k, [entry(a, "buy", :a), entry(b, "view", :b)], counts: counts)

    assert_received {:asked, ["buy", "view"]}
    assert ran(:a) == 42

    assert {:ok, %{accepted: [{^c, 43}]}} = dispatch(k, [entry(c, "buy", :c)], counts: counts)
    refute_received {:asked, _}
    assert Shard.trigger_count(env, user, "buy") == {:ok, 43}

    # a failing source starts at 0
    boom = fn _ -> raise "down" end
    assert {:ok, %{accepted: [{_, 1}]}} = dispatch(k, [entry(uuid(), "new", :n)], counts: boom)
  end

  test "the recent set stays bounded: the oldest uuids are pruned past 4,096 + 512" do
    k = key()
    first = uuid()
    # the op itself, with explicit clocks: `first` is the oldest
    op = fn entries, now -> Shard.run(k, {Ket.Shard.Events, :dispatch, [entries, now, :skip]}) end
    {:ok, _} = op.([{first, "e", nil, nil}], 1_000)

    for i <- 1..47,
        do: {:ok, _} = op.(for(_ <- 1..100, do: {uuid(), "e", nil, nil}), 2_000 + i)

    {state, _} = peek(k)
    assert map_size(state.w) <= 4_096 + 512
    refute Map.has_key?(state.w, first)
    {env, user} = k
    assert Shard.trigger_count(env, user, "e") == {:ok, 4_701}

    # the persisted part is the small recent window only: the row is rewritten on every hooked event
    assert map_size(state.u) <= 256 + 64
    :ok = Shard.flush()
    {:ok, {stored, _}} = DB.load([], k)
    refute Map.has_key?(stored, :w)
    assert map_size(stored.u) <= 256 + 64

    # a uuid pruned from the set is new again (KV writes stay deduped by their idem keys, 03 §6.3)
    assert {:ok, %{accepted: [_]}} = op.([{first, "e", nil, nil}], 3_000)
  end

  test "the persisted window keeps 10 minutes; older uuids stay deduped from memory" do
    k = key()
    [a, b] = for _ <- 1..2, do: uuid()
    op = fn entries, now -> Shard.run(k, {Ket.Shard.Events, :dispatch, [entries, now, :skip]}) end
    {:ok, _} = op.([{a, "e", nil, nil}], 0)
    {:ok, _} = op.([{b, "e", nil, nil}], 600_001)

    {state, _} = peek(k)
    assert Map.keys(state.u) == [b]
    assert Map.has_key?(state.w, a)
    assert {:ok, %{accepted: [], duplicate: [^a]}} = op.([{a, "e", nil, nil}], 600_002)
  end

  test "merge_user: absorbed event counters wait for the target's own seed, then add to it" do
    {env, from} = kf = key()
    to = Ket.ID.generate("usr")
    {:ok, _} = dispatch(kf, [entry(uuid(), "buy", :f1), entry(uuid(), "buy", :f2)])
    assert :ok = Shard.merge_user(env, from, to)

    # before its seed the target reports the absorbed count
    assert Shard.trigger_count(env, to, "buy") == {:ok, 2}

    # the target's 3 stored events still count: 3 stored + 2 absorbed + this one
    counts = fn ["buy"] -> %{"buy" => 3} end

    assert {:ok, %{accepted: [{_, 6}]}} =
             dispatch({env, to}, [entry(uuid(), "buy", :t)], counts: counts)

    assert Shard.trigger_count(env, to, "buy") == {:ok, 6}

    # a target that already counts the event adds the absorbed counter at once
    {:ok, _} = dispatch(kf, [entry(uuid(), "buy", :f3)], counts: fn _ -> %{} end)
    assert :ok = Shard.merge_user(env, from, to)
    assert Shard.trigger_count(env, to, "buy") == {:ok, 7}
  end

  test "a count source slower than the call's deadline changes nothing; the next call asks again" do
    {env, user} = k = key()
    test = self()

    slow = fn _ ->
      send(test, :asked)

      receive do
        :never -> %{}
      end
    end

    assert {:error, %Ket.Error{code: :unavailable}} =
             dispatch(k, [entry(uuid(), "buy", :a)], counts: slow, timeout: 300)

    assert_received :asked
    refute_receive {:job, _, _, :a}, 100
    assert Shard.trigger_count(env, user, "buy") == {:ok, 0}

    assert {:ok, %{accepted: [{_, 5}]}} =
             dispatch(k, [entry(uuid(), "buy", :b)], counts: fn _ -> %{"buy" => 4} end)
  end

  defp peek(k) do
    [{_, state, version, _}] = :ets.lookup(Shard.name(Shard.partition(k)), k)
    {state, version}
  end
end
