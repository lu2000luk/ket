defmodule Ket.Ingest.WalGroupTest do
  # #402 (21 §5.2): a WAL consumer with one durable cursor per member over a real log: who holds segments back, where
  # members start, the max_lag skip by age and by bytes. The log is node-global: not async.
  use ExUnit.Case, async: false

  alias Ket.Ingest.WAL
  alias Ket.Ingest.WAL.{Group, Log}

  @moduletag :tmp_dir
  @moduletag :capture_log

  defmodule Member do
    @moduledoc false
    use GenServer
    def start_link(m), do: GenServer.start_link(__MODULE__, m)

    def init(m) do
      send(m.opts[:test], {:started, m.key, m.cursor, m.arg, self()})
      {:ok, m}
    end

    def handle_info(msg, m) do
      send(m.opts[:test], {:member, m.key, msg})
      {:noreply, m}
    end
  end

  setup %{tmp_dir: dir} do
    opts = [dir: dir, disk_free: fn _ -> nil end, consumers: [:fake], budgeted: [fake: 1_000_000]]
    start_supervised!(Supervisor.child_spec({Log, opts}, restart: :temporary))
    :ok
  end

  defp group(members, opts \\ []) do
    test = self()
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    {:ok, wanted} = Agent.start_link(fn -> members end)

    opts =
      Keyword.merge(
        [
          members: fn -> Agent.get(wanted, & &1) end,
          max_lag_ms: 60_000,
          max_bytes: 100_000,
          check_ms: :infinity,
          now: fn -> Agent.get(clock, & &1) end
        ],
        opts
      )

    {:fake, _spec, cap} = WAL.consumer(:fake, {Member, [test: test]}, opts)
    assert cap == 2 * opts[:max_bytes]

    pid =
      start_supervised!({Group, [name: :fake, start: {Member, [test: test]}] ++ opts},
        restart: :temporary
      )

    %{pid: pid, clock: clock, wanted: wanted}
  end

  defp append(env, n \\ 1, size \\ 10) do
    for _ <- 1..n, do: {:ok, _} = Log.append(env, [{:x, String.duplicate("a", size)}])
    Log.head()
  end

  test "the checkpoint is the slowest member's cursor, and both survive a restart" do
    g = group({:ok, %{"a" => 1, "b" => 2}})
    assert_receive {:started, "a", start, 1, _}
    assert_receive {:started, "b", ^start, 2, _}

    head = append("env_1", 3)
    Group.ack(g.pid, "a", head)
    s = Group.check(g.pid)
    assert s.checkpoint == start
    assert s.members["a"].lag_bytes == 0
    assert s.members["b"].lag_bytes > 0

    stop_supervised!(Group)
    group({:ok, %{"a" => 1, "b" => 2}})
    assert_receive {:started, "a", ^head, 1, _}
    assert_receive {:started, "b", ^start, 2, _}
  end

  test "members come, change and go; a failed load keeps them" do
    g = group({:ok, %{}})
    Group.check(g.pid)
    head = append("env_1")

    Agent.update(g.wanted, fn _ -> {:ok, %{"a" => 1}} end)

    # read from where the log stood when the members were last loaded: the append after it is not missed
    Group.check(g.pid)
    assert_receive {:started, "a", from, 1, pid}
    assert from < head

    Agent.update(g.wanted, fn _ -> {:ok, %{"a" => 2}} end)
    Group.check(g.pid)
    assert_receive {:member, "a", {:wal_member, 2}}

    Agent.update(g.wanted, fn _ -> {:error, :db_down} end)
    assert Group.check(g.pid).members["a"].pid == pid

    ref = Process.monitor(pid)
    Agent.update(g.wanted, fn _ -> {:ok, %{}} end)
    assert Group.check(g.pid).members == %{}
    assert_receive {:DOWN, ^ref, :process, _, :shutdown}
    assert Log.checkpoints()[:fake] == head
  end

  test "a crashed member starts again from its cursor" do
    g = group({:ok, %{"a" => 1}})
    assert_receive {:started, "a", _, 1, pid}
    head = append("env_1")
    Group.ack(g.pid, "a", head)
    Group.status(g.pid)
    Process.exit(pid, :kill)
    refute_receive {:started, "a", _, 1, ^pid}, 50
    Group.check(g.pid)
    assert_receive {:started, "a", ^head, 1, _}
  end

  test "past max_lag a member skips what is too old and keeps the rest" do
    g = group({:ok, %{"a" => 1}})
    Group.check(g.pid)
    # the head is sampled at most every max_lag_ms / 900
    Agent.update(g.clock, &(&1 + 1_000))
    old = append("env_1", 2)
    Group.check(g.pid)

    Agent.update(g.clock, &(&1 + 59_000))
    append("env_1")
    s = Group.check(g.pid)
    assert s.members["a"].lag_ms == 59_000
    refute_received {:member, "a", {:wal_skip, _}}

    Agent.update(g.clock, &(&1 + 2_000))
    Group.check(g.pid)
    assert_receive {:member, "a", {:wal_skip, ^old}}

    # once per position, and never below what the member did itself
    Group.check(g.pid)
    refute_received {:member, "a", {:wal_skip, _}}
  end

  test "past max_bytes a member skips forward inside the bound" do
    g = group({:ok, %{"a" => 1}}, max_bytes: 5_000)
    Group.check(g.pid)

    for _ <- 1..10 do
      append("env_1", 1, 1_000)
      Agent.update(g.clock, &(&1 + 1_000))
      Group.check(g.pid)
    end

    skips =
      Stream.repeatedly(fn ->
        receive do
          {:member, "a", {:wal_skip, pos}} -> pos
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(& &1)

    assert skips == Enum.sort(skips)
    left = Log.bytes_between(List.last(skips))
    assert left > 0 and left <= 5_000
  end

  test "read_range with an environment returns only its records and passes the others" do
    append("env_1", 2)
    append("env_2", 3)
    append("env_1", 1)
    assert {:ok, records, :eof} = Log.read_range(:start, :end, 100, :infinity, "env_1")
    assert Enum.map(records, &elem(&1, 1)) == ["env_1", "env_1", "env_1"]

    # the budget counts what was read past, so a busy neighbour cannot stall a call
    assert {:ok, [], next} = Log.read_range(:start, :end, 100, 60, "env_3")
    assert next != :eof
    assert {:ok, all, :eof} = Log.read_range(:start, :end, 100)
    assert length(all) == 6
  end
end
