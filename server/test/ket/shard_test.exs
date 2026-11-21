defmodule Ket.ShardTest do
  # Single node: the application's own `state` role with the app DB store.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.Shard
  alias Ket.Shard.Store.DB

  defmodule Profiles do
    @behaviour Ket.Shard.ProfileSource
    @impl true
    def profile_for_eval(_env, _user),
      do: {:ok, %{props: %{"plan" => "pro"}, event_counts: %{"a" => 1}, last_seen: 5}}
  end

  defmodule Ops do
    @moduledoc false
    def thrower(_state), do: throw(:secret_value)
    def quitter(_state), do: exit(:secret_value)
    def bad_shape(_state), do: :not_a_tuple
  end

  # every test commits what it wrote while its sandbox is still there
  setup do
    on_exit(&Shard.flush/0)
  end

  defp key, do: {Ket.ID.generate("env"), Ket.ID.generate("usr")}

  defp eventually(fun, stop \\ System.monotonic_time(:millisecond) + 2_000) do
    cond do
      result = fun.() -> result
      System.monotonic_time(:millisecond) > stop -> flunk("condition not met in time")
      true -> Process.sleep(5) && eventually(fun, stop)
    end
  end

  test "one owner applies every increment: concurrent callers see each value once" do
    k = key()
    assert Shard.owner(k) == node()

    values =
      1..50
      |> Task.async_stream(fn _ -> for _ <- 1..20, do: elem(Shard.incr(k, "n"), 1) end,
        max_concurrency: 50
      )
      |> Enum.flat_map(fn {:ok, vs} -> vs end)

    assert Enum.sort(values) == Enum.to_list(1..1000)
    assert Shard.count(k, "n") == {:ok, 1000}
    assert Shard.count(k, "other") == {:ok, 0}
  end

  test "cas: versions start at 1, a stale expectation is a conflict, one concurrent writer wins" do
    k = key()
    assert Shard.get(k, "f") == {:ok, nil}
    assert Shard.cas(k, "f", 0, :a) == {:ok, 1}

    assert {:error, %Ket.Error{code: :conflict, details: %{version: 1}}} =
             Shard.cas(k, "f", 0, :b)

    assert Shard.cas(k, "f", 1, :b) == {:ok, 2}
    assert Shard.get(k, "f") == {:ok, {:b, 2}}

    wins =
      1..20
      |> Task.async_stream(fn i -> Shard.cas(k, "f", 2, i) end)
      |> Enum.count(&match?({:ok, {:ok, 3}}, &1))

    assert wins == 1
  end

  test "an idem key makes a retry return the first reply without applying" do
    k = key()
    assert Shard.incr(k, "n", 1, idem: "x") == {:ok, 1}
    assert Shard.incr(k, "n", 1, idem: "x") == {:ok, 1}
    assert Shard.incr(k, "n", 1, idem: "y") == {:ok, 2}
    assert Shard.count(k, "n") == {:ok, 2}
  end

  test "a durable write is committed when it returns; a default one by the batched flush" do
    k = key()
    assert Shard.incr(k, "n", 5, durable: true) == {:ok, 5}
    assert {:ok, {%{c: %{"n" => 5}}, 1}} = DB.load([], k)

    assert Shard.incr(k, "n", 1) == {:ok, 6}
    :ok = Shard.flush()
    assert {:ok, {%{c: %{"n" => 6}}, 2}} = DB.load([], k)
  end

  test "state survives a restart of the state role (graceful stop flushes, the next owner loads)" do
    {env, _} = k = key()
    iss = {env, {:iss, "abc"}}
    {:ok, 3} = Shard.incr(k, "n", 3)
    {:ok, 1} = Shard.cas(k, "f", 0, %{"x" => 1})
    {:ok, 7} = Shard.incr(iss, "crashes", 7)

    :ok = Supervisor.terminate_child(Ket.Supervisor, {:role, :state})
    assert {:ok, {%{c: %{"n" => 3}}, _}} = DB.load([], k)
    {:ok, _} = Supervisor.restart_child(Ket.Supervisor, {:role, :state})

    assert Shard.count(k, "n") == {:ok, 3}
    assert Shard.get(k, "f") == {:ok, {%{"x" => 1}, 1}}
    assert Shard.count(iss, "crashes") == {:ok, 7}
  end

  test "the store applies a write only over the version it expects" do
    k = key()
    assert DB.write([], [{k, %{c: %{"n" => 1}}, 0, 1}]) == {:ok, []}
    assert DB.write([], [{k, %{c: %{"n" => 2}}, 0, 1}]) == {:ok, [k]}
    assert DB.write([], [{k, %{c: %{"n" => 2}}, 5, 6}]) == {:ok, [k]}
    assert DB.write([], [{k, %{c: %{"n" => 2}}, 1, 2}]) == {:ok, []}
    assert DB.load([], k) == {:ok, {%{c: %{"n" => 2}}, 2}}
  end

  test "an owner whose copy went stale drops it, reloads and applies the retry on the newer state" do
    k = key()
    {:ok, 1} = Shard.incr(k, "n", 1, durable: true)
    # another owner wrote meanwhile
    {:ok, []} = DB.write([], [{k, %{c: %{"n" => 100}}, 1, 2}])

    assert Shard.incr(k, "n", 1, durable: true, idem: "r") == {:ok, 101}
    assert {:ok, {%{c: %{"n" => 101}}, 3}} = DB.load([], k)
  end

  test "an op that raises, throws, exits or returns junk is an internal error and leaves the state as it was" do
    k = key()
    {:ok, 1} = Shard.incr(k, "n")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        for op <- [
              {Map, :fetch!, [:nope]},
              {Ops, :thrower, []},
              {Ops, :quitter, []},
              {Ops, :bad_shape, []}
            ] do
          assert {:error, %Ket.Error{code: :internal}} = Shard.run(k, op)
        end
      end)

    # the log names the op, not what it carried
    assert log =~ "Ket.ShardTest.Ops.thrower/1"
    refute log =~ "secret_value"
    assert Shard.count(k, "n") == {:ok, 1}
  end

  test "counter names must be binaries" do
    # an atom that the type checker cannot see through
    name = Enum.random([:atom])
    assert_raise FunctionClauseError, fn -> Shard.incr(key(), name) end
    assert_raise FunctionClauseError, fn -> Shard.count(key(), name) end
  end

  test "a state row that does not decode loads as empty state with its version" do
    {env, user} = k = key()
    {:ok, []} = DB.write([], [{k, %{c: %{"n" => 1}}, 0, 1}])

    from(r in DB.Row, where: r.env_id == ^env and r.subject == ^<<0, user::binary>>)
    |> Ket.Repo.update_all(set: [state: <<131, 255, 255>>])

    log = ExUnit.CaptureLog.capture_log(fn -> assert DB.load([], k) == {:ok, {%{}, 1}} end)
    assert log =~ "undecodable"
    # the next flush overwrites the bad row
    assert Shard.incr(k, "n", 2, durable: true) == {:ok, 2}
    assert {:ok, {%{c: %{"n" => 2}}, 2}} = DB.load([], k)
  end

  defp keys_in_one_partition(n) do
    env = Ket.ID.generate("env")
    first = {env, "u0"}
    part = Shard.partition(first)

    rest =
      Stream.repeatedly(fn -> {env, Ket.ID.generate("usr")} end)
      |> Stream.filter(&(Shard.partition(&1) == part))
      |> Enum.take(n - 1)

    {part, [first | rest]}
  end

  # sets the limits of one partition for this test, then sweeps it (the call returns once the sweep ran)
  defp sweep(part, limits) do
    pid = Process.whereis(Shard.name(part))
    old = :sys.get_state(pid).limits
    on_exit(fn -> :sys.replace_state(pid, &%{&1 | limits: old}) end)
    :sys.replace_state(pid, &%{&1 | limits: Map.merge(&1.limits, Map.new(limits))})
    send(pid, :sweep)
    :sys.get_state(pid)
    :ok
  end

  test "idle clean keys are evicted from memory and load again from the store" do
    {part, [idle, other]} = keys_in_one_partition(2)
    table = Shard.name(part)
    {:ok, 1} = Shard.incr(idle, "n", 1, durable: true)
    {:ok, 1} = Shard.incr(other, "n", 1, durable: true)
    assert :ets.member(table, idle)

    # a long TTL keeps them
    sweep(part, idle_ttl_ms: 60_000)
    assert :ets.member(table, idle)

    sweep(part, idle_ttl_ms: 0)
    refute :ets.member(table, idle)
    refute :ets.member(table, other)
    assert Shard.count(idle, "n") == {:ok, 1}
    assert :ets.member(table, idle)
  end

  test "a partition over its key cap evicts clean keys but never dirty ones" do
    {part, [dirty | clean] = keys} = keys_in_one_partition(6)
    table = Shard.name(part)
    for k <- keys, do: {:ok, 1} = Shard.incr(k, "n", 1, durable: true)

    # mark one key as unflushed without scheduling a flush, so the sweep sees it dirty
    pid = Process.whereis(table)
    :sys.replace_state(pid, &%{&1 | dirty: MapSet.put(&1.dirty, dirty)})

    sweep(part, max_keys: 2)
    assert :ets.member(table, dirty)
    assert length(for k <- clean, :ets.member(table, k), do: k) <= 1

    :sys.replace_state(pid, &%{&1 | dirty: MapSet.delete(&1.dirty, dirty)})
    for k <- keys, do: assert(Shard.count(k, "n") == {:ok, 1})
  end

  test "user_profile misses once, fills from the profile source, and applies later activity" do
    Application.put_env(:ket, Shard, profile_source: Profiles)
    on_exit(fn -> Application.delete_env(:ket, Shard) end)
    {env, user} = key()

    # the cold load (store read) may exceed the 5 ms default, which callers treat as a miss
    assert Shard.user_profile(env, user, timeout: 5_000) == :miss

    profile =
      eventually(fn ->
        match?({:ok, _}, p = Shard.user_profile(env, user, timeout: 5_000)) && p
      end)

    assert {:ok, %{props: %{"plan" => "pro"}, event_counts: %{"a" => 1}}} = profile

    :ok = Shard.record_activity(env, [{user, "a", 2, 10}, {user, "b", 1, 7}])

    assert {:ok, %{event_counts: %{"a" => 3, "b" => 1}, last_seen: 10}} =
             Shard.user_profile(env, user, timeout: 5_000)
  end

  test "merge_user adds counters, keeps the target's values, empties the source, and is idempotent" do
    {env, from} = key()
    to = Ket.ID.generate("usr")
    {:ok, 2} = Shard.incr({env, from}, "n", 2)
    {:ok, 1} = Shard.cas({env, from}, "f", 0, :src)
    {:ok, 1} = Shard.cas({env, from}, "g", 0, :src)
    {:ok, 3} = Shard.incr({env, to}, "n", 3)
    {:ok, 1} = Shard.cas({env, to}, "f", 0, :dst)

    assert Shard.merge_user(env, from, to, idem: "m1") == :ok
    assert Shard.merge_user(env, from, to, idem: "m1") == :ok

    assert Shard.count({env, to}, "n") == {:ok, 5}
    assert Shard.get({env, to}, "f") == {:ok, {:dst, 1}}
    assert Shard.get({env, to}, "g") == {:ok, {:src, 1}}
    assert Shard.count({env, from}, "n") == {:ok, 0}
    assert Shard.get({env, from}, "g") == {:ok, nil}
  end
end
