defmodule Ket.Ingest.WAL.LogTest do
  # the log is a named singleton with a named ETS table: not async
  use ExUnit.Case, async: false

  import Bitwise
  import ExUnit.CaptureLog

  alias Ket.Ingest.WAL.{Disk, Log}
  alias Ket.Wire

  @moduletag :tmp_dir
  @moduletag :capture_log
  @free {__MODULE__, :free}

  defp start(dir, opts \\ []) do
    opts = opts ++ [dir: dir, disk_free: fn _ -> :persistent_term.get(@free, nil) end]
    start_supervised!(Supervisor.child_spec({Log, opts}, restart: :temporary))
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  defp append!(env, events) do
    assert {:ok, pos} = Log.append(env, events)
    pos
  end

  defp seg(dir, n), do: Path.join(dir, String.pad_leading("#{n}", 20, "0") <> ".seg")

  defp segs(dir) do
    for p <- Path.wildcard(Path.join(dir, "*.seg")),
        do: p |> Path.basename(".seg") |> String.to_integer()
  end

  defp head do
    {:ok, head} = Log.subscribe(self())
    head
  end

  # the sample runs off the writer: ask again until the writer holds it
  defp await_free(free) do
    if :sys.get_state(Log).free != free do
      send(Log, :check_disk)
      await_free(free)
    end
  end

  defp flip(path, at) do
    <<pre::binary-size(^at), b, rest::binary>> = File.read!(path)
    File.write!(path, <<pre::binary, bxor(b, 1), rest::binary>>)
  end

  test "crc32c and fsync_dir", %{tmp_dir: dir} do
    assert Wire.crc32c("123456789") == 0xE3069283
    big = :binary.copy("123456789", 40_000)
    assert Wire.crc32c(big) == Wire.Native.crc32c(big)
    assert Wire.fsync_dir(dir) == :ok
    assert {:error, _} = Wire.fsync_dir(Path.join(dir, "missing"))
  end

  test "append and read_range round trip", %{tmp_dir: dir} do
    start(dir)
    assert Log.read_range(:start, :end, 10) == {:ok, [], :eof}
    [p1, p2, p3] = positions = for i <- 1..3, do: append!("env#{i}", [{"e", i}, {"f", i}])
    assert p1 == {0, 0}

    assert {:ok, records, :eof} = Log.read_range(:start, :end, 10)
    assert records == Enum.zip_with(positions, 1..3, &{&1, "env#{&2}", [{"e", &2}, {"f", &2}]})

    assert {:ok, [{^p1, _, _}, {^p2, _, _}], ^p3} = Log.read_range(:start, :end, 2)
    assert {:ok, [{^p3, _, _}], :eof} = Log.read_range(p3, :end, 2)
    assert {:ok, [{^p1, _, _}, {^p2, _, _}], :eof} = Log.read_range(:start, p3, 10)
    assert {:ok, [{^p2, _, _}], :eof} = Log.read_range(p2, p3, 10)

    # a byte budget cuts the range too, after at least one record
    assert {:ok, [{^p1, _, _}], ^p2} = Log.read_range(:start, :end, 10, 1)
    {_, len} = p2
    assert {:ok, [{^p1, _, _}, {^p2, _, _}], ^p3} = Log.read_range(:start, :end, 10, len + 1)
    assert {:ok, ^records, :eof} = Log.read_range(:start, :end, 10, 1_000_000)
  end

  test "concurrent appenders share commits and get distinct ordered positions", %{tmp_dir: dir} do
    start(dir)
    test = self()
    handler = "wal-commit-#{inspect(self())}"

    :telemetry.attach(
      handler,
      [:ket, :ingest, :wal, :commit],
      fn _, m, _, _ -> send(test, {:commit, m.records}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    acked =
      1..200
      |> Task.async_stream(fn i -> {append!("env", [{"e", i}]), i} end, max_concurrency: 50)
      |> Enum.map(fn {:ok, pos_i} -> pos_i end)

    assert acked |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() == 200
    assert {:ok, records, :eof} = Log.read_range(:start, :end, 1000)
    assert Enum.map(records, fn {pos, "env", [{"e", i}]} -> {pos, i} end) == Enum.sort(acked)

    commits = Stream.repeatedly(fn -> receive(do: ({:commit, n} -> n), after: (0 -> nil)) end)
    assert commits |> Enum.take_while(& &1) |> Enum.count() < 200
  end

  test "a kill mid-commit keeps every acknowledged record", %{tmp_dir: dir} do
    pid = start(dir)
    test = self()

    writers =
      for w <- 1..8 do
        Task.async(fn ->
          Stream.iterate(1, &(&1 + 1))
          |> Enum.find(fn i ->
            case Log.append("env", [{w, i}]) do
              {:ok, pos} ->
                send(test, {:acked, {pos, "env", [{w, i}]}})
                false

              {:error, _} ->
                true
            end
          end)
        end)
      end

    first = for _ <- 1..50, do: receive(do: ({:acked, r} -> r))
    kill(pid)
    Task.await_many(writers)
    rest = Stream.repeatedly(fn -> receive(do: ({:acked, r} -> r), after: (0 -> nil)) end)
    acked = first ++ Enum.take_while(rest, & &1)

    start(dir)
    assert {:ok, records, :eof} = Log.read_range(:start, :end, 100_000)
    assert MapSet.subset?(MapSet.new(acked), MapSet.new(records))
  end

  # one restart per byte, each with a few fsyncs: slow on a bind-mounted tmp_dir under load
  @tag timeout: 300_000
  test "recovery keeps exactly the records before a torn tail", %{tmp_dir: dir} do
    start(dir)
    positions = for i <- 1..3, do: append!("env", [{"e", i}])
    stop_supervised!(Log)
    path = seg(dir, 0)
    data = File.read!(path)
    ends = Enum.map(tl(positions), &elem(&1, 1)) ++ [byte_size(data)]

    for cut <- 0..byte_size(data) do
      File.write!(path, binary_part(data, 0, cut))
      start(dir)
      kept = Enum.count(ends, &(&1 <= cut))
      assert {:ok, records, :eof} = Log.read_range(:start, :end, 10)
      assert Enum.map(records, &elem(&1, 0)) == Enum.take(positions, kept)
      assert File.stat!(path).size == Enum.at([0 | ends], kept)
      stop_supervised!(Log)
    end

    # zeroed or garbage bytes after the last record are a torn tail too
    File.write!(path, data <> <<0::64>> <> :crypto.strong_rand_bytes(13))
    start(dir)
    assert File.stat!(path).size == byte_size(data)
    assert append!("env", [{"e", 4}]) == {0, byte_size(data)}
  end

  test "a CRC mismatch drops that record and everything after it", %{tmp_dir: dir} do
    start(dir)
    [p1, {0, off2}, _] = for i <- 1..3, do: append!("env", [{"e", i}])
    stop_supervised!(Log)
    flip(seg(dir, 0), off2 + 12)

    start(dir)
    assert {:ok, [{^p1, "env", [{"e", 1}]}], :eof} = Log.read_range(:start, :end, 10)
    assert File.stat!(seg(dir, 0)).size == off2
  end

  test "a torn tail in a closed segment is cut at start, keeping later segments", %{tmp_dir: dir} do
    start(dir, segment_bytes: 1)
    positions = for i <- 1..3, do: append!("env", [{"e", i}])
    assert segs(dir) == [0, 1, 2]
    stop_supervised!(Log)
    size = File.stat!(seg(dir, 1)).size
    File.write!(seg(dir, 1), <<0::64, 1, 2, 3>>, [:append])

    start(dir)
    assert {:ok, records, :eof} = Log.read_range(:start, :end, 10)
    assert Enum.map(records, &elem(&1, 0)) == positions
    assert File.stat!(seg(dir, 1)).size == size
  end

  test "corruption followed by acknowledged records stops the start", %{tmp_dir: dir} do
    start(dir, segment_bytes: 300)
    for i <- 1..20, do: append!("env", [{"e", i}])
    assert [0, 1 | _] = segs(dir)
    stop_supervised!(Log)
    flip(seg(dir, 0), 12)
    test = self()
    handler = "wal-corrupt-#{inspect(self())}"

    :telemetry.attach(
      handler,
      [:ket, :ingest, :wal, :corrupt],
      fn _, m, meta, _ -> send(test, {:corrupt, m, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    size = File.stat!(seg(dir, 0)).size

    # a closed segment: any valid record after the bad one is acknowledged data
    assert {:error, {{:wal_corrupt, 0, 0}, _}} = start_supervised({Log, dir: dir})
    assert_receive {:corrupt, %{bytes: ^size}, %{segment: 0, offset: 0}}
    assert File.stat!(seg(dir, 0)).size == size
  end

  test "corruption with more than one commit after it in the last segment stops the start", %{
    tmp_dir: dir
  } do
    start(dir)
    append!("env", [{"e", 0}])
    mib = String.duplicate("x", 1024 * 1024)
    for i <- 1..17, do: append!("env", [{"e", i, mib}])
    stop_supervised!(Log)
    flip(seg(dir, 0), 12)

    assert {:error, {{:wal_corrupt, 0, 0}, _}} = start_supervised({Log, dir: dir})
    assert File.stat!(seg(dir, 0)).size > 17 * 1024 * 1024
  end

  test "corruption in a closed segment is reported by read_range", %{tmp_dir: dir} do
    start(dir, segment_bytes: 1)
    [p1, p2, _] = for i <- 1..3, do: append!("env", [{"e", i}])
    assert p2 == {1, 0}
    flip(seg(dir, 1), 12)
    assert Log.read_range(:start, :end, 10) == {:error, {:corrupt, p2}}
    assert {:ok, [{^p1, _, _}], :eof} = Log.read_range(:start, p2, 10)
  end

  test "segments rotate past segment_bytes and reads cross them", %{tmp_dir: dir} do
    start(dir, segment_bytes: 200)
    positions = for i <- 1..20, do: append!("env", [{"e", i}])
    assert length(segs(dir)) > 2
    assert {:ok, records, :eof} = Log.read_range(:start, :end, 100)
    assert Enum.map(records, &elem(&1, 0)) == positions
    assert Enum.map(records, fn {_, _, [{"e", i}]} -> i end) == Enum.to_list(1..20)
  end

  test "checkpoints are durable across a kill", %{tmp_dir: dir} do
    pid = start(dir)
    assert Log.checkpoints() == %{}
    for i <- 1..3, do: append!("env", [{"e", i}])
    assert :ok = Log.checkpoint(:batcher, {0, 10})
    assert :ok = Log.checkpoint(:hooks, {0, 5})
    assert :ok = Log.checkpoint(:batcher, {0, 20})
    kill(pid)

    start(dir)
    assert Log.checkpoints() == %{batcher: {0, 20}, hooks: {0, 5}}
    assert Path.wildcard(Path.join([dir, "checkpoints", "*.tmp"])) == []
  end

  test "truncation keeps the segments the slowest consumer needs", %{tmp_dir: dir} do
    start(dir, segment_bytes: 1)
    [p1, _, p3, p4, p5] = for i <- 1..5, do: append!("env", [{"e", i}])
    assert segs(dir) == [0, 1, 2, 3, 4]

    assert :ok = Log.truncate_below_min_checkpoint()
    assert segs(dir) == [0, 1, 2, 3, 4]

    :ok = Log.checkpoint(:fast, p5)
    :ok = Log.checkpoint(:slow, p3)
    assert :ok = Log.truncate_below_min_checkpoint()
    assert segs(dir) == [2, 3, 4]
    assert {:ok, [{^p3, _, _}, {^p4, _, _}, {^p5, _, _}], :eof} = Log.read_range(p1, :end, 10)

    # the open segment stays even when every consumer has passed it; rotation truncates too
    head = head()
    :ok = Log.checkpoint(:slow, head)
    :ok = Log.truncate_below_min_checkpoint()
    assert segs(dir) == [4]
    :ok = Log.checkpoint(:fast, head)
    append!("env", [{"e", 6}])
    assert segs(dir) == [5]
  end

  test "checkpoints of unregistered consumers do not pin truncation", %{tmp_dir: dir} do
    start(dir)
    :ok = Log.checkpoint(:gone, {0, 0})
    stop_supervised!(Log)

    start(dir, segment_bytes: 1, consumers: [:ch_events])
    assert Log.checkpoints() == %{gone: {0, 0}}
    for i <- 1..3, do: append!("env", [{"e", i}])

    # the registered consumer has not registered yet: nothing goes
    :ok = Log.truncate_below_min_checkpoint()
    assert segs(dir) == [0, 1, 2]

    :ok = Log.checkpoint(:ch_events, head())
    :ok = Log.truncate_below_min_checkpoint()
    assert segs(dir) == [2]

    # a consumer that checkpoints in this run counts although it is not listed
    :ok = Log.checkpoint(:hooks, {2, 0})
    append!("env", [{"e", 4}])
    assert segs(dir) == [2, 3]
  end

  test "a checkpoint past the head is refused, and clamped after recovery cut the log", %{
    tmp_dir: dir
  } do
    start(dir)
    [_, {0, off2}] = for i <- 1..2, do: append!("env", [{"e", i}])
    head = head()
    assert Log.checkpoint(:c, {0, elem(head, 1) + 1}) == {:error, :beyond_head}
    assert Log.checkpoint(:c, {1, 0}) == {:error, :beyond_head}
    :ok = Log.checkpoint(:c, head)
    stop_supervised!(Log)

    # what `none` loses on a power loss: the checkpoint is past the recovered data
    {:ok, fd} = :file.open(seg(dir, 0), [:read, :write, :raw])
    {:ok, _} = :file.position(fd, off2)
    :ok = :file.truncate(fd)
    :ok = :file.close(fd)

    start(dir)
    assert Log.checkpoints() == %{c: {0, off2}}
    # rewritten: new appends at off2 are not skipped after the next restart either
    append!("env", [{"e", 3}])
    stop_supervised!(Log)
    start(dir)
    assert Log.checkpoints() == %{c: {0, off2}}
    assert {:ok, [{{0, ^off2}, "env", [{"e", 3}]}], :eof} = Log.read_range({0, off2}, :end, 10)
  end

  test "an unreadable checkpoint counts as {0, 0} and is logged", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "checkpoints"))
    File.write!(Path.join([dir, "checkpoints", "broken.ckpt"]), "junk")

    log = capture_log(fn -> start(dir, segment_bytes: 1) end)
    assert log =~ "unreadable checkpoint"
    assert Log.checkpoints() == %{broken: {0, 0}}
    for i <- 1..3, do: append!("env", [{"e", i}])
    :ok = Log.checkpoint(:other, head())
    :ok = Log.truncate_below_min_checkpoint()
    assert segs(dir) == [0, 1, 2]
  end

  test "a budgeted consumer never counts for pressure and stops pinning truncation past its cap",
       %{tmp_dir: dir} do
    test = self()

    :telemetry.attach(
      "wal-budget-test",
      [:ket, :ingest, :wal, :budget_exceeded],
      fn _, m, meta, _ -> send(test, {:over, m, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("wal-budget-test") end)
    start(dir, segment_bytes: 1, max_bytes: 1_000, budgeted: [hooks: 1_000])
    :ok = Log.checkpoint(:hooks, {0, 0})
    assert Log.oldest() == {0, 0}
    [p1, p2 | _] = for i <- 1..4, do: append!("env", [{"e", String.duplicate("x", 230 + i)}])
    assert Log.bytes_between(p1, p2) == File.stat!(seg(dir, 0)).size
    assert Log.bytes_between(p1) == Enum.sum(for s <- segs(dir), do: File.stat!(seg(dir, s)).size)

    # the batcher caught up: the hook consumer's lag (over 80 % of max_bytes) does not reach the 503 gate
    :ok = Log.checkpoint(:batcher, head())
    assert Log.pressure() == :ok

    # within its cap the hook consumer holds the segments
    :ok = Log.checkpoint(:hooks, p2)
    :ok = Log.truncate_below_min_checkpoint()
    assert segs(dir) == [1, 2, 3]
    refute_received {:over, _, _}

    # more than 1000 bytes past it: the log stops waiting
    append!("env", [{"e", String.duplicate("y", 400)}])
    :ok = Log.truncate_below_min_checkpoint()
    assert segs(dir) == [4]
    assert_received {:over, %{bytes: bytes}, %{consumer: :hooks}}
    assert bytes > 1_000
    assert Log.oldest() == {4, 0}
    assert Log.bytes_between({0, 0}) == File.stat!(seg(dir, 4)).size
  end

  test "pressure flips at the backlog gate and the free-disk floor", %{tmp_dir: dir} do
    on_exit(fn -> :persistent_term.erase(@free) end)
    start(dir, max_bytes: 1_000, min_free_bytes: 100)
    assert Log.pressure() == :ok

    append!("env", [{"small", 1}])
    assert Log.pressure() == :ok
    append!("env", [{"big", String.duplicate("x", 800)}])
    # 80 % of 1000 bytes behind the (absent) slowest checkpoint
    assert Log.pressure() == :high

    {:ok, head} = Log.subscribe(self())
    :ok = Log.checkpoint(:c, head)
    assert Log.pressure() == :ok
    :ok = Log.checkpoint(:d, {0, 0})
    assert Log.pressure() == :high
    :ok = Log.checkpoint(:d, head)
    assert Log.pressure() == :ok

    check_disk = fn free ->
      :persistent_term.put(@free, free)
      await_free(free)
      Log.pressure()
    end

    assert check_disk.(99) == :high
    assert check_disk.(100) == :ok
    assert check_disk.(nil) == :ok
  end

  test "pressure trips while the writer's mailbox is backed up", %{tmp_dir: dir} do
    start(dir)
    assert Log.pressure() == :ok
    :sys.suspend(Log)
    # a stalled fsync: the writer takes no messages while appends queue up
    for _ <- 1..2049, do: send(Log, :commit)
    assert Log.pressure() == :high
    :sys.resume(Log)
    :sys.get_state(Log)
    assert Log.pressure() == :ok
  end

  test "a hung disk sample does not stall commits", %{tmp_dir: dir} do
    start(dir, disk_free: fn _ -> Process.sleep(:infinity) end)
    assert {:ok, _} = Log.append("env", [{"e", 1}])
    assert :sys.get_state(Log).sampling?
  end

  test "a failed write answers the callers and recovery keeps only the acknowledged records", %{
    tmp_dir: dir
  } do
    pid = start(dir)
    p1 = append!("env", [{"e", 1}])
    ref = Process.monitor(pid)

    # a descriptor that refuses writes (and the cut back), as a dead disk would
    :sys.replace_state(Log, fn st ->
      {:ok, ro} = :file.open(seg(dir, 0), [:read, :raw, :binary])
      %{st | fd: ro}
    end)

    assert {:error, _} = Log.append("env", [{"e", 2}])
    assert_receive {:DOWN, ^ref, :process, ^pid, {:wal_write, _, _}}

    start(dir)
    assert {:ok, [{^p1, "env", [{"e", 1}]}], :eof} = Log.read_range(:start, :end, 10)
  end

  test "a failed rotation answers the callers and stops the log", %{tmp_dir: dir} do
    pid = start(dir, segment_bytes: 1)
    p1 = append!("env", [{"e", 1}])
    ref = Process.monitor(pid)

    :sys.replace_state(Log, fn st ->
      :ok = :file.close(st.fd)
      st
    end)

    assert {:error, _} = Log.append("env", [{"e", 2}])
    assert_receive {:DOWN, ^ref, :process, ^pid, {:wal_rotate, _}}

    start(dir)
    assert {:ok, [{^p1, "env", [{"e", 1}]}], :eof} = Log.read_range(:start, :end, 10)
  end

  test "subscribers hear about each commit", %{tmp_dir: dir} do
    start(dir)
    assert {:ok, {0, 0} = head} = Log.subscribe(self())
    assert append!("env", [{"e", 1}]) == head
    assert_receive {:wal_committed, ^head, to}
    assert {:ok, [{^head, "env", [{"e", 1}]}], :eof} = Log.read_range(head, to, 10)
    assert append!("env", [{"e", 2}]) == to
    assert_receive {:wal_committed, ^to, _}
  end

  test "the Disk sink appends through the log and fails closed without it", %{tmp_dir: dir} do
    assert Disk.append("env", [{"e", 1}]) == {:error, :unavailable}
    assert Disk.pressure() == :high
    assert Log.read_range(:start, :end, 1) == {:error, :unavailable}

    start(dir)
    assert Disk.append("env", [{"e", 1}]) == :ok
    assert Disk.pressure() == :ok
    assert {:ok, [{{0, 0}, "env", [{"e", 1}]}], :eof} = Log.read_range(:start, :end, 10)
  end
end
