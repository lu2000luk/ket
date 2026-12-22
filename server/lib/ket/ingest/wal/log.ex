defmodule Ket.Ingest.WAL.Log do
  @moduledoc """
  The edge node's write-ahead log (01 §6.3, 02 §6.6): one log per node, segment files `<seq>.seg` in
  `KET_WAL_DIR`, rotated past 64 MiB. A record is `u32 len | u32 crc32c | payload` (big-endian), the payload
  `u8 format (1) | :erlang.term_to_binary({env_id, events})`, one record per `append/2`.

  Group commit: appends that arrive within the commit window (2 ms; 10 ms with `KET_WAL_FSYNC=interval_10ms`)
  or until 256 KiB is pending go out as one `:file.write/2` plus `:file.datasync/1`, and every caller is
  answered only after it (`none` skips the datasync: survives a process crash, not a power loss). A rotation
  datasyncs the segment it closes, in every mode.

  Recovery scans every segment from the slowest counted checkpoint's on (all of them without one). At the first
  bad record it cuts the segment when that is a torn tail: no valid record follows it, or (last segment only)
  the rest is no longer than one group commit plus one record (the unsynced commit, which page writeback may
  have torn out of order). Anything else is corruption of acknowledged data: the log refuses to start
  (`{:wal_corrupt, segment, offset}`, telemetry `[:ket, :ingest, :wal, :corrupt]`) rather than drop it.

  Positions: `{segment, offset}` is the byte offset where a record starts. Positions compare in term order, and
  `{s, size of s}` is the same place as `{s + 1, 0}`. A position used as a range end or a checkpoint is
  exclusive (everything before it).

  Consumers (batchers, replay, the hook consumer) read with `read_range/3` and record progress with
  `checkpoint/2`, the position to resume from; one process per consumer name. Segments every consumer has
  passed are deleted by `truncate_below_min_checkpoint/0`, which also runs on every rotation and every 30 s
  (so an idle log frees what its consumers caught up on); with no checkpoint nothing is deleted. A consumer
  registers a checkpoint before it first reads, or truncation would not wait for it. Truncation and pressure
  count the stored checkpoints of the `consumers` option (every stored one when it is `nil`) and those written
  in this run, so the file of a consumer a release removed no longer pins the log. At start a checkpoint past
  the recovered data is clamped to it (and rewritten); an unreadable one counts as `{0, 0}`. `checkpoint/2`
  refuses a position past the committed head. `subscribe/1` answers the
  committed head; after each commit subscribers get `{:wal_committed, from, to}` (the commit's first record, its
  exclusive end), so a consumer replays `[checkpoint, head)` and then follows the notifications with no gap or
  overlap.

  `pressure/0` is `:high` while the bytes behind the slowest checkpoint (every byte when there is none) reach
  80 % of `KET_WAL_MAX_BYTES`, free disk is under `min_free_bytes` (sampled every 5 s off the writer), or the
  log's mailbox holds over 2048 messages (02 §6.3; read by the caller, so it trips during a stalled fsync).

  Budgeted consumers (`budgeted: [{name, cap_bytes}]`, the edge's hook WAL consumer, 03 §10.1) keep their own
  retention budget: their checkpoints never count for pressure, and truncation ignores one once more than
  `cap_bytes` of the log lies past it (telemetry `[:ket, :ingest, :wal, :budget_exceeded]`, `bytes`; meta
  `consumer`). The consumer spills to Oban well before that (`Ket.Scripts.Dispatch.WalConsumer`); the cap is the
  backstop for a consumer that stopped, so it never blocks segment deletion for the batchers. `bytes_between/2`
  and `oldest/0` let such a consumer measure its lag and notice records truncated past it.

  Telemetry: `[:ket, :ingest, :wal, :commit]` (`records`, `bytes`, `backlog_bytes`, `duration` in native
  units), `[:ket, :ingest, :wal, :recover]` (`segments`, `truncated_bytes`) and `[:ket, :ingest, :wal, :corrupt]`
  (`bytes` from the bad record on; `segment`, `offset`).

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
  # 13 §20.3: request traces stop at half the budget, long before ingest sheds
  @half 0.5
  # half the default ingest_max_inflight (4096): appends are calls bounded by it, so 10k was never reached
  @max_mailbox 2048
  @disk_check_ms 5_000
  @truncate_ms 30_000
  @read_ahead 1024 * 1024
  @call_timeout 10_000
  @max_payload 0xFFFFFFFF
  # shortcut: assumes a record < 16 MiB (request bodies inflate to <= 4 MiB); raise it if records grow
  @max_torn @commit_bytes + 16 * 1024 * 1024

  @defaults [
    max_bytes: 20 * 1024 * 1024 * 1024,
    fsync: :group,
    segment_bytes: 64 * 1024 * 1024,
    min_free_bytes: 1024 * 1024 * 1024,
    disk_free: &__MODULE__.disksup_free/1,
    budgeted: []
  ]

  @doc """
  Options: `dir` (required), `max_bytes`, `fsync` (`:group | :interval_10ms | :none`), `segment_bytes`,
  `min_free_bytes`, `disk_free` (`(dir -> free bytes | nil)`, `:disksup` by default), `consumers` (the
  names whose stored checkpoints count, see the moduledoc; `nil`: all) and `budgeted` (`[{name, cap_bytes}]`, see
  the moduledoc). `nil` values take the default.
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
  following call starts when `max_records` (or `max_bytes` of records, at least one is read) cut the range short,
  `:eof` when the range is exhausted. A `from` below the oldest kept segment starts at it. With `env` only that
  environment's records are decoded and returned; the others count toward `max_bytes` alone.
  """
  @spec read_range(
          pos() | :start,
          pos() | :end,
          pos_integer(),
          pos_integer() | :infinity,
          String.t() | nil
        ) :: {:ok, [entry()], pos() | :eof} | {:error, term()}
  def read_range(from, to, max_records, max_bytes \\ :infinity, env \\ nil)
      when is_integer(max_records) and max_records > 0 and
             (max_bytes == :infinity or (is_integer(max_bytes) and max_bytes > 0)) do
    with {:ok, {dir, first, head}} <- lookup(:info) do
      stop = if to == :end, do: head, else: min(to, head)
      start = if from == :start, do: {first, 0}, else: max(from, {first, 0})
      read({dir, env}, start, stop, {max_records, max_bytes}, [])
    end
  end

  @doc "The committed head, `nil` when the log is not running."
  @spec head() :: pos() | nil
  def head do
    case lookup(:info) do
      {:ok, {_, _, head}} -> head
      _ -> nil
    end
  end

  @doc """
  Durably stores the state of a `Ket.Ingest.WAL.Group` (its members' cursors) next to the checkpoints, as
  `<name>.members`: integers, strings, lists, tuples and maps only.
  """
  @spec put_members(atom(), term()) :: :ok | {:error, term()}
  def put_members(name, term) when is_atom(name) do
    with {:ok, {dir, _, _}} <- lookup(:info),
         do: write_state(Path.join(dir, "checkpoints"), "#{name}.members", term)
  end

  @doc "What `put_members/2` stored last; `nil` without one, or when it does not read back."
  @spec members(atom()) :: term()
  def members(name) when is_atom(name) do
    with {:ok, {dir, _, _}} <- lookup(:info),
         {:ok, term} <- read_state(Path.join([dir, "checkpoints", "#{name}.members"])) do
      term
    else
      _ -> nil
    end
  end

  @doc """
  Durably records that `consumer` is done with everything before `pos`, at most the committed head
  (`{:error, :beyond_head}` otherwise). One process per consumer.
  """
  @spec checkpoint(atom(), pos()) :: :ok | {:error, term()}
  def checkpoint(consumer, {seg, off} = pos)
      when is_atom(consumer) and is_integer(seg) and seg >= 0 and is_integer(off) and off >= 0 do
    with {:ok, {dir, _, head}} <- lookup(:info),
         :ok <- if(pos > head, do: {:error, :beyond_head}, else: :ok),
         :ok <- write_checkpoint(Path.join(dir, "checkpoints"), consumer, pos) do
      call({:checkpoint, consumer, pos})
    end
  end

  defp write_checkpoint(ckpt_dir, consumer, pos),
    do: write_state(ckpt_dir, "#{consumer}.ckpt", pos)

  # a file named after a pipeline consumer atom under KET_WAL_DIR
  # sobelow_skip ["Traversal.FileModule"]
  defp write_state(ckpt_dir, name, term) do
    path = Path.join(ckpt_dir, name)

    with :ok <- File.write(path <> ".tmp", frame(:erlang.term_to_binary(term)), [:sync]),
         :ok <- File.rename(path <> ".tmp", path) do
      Ket.Wire.fsync_dir(ckpt_dir)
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

  @doc """
  Bytes of the log from `from` to `to` (`:end`: the committed head), counting only kept segments; 0 when the log
  is not running.
  """
  @spec bytes_between(pos(), pos() | :end) :: non_neg_integer()
  def bytes_between(from, to \\ :end) do
    with {:ok, sizes} <- lookup(:sizes),
         {:ok, {_, _, head}} <- lookup(:info) do
      to = if to == :end, do: head, else: min(to, head)
      max(bytes_after(sizes, from) - bytes_after(sizes, to), 0)
    else
      _ -> 0
    end
  end

  @doc "The oldest readable position (`{first kept segment, 0}`), `nil` when the log is not running."
  @spec oldest() :: pos() | nil
  def oldest do
    case lookup(:info) do
      {:ok, {_, first, _}} -> {first, 0}
      _ -> nil
    end
  end

  # bytes of the kept segments at or after `{s, o}`
  defp bytes_after(sizes, {s, o}) do
    Enum.reduce(sizes, 0, fn
      {seg, n}, acc when seg > s -> acc + n
      {^s, n}, acc -> acc + max(n - o, 0)
      _, acc -> acc
    end)
  end

  @doc """
  Deletes the segments below the slowest checkpoint (never the open one); nothing without checkpoints. A budgeted
  consumer past its cap does not count (see the moduledoc).
  """
  @spec truncate_below_min_checkpoint() :: :ok | {:error, term()}
  def truncate_below_min_checkpoint, do: call(:truncate)

  @doc "`:high` when ingest should shed (see the moduledoc), or when the log is not running."
  @spec pressure() :: :ok | :high
  def pressure do
    with {:ok, :ok} <- lookup(:pressure),
         pid when is_pid(pid) <- Process.whereis(__MODULE__),
         {:message_queue_len, n} when n <= @max_mailbox <- Process.info(pid, :message_queue_len) do
      :ok
    else
      _ -> :high
    end
  end

  @doc "`:high` as `pressure/0`, else `:half` while the bytes behind the slowest checkpoint reach 50 % of `max_bytes`."
  @spec level() :: :ok | :half | :high
  def level do
    case pressure() do
      :high -> :high
      :ok -> if lookup(:half) == {:ok, true}, do: :half, else: :ok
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
  # out of records or bytes (`:infinity`, an atom, compares above every integer)
  defp read(_dir, at, _stop, {n, b}, acc) when n == 0 or b <= 0, do: {:ok, Enum.reverse(acc), at}

  defp read({dir, env} = src, {seg, off}, stop, left, acc) do
    path = seg_path(dir, seg)

    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, fd} <- :file.open(path, [:read, :raw, :binary, {:read_ahead, @read_ahead}]) do
      limit = if seg == elem(stop, 0), do: elem(stop, 1), else: size

      result =
        try do
          {:ok, _} = :file.position(fd, off)
          read_segment({fd, env}, {seg, off}, limit, stop, left, acc)
        after
          :file.close(fd)
        end

      case result do
        {:segment_end, left, acc} -> read(src, {seg + 1, 0}, stop, left, acc)
        result -> result
      end
    end
  end

  # CRC-checked records of this node's own WAL segment; they may hold atoms of an earlier boot, so :safe does not fit
  # sobelow_skip ["Misc.BinToTerm"]
  defp read_segment({fd, env} = src, {seg, off} = at, limit, stop, left, acc) do
    cond do
      at >= stop ->
        {:ok, Enum.reverse(acc), :eof}

      elem(left, 0) == 0 or elem(left, 1) <= 0 ->
        {:ok, Enum.reverse(acc), at}

      off >= limit ->
        {:segment_end, left, acc}

      true ->
        with {:ok, len, <<@format, term::binary>>} <- next_record(fd, limit - off),
             {:mine, true, _} <- {:mine, mine?(env, term), len},
             {env_id, events} <- :erlang.binary_to_term(term) do
          read_segment(src, {seg, off + len}, limit, stop, spend(left, len), [
            {at, env_id, events} | acc
          ])
        else
          {:mine, false, len} ->
            read_segment(src, {seg, off + len}, limit, stop, skip(left, len), acc)

          _ ->
            {:error, {:corrupt, at}}
        end
    end
  end

  # the env id leads the record's `{env_id, events}` term (131, a 2-tuple, a binary): read without decoding the rest
  defp mine?(nil, _term), do: true
  defp mine?(env, <<131, 104, 2, 109, n::32, e::binary-size(n), _::binary>>), do: e == env
  defp mine?(_env, _term), do: true

  defp spend({n, b}, len), do: skip({n - 1, b}, len)
  defp skip({n, :infinity}, _len), do: {n, :infinity}
  defp skip({n, b}, len), do: {n, b - len}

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
  # dir is KET_WAL_DIR (operator config)
  # sobelow_skip ["Traversal.FileModule"]
  def init(opts) do
    Process.flag(:trap_exit, true)
    opts = Keyword.merge(@defaults, Enum.reject(opts, fn {_, v} -> is_nil(v) end))
    dir = Keyword.fetch!(opts, :dir)
    ckpt_dir = Path.join(dir, "checkpoints")
    File.mkdir_p!(ckpt_dir)
    all = load_checkpoints(ckpt_dir)
    counted = counted(all, opts[:consumers])

    case recover(dir, counted) do
      {:ok, sizes} -> start(opts, dir, sizes, clamp(ckpt_dir, all, sizes), Map.keys(counted))
      {:error, reason} -> {:stop, reason}
    end
  end

  defp start(opts, dir, sizes, all, counted) do
    seg = sizes |> Map.keys() |> Enum.max()
    {:ok, fd} = open_segment(dir, seg)
    {:ok, _} = :file.position(fd, sizes[seg])
    ckpts = Map.take(all, counted)
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    :ets.insert(__MODULE__, [{:checkpoints, all}, {:pressure, :high}])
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
      # every stored checkpoint (`checkpoints/0`); `ckpts`: the ones truncation and pressure count
      all: all,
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
      sampling?: false,
      subs: %{},
      pressure: :high,
      budgeted: Map.new(Keyword.fetch!(opts, :budgeted))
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
    all = Map.put(st.all, consumer, pos)
    :ets.insert(__MODULE__, {:checkpoints, all})
    st = %{st | all: all, ckpts: Map.put(st.ckpts, consumer, pos)}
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

  # a slow or hung df must not stall commits: sample in another process, one sample at a time
  def handle_info(:check_disk, st) do
    Process.send_after(self(), :check_disk, @disk_check_ms)

    if st.sampling? do
      {:noreply, st}
    else
      %{dir: dir, disk_free: disk_free} = st
      log = self()

      spawn(fn ->
        free =
          try do
            disk_free.(dir)
          catch
            _, _ -> nil
          end

        send(log, {:disk_free, free})
      end)

      {:noreply, %{st | sampling?: true}}
    end
  end

  def handle_info({:disk_free, free}, st),
    do: {:noreply, refresh(%{st | free: free, sampling?: false})}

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

    # synced: a later rotation would otherwise leave the unacked bytes in a segment recovery treats as closed
    with {:ok, _} <- :file.position(st.fd, st.size),
         :ok <- :file.truncate(st.fd),
         :ok <- :file.datasync(st.fd) do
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

    # in every mode: a closed segment is whole on disk before the next one exists
    with :ok <- :file.datasync(st.fd),
         :ok <- :file.close(st.fd),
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

  defp truncate(st), do: truncate(st, holding(st))

  # only budgeted consumers past their cap: as with no checkpoint, nothing goes
  defp truncate(st, []), do: st

  # segment paths are built from integer segment numbers under the WAL dir
  # sobelow_skip ["Traversal.FileModule"]
  defp truncate(st, held) do
    oldest = Enum.min(held)

    # a checkpoint at a segment's end ({s, size}, the same place as {s + 1, 0}) has passed it
    gone =
      for {seg, size} <- st.sizes,
          {seg, size} <= oldest and seg != st.seg,
          File.rm(seg_path(st.dir, seg)) in [:ok, {:error, :enoent}],
          do: seg

    if gone != [], do: Ket.Wire.fsync_dir(st.dir)
    sizes = Map.drop(st.sizes, gone)
    freed = st.sizes |> Map.take(gone) |> Map.values() |> Enum.sum()
    st = %{st | sizes: sizes, total: st.total - freed, first: sizes |> Map.keys() |> Enum.min()}
    put_info(st)
    refresh(%{st | behind: behind(st)})
  end

  # the checkpoints truncation waits for: a budgeted consumer only while it is within its cap
  defp holding(st) do
    for {c, pos} <- st.ckpts, within_cap?(st, c, pos), do: pos
  end

  defp within_cap?(st, c, pos) do
    case st.budgeted do
      %{^c => cap} -> bytes_after(st.sizes, pos) |> under_cap?(c, cap)
      _ -> true
    end
  end

  defp under_cap?(bytes, _c, cap) when bytes <= cap, do: true

  defp under_cap?(bytes, c, cap) do
    Logger.warning(
      "ket wal: consumer #{c} is #{bytes} bytes behind, over its #{cap} byte budget: not waiting for it"
    )

    :telemetry.execute([:ket, :ingest, :wal, :budget_exceeded], %{bytes: bytes}, %{consumer: c})
    false
  end

  # budgeted consumers never count for pressure (03 §10.1): their lag cannot push ingest to 503
  defp behind(st) do
    case st.ckpts |> Map.drop(Map.keys(st.budgeted)) |> Map.values() do
      [] -> 0
      ckpts -> behind(st, Enum.min(ckpts))
    end
  end

  defp behind(st, {min_seg, min_off}) do
    Enum.reduce(st.sizes, 0, fn
      {seg, n}, acc when seg < min_seg -> acc + n
      {^min_seg, n}, acc -> acc + min(min_off, n)
      _, acc -> acc
    end)
  end

  # the mailbox bound is checked by pressure/0 itself
  defp refresh(st) do
    high? =
      st.total - st.behind >= st.max_bytes * @gate or
        (is_integer(st.free) and st.free < st.min_free)

    pressure = if high?, do: :high, else: :ok
    if pressure != st.pressure, do: :ets.insert(__MODULE__, {:pressure, pressure})
    half? = st.total - st.behind >= st.max_bytes * @half
    if half? != Map.get(st, :half), do: :ets.insert(__MODULE__, {:half, half?})
    st |> Map.put(:pressure, pressure) |> Map.put(:half, half?)
  end

  defp put_info(st),
    do:
      :ets.insert(__MODULE__, [{:info, {st.dir, st.first, {st.seg, st.size}}}, {:sizes, st.sizes}])

  ## recovery

  defp recover(dir, counted) do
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
      [] -> {:ok, %{0 => 0}}
      _ -> recover(dir, segs, counted)
    end
  end

  # segments below the slowest counted checkpoint are consumed (the next truncation deletes them): not scanned
  defp recover(dir, segs, counted) do
    last = List.last(segs)

    from =
      if counted == %{}, do: 0, else: min(counted |> Map.values() |> Enum.min() |> elem(0), last)

    sizes = Map.new(segs, &{&1, File.stat!(seg_path(dir, &1)).size})

    result =
      segs
      |> Enum.filter(&(&1 >= from))
      |> Enum.reduce_while({:ok, sizes, 0}, fn seg, {:ok, sizes, cut} ->
        case check_segment(seg_path(dir, seg), seg, sizes[seg], seg == last) do
          {:ok, valid} -> {:cont, {:ok, Map.put(sizes, seg, valid), cut + sizes[seg] - valid}}
          {:error, _} = error -> {:halt, error}
        end
      end)

    with {:ok, sizes, cut} <- result do
      :telemetry.execute(
        [:ket, :ingest, :wal, :recover],
        %{segments: length(segs), truncated_bytes: cut},
        %{segment: last}
      )

      {:ok, sizes}
    end
  end

  defp check_segment(path, seg, size, last?) do
    {:ok, fd} = :file.open(path, [:read, :raw, :binary, {:read_ahead, @read_ahead}])

    try do
      valid = scan_valid(fd, 0, size)
      tail = size - valid

      cond do
        tail == 0 ->
          {:ok, size}

        (last? and tail <= @max_torn) or not frame_after?(fd, valid, tail) ->
          cut(path, valid, size)
          {:ok, valid}

        true ->
          Logger.error(
            "ket wal: #{path} is corrupt at offset #{valid} and acknowledged records follow in the next " <>
              "#{tail} bytes; refusing to start. Copy the file aside, then truncate it at #{valid} to drop them."
          )

          :telemetry.execute([:ket, :ingest, :wal, :corrupt], %{bytes: tail}, %{
            segment: seg,
            offset: valid
          })

          {:error, {:wal_corrupt, seg, valid}}
      end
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

  # every payload starts with the format byte and the external term tag 131
  defp frame_after?(fd, off, len) do
    {:ok, bin} = :file.pread(fd, off, len)

    bin
    |> :binary.matches(<<@format, 131>>)
    |> Enum.any?(fn {p, _} ->
      p >= @header and valid_frame?(binary_part(bin, p - @header, byte_size(bin) - p + @header))
    end)
  end

  defp valid_frame?(<<len::32, crc::32, payload::binary-size(len), _::binary>>),
    do: Ket.Wire.crc32c(payload) == crc

  defp valid_frame?(_), do: false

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

  defp counted(all, nil), do: all

  defp counted(all, consumers) do
    for {c, _} <- all,
        c not in consumers,
        do: Logger.warning("ket wal: ignoring the checkpoint of unregistered consumer #{c}")

    Map.take(all, consumers)
  end

  # a checkpoint past what recovery kept (a cut, or `none` lost unsynced data) would skip or split new records
  defp clamp(ckpt_dir, all, sizes) do
    last = sizes |> Map.keys() |> Enum.max()
    head = {last, sizes[last]}

    Map.new(all, fn {c, {s, o} = pos} ->
      to =
        cond do
          pos > head -> head
          is_map_key(sizes, s) and o > sizes[s] -> {s, sizes[s]}
          true -> pos
        end

      if to != pos do
        Logger.warning(
          "ket wal: checkpoint of #{c} at #{inspect(pos)} is past the log, clamped to #{inspect(to)}"
        )

        :ok = write_checkpoint(ckpt_dir, c, to)
      end

      {c, to}
    end)
  end

  # the names are the .ckpt files this module wrote in its own WAL dir, one per consumer atom
  # sobelow_skip ["DOS.StringToAtom"]
  defp load_checkpoints(dir) do
    for name <- File.ls!(dir), Path.extname(name) == ".ckpt", into: %{} do
      {String.to_atom(Path.rootname(name)), read_checkpoint(Path.join(dir, name))}
    end
  end

  # an unreadable checkpoint (disk fault) replays from the start rather than letting truncation run ahead of it
  defp read_checkpoint(path) do
    case read_state(path) do
      {:ok, {seg, off} = pos} when is_integer(seg) and is_integer(off) ->
        pos

      _ ->
        Logger.warning("ket wal: unreadable checkpoint #{path}, counted as {0, 0}")
        {0, 0}
    end
  end

  # (path is a file of the WAL checkpoints dir; its term holds integers and strings, so it decodes without atoms or
  # funs)
  # sobelow_skip ["Traversal.FileModule"]
  defp read_state(path) do
    with {:ok, <<len::32, crc::32, payload::binary-size(len)>>} <- File.read(path),
         ^crc <- Ket.Wire.crc32c(payload) do
      {:ok, Plug.Crypto.non_executable_binary_to_term(payload, [:safe])}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end
end
