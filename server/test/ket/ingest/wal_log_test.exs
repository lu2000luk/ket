defmodule Ket.Ingest.WAL.LogTest do
  # the log is a named singleton with a named ETS table: not async
  use ExUnit.Case, async: false

  import Bitwise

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

  defp flip(path, at) do
    <<pre::binary-size(at), b, rest::binary>> = File.read!(path)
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
              {:ok, pos} -> send(test, {:acked, {pos, "env", [{w, i}]}}) && false
              {:error, _} -> true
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
    :ok = Log.checkpoint(:slow, {4, 1_000})
    :ok = Log.truncate_below_min_checkpoint()
    assert segs(dir) == [4]
    :ok = Log.checkpoint(:fast, {5, 0})
    :ok = Log.checkpoint(:slow, {5, 0})
    append!("env", [{"e", 6}])
    assert segs(dir) == [5]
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
      send(Log, :check_disk)
      :sys.get_state(Log)
      Log.pressure()
    end

    assert check_disk.(99) == :high
    assert check_disk.(100) == :ok
    assert check_disk.(nil) == :ok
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
