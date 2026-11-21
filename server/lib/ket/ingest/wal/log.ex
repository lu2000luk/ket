defmodule Ket.Ingest.WAL.Log do
  @moduledoc """
  The edge node's write-ahead log (01 §6.3, 02 §6.6): one log per node, segment files `<seq>.seg` in
  `KET_WAL_DIR`, rotated past 64 MiB. A record is `u32 len | u32 crc32c | payload` (big-endian), the payload
  `u8 format (1) | :erlang.term_to_binary({env_id, events})`, one record per `append/2`.

  Group commit: appends that arrive within the commit window (2 ms; 10 ms with `KET_WAL_FSYNC=interval_10ms`)
  or until 256 KiB is pending go out as one `:file.write/2` plus `:file.datasync/1`, and every caller is
  answered only after it (`none` skips the datasync: survives a process crash, not a power loss). On start the
  last segment is scanned and a torn or corrupt tail is cut off, keeping every record before it; older
  segments were synced before rotation.

  Positions: `{segment, offset}` is the byte offset where a record starts. Positions compare in term order, and
  `{s, size of s}` is the same place as `{s + 1, 0}`. A position used as a range end or a checkpoint is
  exclusive (everything before it).

  Consumers (batchers, replay, the hook consumer) read with `read_range/3` and record progress with
  `checkpoint/2`, the position to resume from; one process per consumer name. Segments every consumer has
  passed are deleted by `truncate_below_min_checkpoint/0`, which also runs on every rotation and every 30 s
  (so an idle log frees what its consumers caught up on); with no checkpoint nothing is deleted. A consumer
  registers a checkpoint before it first reads, or truncation would not wait for it. `subscribe/1` answers the
  committed head; after each commit subscribers get `{:wal_committed, from, to}` (the commit's first record, its
  exclusive end), so a consumer replays `[checkpoint, head)` and then follows the notifications with no gap or
  overlap.

  `pressure/0` is `:high` while the bytes behind the slowest checkpoint (every byte when there is none) reach
  80 % of `KET_WAL_MAX_BYTES`, free disk is under `min_free_bytes` (sampled every 5 s), or the mailbox holds
  over 10k messages (02 §6.3).

  Telemetry: `[:ket, :ingest, :wal, :commit]` (`records`, `bytes`, `backlog_bytes`, `duration` in native
  units) and `[:ket, :ingest, :wal, :recover]` (`segments`, `truncated_bytes`).

  The WAL is not replicated (OD-40): `KET_WAL_DIR` belongs on durable storage.
  """
  use GenServer

  require Logger

  @type pos :: {segment :: non_neg_integer(), offset :: non_neg_integer()}
  @type entry :: {pos(), String.t(), [Ket.Ingest.event()]}

  @format 1
  @header 8
  @commit_bytes 256 * 1024
  @gate 0.8
  @max_mailbox 10_000
  @disk_check_ms 5_000
  @truncate_ms 30_000
  @read_ahead 1024 * 1024
  @call_timeout 10_000
  @max_payload 0xFFFFFFFF

  @defaults [
    max_bytes: 20 * 1024 * 1024 * 1024,
    fsync: :group,
    segment_bytes: 64 * 1024 * 1024,
    min_free_bytes: 1024 * 1024 * 1024,
    disk_free: &__MODULE__.disksup_free/1
  ]

  @doc """
  Options: `dir` (required), `max_bytes`, `fsync` (`:group | :interval_10ms | :none`), `segment_bytes`,
  `min_free_bytes` and `disk_free` (`(dir -> free bytes | nil)`, `:disksup` by default). `nil` values take
  the default.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Appends one record; answers after the group commit's fsync with the record's position."
  @spec append(String.t(), [Ket.Ingest.event()]) :: {:ok, pos()} | {:error, term()}
  def append(env_id, events) when is_binary(env_id) and is_list(events) do
    payload = <<@format, :erlang.term_to_binary({env_id, events})::binary>>

    if byte_size(payload) > @max_payload,
      do: {:error, :too_large},
      else: call({:append, frame(payload), @header + byte_size(payload)})
  end

  @doc """
  Committed records with `from <= pos < to`, at most `max_records`, oldest first. `next` is where the
  following call starts when `max_records` cut the range short, `:eof` when the range is exhausted. A `from`
  below the oldest kept segment starts at it.
  """
  @spec read_range(pos() | :start, pos() | :end, pos_integer()) ::
          {:ok, [entry()], pos() | :eof} | {:error, term()}
  def read_range(from, to, max_records) when is_integer(max_records) and max_records > 0 do
    with {:ok, {dir, first, head}} <- lookup(:info) do
      stop = if to == :end, do: head, else: min(to, head)
      start = if from == :start, do: {first, 0}, else: max(from, {first, 0})
      read(dir, start, stop, max_records, [])
    end
  end

  @doc "Durably records that `consumer` is done with everything before `pos`. One process per consumer."
  @spec checkpoint(atom(), pos()) :: :ok | {:error, term()}
  def checkpoint(consumer, {seg, off} = pos)
      when is_atom(consumer) and is_integer(seg) and seg >= 0 and is_integer(off) and off >= 0 do
    with {:ok, {dir, _, _}} <- lookup(:info),
         ckpt_dir = Path.join(dir, "checkpoints"),
         path = Path.join(ckpt_dir, "#{consumer}.ckpt"),
         :ok <- File.write(path <> ".tmp", frame(:erlang.term_to_binary(pos)), [:sync]),
         :ok <- File.rename(path <> ".tmp", path),
         :ok <- Ket.Wire.fsync_dir(ckpt_dir) do
      call({:checkpoint, consumer, pos})
    end
  end

  @doc "Every consumer's checkpoint."
  @spec checkpoints() :: %{atom() => pos()}
  def checkpoints do
    case lookup(:checkpoints) do
      {:ok, map} -> map
      _ -> %{}
    end
  end

  @doc "Deletes the segments below the slowest checkpoint (never the open one); nothing without checkpoints."
  @spec truncate_below_min_checkpoint() :: :ok | {:error, term()}
  def truncate_below_min_checkpoint, do: call(:truncate)

  @doc "`:high` when ingest should shed (see the moduledoc), or when the log is not running."
  @spec pressure() :: :ok | :high
  def pressure do
    case lookup(:pressure) do
      {:ok, :ok} -> :ok
      _ -> :high
    end
  end

  @doc """
  Sends `pid` `{:wal_committed, from, to}` after every commit until it exits. Answers the committed head, the
  exclusive end of what is readable now.
  """
  @spec subscribe(pid()) :: {:ok, pos()} | {:error, term()}
  def subscribe(pid \\ self()), do: call({:subscribe, pid})

  @doc false
  def disksup_free(dir) do
    case :disksup.get_disk_info(String.to_charlist(dir)) do
      [{_id, total_kib, avail_kib, _capacity}] when total_kib > 0 -> avail_kib * 1024
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp call(msg) do
    GenServer.call(__MODULE__, msg, @call_timeout)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp lookup(key) do
    case :ets.lookup(__MODULE__, key) do
      [{^key, value}] -> {:ok, value}
      [] -> {:error, :unavailable}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp frame(payload), do: [<<byte_size(payload)::32, Ket.Wire.crc32c(payload)::32>>, payload]

  defp seg_path(dir, seg),
    do: Path.join(dir, String.pad_leading(Integer.to_string(seg), 20, "0") <> ".seg")

  ## reading

  defp read(_dir, at, stop, _left, acc) when at >= stop, do: {:ok, Enum.reverse(acc), :eof}
  defp read(_dir, at, _stop, 0, acc), do: {:ok, Enum.reverse(acc), at}

  defp read(dir, {seg, off}, stop, left, acc) do
    path = seg_path(dir, seg)

    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, fd} <- :file.open(path, [:read, :raw, :binary, {:read_ahead, @read_ahead}]) do
      limit = if seg == elem(stop, 0), do: elem(stop, 1), else: size

      result =
        try do
          {:ok, _} = :file.position(fd, off)
          read_segment(fd, {seg, off}, limit, stop, left, acc)
        after
          :file.close(fd)
        end

      case result do
        {:segment_end, left, acc} -> read(dir, {seg + 1, 0}, stop, left, acc)
        result -> result
      end
    end
  end

  defp read_segment(fd, {seg, off} = at, limit, stop, left, acc) do
    cond do
      at >= stop ->
        {:ok, Enum.reverse(acc), :eof}

      left == 0 ->
        {:ok, Enum.reverse(acc), at}

      off >= limit ->
        {:segment_end, left, acc}

      true ->
        with {:ok, len, <<@format, term::binary>>} <- next_record(fd, limit - off),
             {env_id, events} <- :erlang.binary_to_term(term) do
          read_segment(fd, {seg, off + len}, limit, stop, left - 1, [{at, env_id, events} | acc])
        else
          _ -> {:error, {:corrupt, at}}
        end
    end
  end

  # `avail` bounds `len`, so a garbage length never allocates past the file
  defp next_record(fd, avail) do
    with {:ok, <<len::32, crc::32>>} when len > 0 and len <= avail - @header <-
           :file.read(fd, @header),
         {:ok, <<_::binary-size(^len)>> = payload} <- :file.read(fd, len),
         ^crc <- Ket.Wire.crc32c(payload) do
      {:ok, @header + len, payload}
    else
      :eof -> :eof
      _ -> :bad
    end
  end

  ## server

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    opts = Keyword.merge(@defaults, Enum.reject(opts, fn {_, v} -> is_nil(v) end))
    dir = Keyword.fetch!(opts, :dir)
    File.mkdir_p!(Path.join(dir, "checkpoints"))
    sizes = recover(dir)
    seg = sizes |> Map.keys() |> Enum.max()
    {:ok, fd} = open_segment(dir, seg)
    {:ok, _} = :file.position(fd, sizes[seg])
    ckpts = load_checkpoints(Path.join(dir, "checkpoints"))
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    :ets.insert(__MODULE__, [{:checkpoints, ckpts}, {:pressure, :high}])
    fsync = Keyword.fetch!(opts, :fsync)

    st = %{
      dir: dir,
      fd: fd,
      seg: seg,
      size: sizes[seg],
      first: sizes |> Map.keys() |> Enum.min(),
      sizes: sizes,
      total: sizes |> Map.values() |> Enum.sum(),
      behind: 0,
      ckpts: ckpts,
      pending: [],
      pending_bytes: 0,
      timer: nil,
      window: if(fsync == :interval_10ms, do: 10, else: 2),
      sync?: fsync != :none,
      segment_bytes: Keyword.fetch!(opts, :segment_bytes),
      max_bytes: Keyword.fetch!(opts, :max_bytes),
      min_free: Keyword.fetch!(opts, :min_free_bytes),
      disk_free: Keyword.fetch!(opts, :disk_free),
      free: nil,
      subs: %{},
      pressure: :high
    }

    put_info(st)
    send(self(), :check_disk)
    Process.send_after(self(), :truncate, @truncate_ms)
    {:ok, refresh(%{st | behind: behind(st)})}
  end

  @impl true
  def handle_call({:append, frame, n}, from, st) do
    st = %{st | pending: [{from, frame, n} | st.pending], pending_bytes: st.pending_bytes + n}

    cond do
      st.pending_bytes >= @commit_bytes -> commit(st)
      st.timer -> {:noreply, st}
      true -> {:noreply, %{st | timer: Process.send_after(self(), :commit, st.window)}}
    end
  end

  def handle_call({:checkpoint, consumer, pos}, _from, st) do
    ckpts = Map.put(st.ckpts, consumer, pos)
    :ets.insert(__MODULE__, {:checkpoints, ckpts})
    st = %{st | ckpts: ckpts}
    {:reply, :ok, refresh(%{st | behind: behind(st)})}
  end

  def handle_call(:truncate, _from, st), do: {:reply, :ok, truncate(st)}

  def handle_call({:subscribe, pid}, _from, st) do
    subs =
      if Map.has_key?(st.subs, pid),
        do: st.subs,
        else: Map.put(st.subs, pid, Process.monitor(pid))

    {:reply, {:ok, {st.seg, st.size}}, %{st | subs: subs}}
  end

  @impl true
  # a stale timer after a size-triggered commit only commits the next window early
  def handle_info(:commit, st), do: commit(st)

  def handle_info(:check_disk, st) do
    Process.send_after(self(), :check_disk, @disk_check_ms)
    {:noreply, refresh(%{st | free: st.disk_free.(st.dir)})}
  end

  def handle_info(:truncate, st) do
    Process.send_after(self(), :truncate, @truncate_ms)
    {:noreply, truncate(st)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, st),
    do: {:noreply, %{st | subs: Map.delete(st.subs, pid)}}

  @impl true
  # drain (trap_exit): answer what is pending rather than dropping it
  def terminate(_reason, st), do: commit(st)

  ## commit

  defp commit(%{pending: []} = st), do: {:noreply, %{st | timer: cancel(st.timer)}}

  defp commit(st) do
    entries = Enum.reverse(st.pending)
    bytes = st.pending_bytes
    st = %{st | pending: [], pending_bytes: 0, timer: cancel(st.timer)}
    t0 = System.monotonic_time()

    case maybe_rotate(st, bytes) do
      {:ok, st} ->
        case write(st, Enum.map(entries, &elem(&1, 1))) do
          :ok -> {:noreply, committed(st, entries, bytes, t0)}
          {:error, reason} -> failed(st, entries, reason)
        end

      {:error, reason, st} ->
        reply_all(entries, {:error, reason})
        {:stop, {:wal_rotate, reason}, st}
    end
  end

  defp write(st, iodata) do
    with :ok <- :file.write(st.fd, iodata) do
      if st.sync?, do: :file.datasync(st.fd), else: :ok
    end
  end

  # head and pressure are published before any reply, so a caller's next read or pressure check sees its commit
  defp committed(%{seg: seg, size: start} = st, entries, bytes, t0) do
    size = start + bytes
    st = %{st | size: size, sizes: Map.put(st.sizes, seg, size), total: st.total + bytes}
    put_info(st)
    st = refresh(st)

    ^size =
      Enum.reduce(entries, start, fn {from, _, n}, off ->
        GenServer.reply(from, {:ok, {seg, off}})
        off + n
      end)

    for {pid, _} <- st.subs, do: send(pid, {:wal_committed, {seg, start}, {seg, size}})

    :telemetry.execute(
      [:ket, :ingest, :wal, :commit],
      %{
        records: length(entries),
        bytes: bytes,
        backlog_bytes: st.total - st.behind,
        duration: System.monotonic_time() - t0
      },
      %{segment: seg}
    )

    st
  end

  # Cut back to the last commit so the file never holds a record no caller was told about; free = 0 holds
  # the pressure gate (ENOSPC is the usual cause) until the next disk sample.
  defp failed(st, entries, reason) do
    reply_all(entries, {:error, reason})
    Logger.error("ket wal: commit failed: #{inspect(reason)}")

    with {:ok, _} <- :file.position(st.fd, st.size), :ok <- :file.truncate(st.fd) do
      {:noreply, refresh(%{st | free: 0})}
    else
      {:error, cut} -> {:stop, {:wal_write, reason, cut}, st}
    end
  end

  defp reply_all(entries, reply), do: Enum.each(entries, &GenServer.reply(elem(&1, 0), reply))

  defp cancel(nil), do: nil

  defp cancel(ref) do
    Process.cancel_timer(ref)
    nil
  end

  defp maybe_rotate(%{size: size} = st, bytes) when size == 0 or size + bytes <= st.segment_bytes,
    do: {:ok, st}

  defp maybe_rotate(st, _bytes) do
    seg = st.seg + 1

    with :ok <- :file.close(st.fd),
         {:ok, fd} <- open_segment(st.dir, seg) do
      {:ok, truncate(%{st | fd: fd, seg: seg, size: 0, sizes: Map.put(st.sizes, seg, 0)})}
    else
      {:error, reason} -> {:error, reason, st}
    end
  end

  # [:read, :write] creates without truncating; the dir fsync makes a new segment's name durable
  defp open_segment(dir, seg) do
    with {:ok, fd} <- :file.open(seg_path(dir, seg), [:read, :write, :raw, :binary]),
         :ok <- Ket.Wire.fsync_dir(dir) do
      {:ok, fd}
    end
  end

  ## checkpoints, truncation, pressure

  defp truncate(%{ckpts: ckpts} = st) when map_size(ckpts) == 0, do: st

  defp truncate(st) do
    {min_seg, _} = st.ckpts |> Map.values() |> Enum.min()

    gone =
      for {seg, _} <- st.sizes,
          seg < min_seg and seg != st.seg,
          File.rm(seg_path(st.dir, seg)) in [:ok, {:error, :enoent}],
          do: seg

    sizes = Map.drop(st.sizes, gone)
    freed = st.sizes |> Map.take(gone) |> Map.values() |> Enum.sum()
    st = %{st | sizes: sizes, total: st.total - freed, first: sizes |> Map.keys() |> Enum.min()}
    put_info(st)
    refresh(%{st | behind: behind(st)})
  end

  defp behind(%{ckpts: ckpts}) when map_size(ckpts) == 0, do: 0

  defp behind(st) do
    {min_seg, min_off} = st.ckpts |> Map.values() |> Enum.min()

    Enum.reduce(st.sizes, 0, fn
      {seg, n}, acc when seg < min_seg -> acc + n
      {^min_seg, n}, acc -> acc + min(min_off, n)
      _, acc -> acc
    end)
  end

  defp refresh(st) do
    {:message_queue_len, queued} = Process.info(self(), :message_queue_len)

    high? =
      st.total - st.behind >= st.max_bytes * @gate or
        (is_integer(st.free) and st.free < st.min_free) or queued > @max_mailbox

    pressure = if high?, do: :high, else: :ok
    if pressure != st.pressure, do: :ets.insert(__MODULE__, {:pressure, pressure})
    %{st | pressure: pressure}
  end

  defp put_info(st), do: :ets.insert(__MODULE__, {:info, {st.dir, st.first, {st.seg, st.size}}})

  ## recovery

  defp recover(dir) do
    segs =
      dir
      |> File.ls!()
      |> Enum.flat_map(fn name ->
        case Integer.parse(name) do
          {seg, ".seg"} -> [seg]
          _ -> []
        end
      end)
      |> Enum.sort()

    case segs do
      [] ->
        %{0 => 0}

      _ ->
        last = List.last(segs)
        path = seg_path(dir, last)
        {valid, size} = scan(path)
        if valid < size, do: cut(path, valid, size)

        :telemetry.execute(
          [:ket, :ingest, :wal, :recover],
          %{segments: length(segs), truncated_bytes: size - valid},
          %{segment: last}
        )

        Map.new(segs, fn
          ^last -> {last, valid}
          seg -> {seg, File.stat!(seg_path(dir, seg)).size}
        end)
    end
  end

  defp scan(path) do
    %File.Stat{size: size} = File.stat!(path)
    {:ok, fd} = :file.open(path, [:read, :raw, :binary, {:read_ahead, @read_ahead}])

    try do
      {scan_valid(fd, 0, size), size}
    after
      :file.close(fd)
    end
  end

  defp scan_valid(fd, off, size) do
    case next_record(fd, size - off) do
      {:ok, len, _} -> scan_valid(fd, off + len, size)
      _ -> off
    end
  end

  defp cut(path, valid, size) do
    Logger.warning(
      "ket wal: dropping a torn tail of #{size - valid} bytes at #{valid} in #{path}"
    )

    {:ok, fd} = :file.open(path, [:read, :write, :raw, :binary])
    {:ok, _} = :file.position(fd, valid)
    :ok = :file.truncate(fd)
    :ok = :file.datasync(fd)
    :file.close(fd)
  end

  defp load_checkpoints(dir) do
    for name <- File.ls!(dir),
        Path.extname(name) == ".ckpt",
        {:ok, pos} <- [read_checkpoint(Path.join(dir, name))],
        into: %{},
        # the names are the consumer atoms this module wrote
        do: {String.to_atom(Path.rootname(name)), pos}
  end

  defp read_checkpoint(path) do
    with {:ok, <<len::32, crc::32, payload::binary-size(len)>>} <- File.read(path),
         ^crc <- Ket.Wire.crc32c(payload),
         {seg, off} = pos when is_integer(seg) and is_integer(off) <-
           :erlang.binary_to_term(payload) do
      {:ok, pos}
    else
      _ -> :error
    end
  end
end
