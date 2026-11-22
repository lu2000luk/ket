defmodule Ket.Ingest.Batcher do
  @moduledoc """
  One per ClickHouse table (02 §6.6, 01 §6.3). It replays committed WAL records from its checkpoint to the head
  `subscribe/1` answered, then follows `{:wal_committed, from, to}` (the post-ack handoff, 02 §6.1), encodes the
  rows routed to its table (`Ket.Ingest.Rows`) and flushes at `max_rows` / `max_bytes` / `flush_ms`
  (100k rows / 16 MiB / 1 s) with one `Ket.CH.insert_rowbinary/4`.

  The checkpoint is the WAL's resume point (`Ket.Ingest.WAL.Log.checkpoint/2`): the exclusive end of the last
  inserted record, read from again inclusively on restart, so no record is skipped or read twice. It moves only
  after the insert succeeded, so the WAL holds everything not yet in ClickHouse. One insert is in flight. A failed
  one is retried with the same rows and token, backing off 100 ms → 30 s, while at most one more batch is read
  ahead; the rest stays in the WAL, so memory is bounded however long ClickHouse is down. A failed checkpoint
  write is retried the same way (the re-insert is a deduplicated no-op).

  Before its first insert a batcher compares its columns with `DESCRIBE TABLE` (`Rows.verify/2`, 02 §6.6 risk);
  a mismatch stops it (and, past the restart limit, the edge role), an unreachable ClickHouse is retried. On a
  graceful stop it waits for the insert in flight and flushes its buffer (≤ 10 s, 02 §6.1).

  Re-inserts are idempotent: a batch carries `insert_deduplication_token = "<node>:<table>:<first>-<last>:<hash>"`
  (the first and last record's WAL positions as `segment:offset`, a hash of the rows) and every Ket table sets
  `non_replicated_deduplication_window`. Before an insert the batch's end is stored as the checkpoint
  `<consumer>_pending`; a batcher restarted after a crash between insert and checkpoint cuts its first batch
  at that end again, so the replay has the same rows and token and ClickHouse drops it, whatever the table's
  engine. The hash keeps a recreated WAL, whose positions start over, from having its new rows dropped as
  duplicates of old tokens.

  Bad data never blocks a table (02 §2.2: warnings, not failures):
  - an event that does not encode (an old or corrupt WAL record) is skipped;
  - a batch ClickHouse rejects for its data (a parse or type error, too many partitions; never a network, load
    or availability error) is bisected by row until each rejected row is alone, and that row is dropped. A
    single row is only dropped after the column check passed again, so a schema change cannot drain a table;
  - a corrupt WAL record in a sealed segment skips the rest of that segment (the open one is retried).
  Each drop is logged (table, WAL range, env, ClickHouse code; never row data), emitted as
  `[:ket, :ingest, :batcher, :dropped]` (`%{rows}`, `%{table, reason}`) and written to `ingest_warnings`
  (code `batch_rejected`, `encode_failed` or `wal_corrupt`).

  Health (`health/1`, for readiness): each batcher records in an ETS table (owned by `Ket.Ingest.Tables`) since
  when it has had work without completing an insert; one busy for longer than the threshold (default 120 s, past
  the 30 s backoff cap) is stuck: ClickHouse down, a schema mismatch, or a dead batcher.

  Emits `[:ket, :ingest, :batcher, :insert]` with `%{rows, bytes}` and `%{table, consumer, attempt, result,
  first, to}` after each insert (after the checkpoint on success).
  """
  use GenServer
  require Logger

  alias Ket.Ingest.Rows

  @chunk 100
  @backoff_min 100
  @backoff_max 30_000
  # 02 §6.1: batchers flush within 10 s on SIGTERM
  @drain_ms 10_000
  # ClickHouse codes for data it will never accept, whatever the retry (verified against 25.8 errorCodeToName):
  # CANNOT_PARSE_TEXT 6, CANNOT_PARSE_ESCAPE_SEQUENCE 25, CANNOT_PARSE_INPUT_ASSERTION_FAILED 27,
  # ATTEMPT_TO_READ_AFTER_EOF 32, CANNOT_READ_ALL_DATA 33, CANNOT_PARSE_DATE 38, CANNOT_PARSE_DATETIME 41,
  # TYPE_MISMATCH 53, ARGUMENT_OUT_OF_BOUND 69, CANNOT_CONVERT_TYPE 70, CANNOT_PARSE_NUMBER 72, INCORRECT_DATA 117,
  # TOO_LARGE_ARRAY_SIZE 128, TOO_LARGE_STRING_SIZE 131, TOO_DEEP_RECURSION 306, VALUE_IS_OUT_OF_RANGE 321,
  # CANNOT_INSERT_NULL 349, CANNOT_PARSE_UUID 376, DECIMAL_OVERFLOW 407, CANNOT_PARSE_BOOL 467,
  # TOO_MANY_PARTITIONS 565, CANNOT_PARSE_IPV6 676, UNKNOWN_ELEMENT_OF_ENUM 691
  @data_errors [6, 25, 27, 32, 33, 38, 41, 53, 69, 70, 72, 117, 128, 131, 306, 321, 349, 376] ++
                 [407, 467, 565, 676, 691]
  @warning_columns ~w(env_id ts code event count sample lib)
  @warning_types ["UUID", "DateTime64(3, 'UTC')", "LowCardinality(String)"] ++
                   ["LowCardinality(String)", "UInt32", "String", "LowCardinality(String)"]

  @type pos :: {non_neg_integer(), non_neg_integer()}

  @health :ket_ingest_batcher_health
  @stuck_ms 120_000

  @doc false
  def create_health, do: :ets.new(@health, [:set, :public, :named_table])

  @doc """
  `:ok`, or `{:stuck, tables}`: the batchers that have had work for more than `stuck_ms` (default 120 s) without
  completing an insert. `:ok` on a node without batchers.
  """
  @spec health(pos_integer()) :: :ok | {:stuck, [atom()]}
  def health(stuck_ms \\ @stuck_ms) do
    now = System.monotonic_time(:millisecond)

    case for({t, since} <- :ets.tab2list(@health), since != nil, now - since > stuck_ms, do: t) do
      [] -> :ok
      tables -> {:stuck, Enum.sort(tables)}
    end
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Options: `:table` (required, `t:Ket.Ingest.Rows.table/0`), `:consumer` (checkpoint name, default
  `:"ch_<table>"`), `:log` (WAL module, default `Ket.Ingest.WAL.Log`), `:conn` (default `Ket.CH.Write`),
  `:max_rows` (100_000), `:max_bytes` (16 MiB), `:flush_ms` (1000), `:name`, `:prepare` (`(env_id, entries ->
  entries)`, run on each WAL record's entries before they are encoded: the crash pipeline groups `crash_raw`
  records there, 06 §2.4; it must be deterministic for a replayed batch to dedupe, and a raise keeps the entries).
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  def child_spec(opts),
    do: %{
      id: {__MODULE__, Keyword.fetch!(opts, :table)},
      start: {__MODULE__, :start_link, [opts]},
      shutdown: @drain_ms + 5_000
    }

  @impl true
  # table is from the closed Rows.tables() list; one atom per table
  # sobelow_skip ["DOS.BinToAtom"]
  def init(opts) do
    # terminate/2 flushes on a graceful stop
    Process.flag(:trap_exit, true)
    table = Keyword.fetch!(opts, :table)
    log = Keyword.get(opts, :log, Ket.Ingest.WAL.Log)
    consumer = Keyword.get(opts, :consumer, :"ch_#{table}")
    pending = :"#{consumer}_pending"

    # subscribe before reading the checkpoint: [checkpoint, head) is replayed, then the notifications follow
    {:ok, head} = log.subscribe(self())
    ckpts = log.checkpoints()

    # a first start registers {0, 0} (the log starts reading at its oldest segment), so truncation waits for it
    cursor =
      case ckpts do
        %{^consumer => pos} -> pos
        _ -> if :ok == log.checkpoint(consumer, {0, 0}), do: {0, 0}, else: exit(:wal_unavailable)
      end

    pending_at = Map.get(ckpts, pending)

    {:ok,
     %{
       table: table,
       consumer: consumer,
       pending: pending,
       pending_at: pending_at,
       # the end of a batch that may have been inserted before a crash: the first batch is cut there again
       replay_to: if(pending_at != nil and pending_at > cursor, do: pending_at),
       log: log,
       conn: Keyword.get(opts, :conn, Ket.CH.Write),
       max_rows: Keyword.get(opts, :max_rows, 100_000),
       max_bytes: Keyword.get(opts, :max_bytes, 16 * 1024 * 1024),
       flush_ms: Keyword.get(opts, :flush_ms, 1000),
       prepare: Keyword.get(opts, :prepare),
       # exclusive: where the next read starts, the end of the last record taken into a batch
       cursor: cursor,
       # exclusive end of what is committed and readable
       head: head,
       verified?: false,
       # a WAL read failed: wait for :read_retry
       read_wait: false,
       buf: nil,
       inflight: nil,
       timer: nil,
       # monotonic ms since which there is work and no insert completed; nil when idle
       busy_since: nil
     }, {:continue, :read}}
  end

  @impl true
  def handle_continue(:read, s), do: {:noreply, step(s)}

  @impl true
  def handle_info({:wal_committed, _, to}, s) do
    {:noreply, step(%{s | head: drain(max(s.head, to))})}
  end

  def handle_info(:tick, s), do: {:noreply, step(%{s | timer: nil})}

  def handle_info(:retry, s), do: {:noreply, start(s)}
  def handle_info(:read_retry, s), do: {:noreply, step(%{s | read_wait: false})}

  def handle_info({ref, result}, %{inflight: %{task: %Task{ref: ref}} = f} = s) do
    Process.demonitor(ref, [:flush])

    case result do
      :ok ->
        done(s, f)

      {:error, :schema_mismatch} ->
        # 02 §6.6 risk: never insert into a table whose columns differ from Rows; the edge role stops
        Logger.error("batcher #{s.table}: ClickHouse columns differ from Ket.Ingest.Rows")
        {:stop, {:schema_mismatch, s.table}, %{s | inflight: nil}}

      {:error, reason} ->
        [{lo, hi} | _] = f.todo

        cond do
          not rejected?(reason) -> retry(s, f, reason)
          hi - lo > 1 -> {:noreply, bisect(s, f, reason)}
          true -> drop_row(s, f, reason)
        end
    end
  end

  # trap_exit: a finished insert task's link exit; a crashed one takes the batcher down as before
  def handle_info({:EXIT, _pid, :normal}, s), do: {:noreply, s}
  def handle_info({:EXIT, _pid, reason}, s), do: {:stop, reason, s}

  @impl true
  # graceful stop (02 §6.1): finish the insert in flight, then flush the buffer; the WAL keeps anything left
  def terminate(reason, s)
      when reason in [:normal, :shutdown] or (is_tuple(reason) and elem(reason, 0) == :shutdown) do
    with :ok <- drain_inflight(s), %{} = b <- s.buf do
      b = ordered(b)

      cond do
        b.rows == 0 -> settle(s, b, :ok)
        # without the pending mark a replay could cut these rows differently: leave them to the WAL
        mark_pending(s, b).pending_at != b.to -> :skip
        true -> settle(s, b, insert(s, b))
      end
    end
  end

  def terminate(_reason, _s), do: :ok

  defp drain_inflight(%{inflight: nil}), do: :ok
  # backing off: ClickHouse is failing, do not hold the shutdown
  defp drain_inflight(%{inflight: %{task: nil}}), do: :skip

  # only the last piece of a batch completes it
  defp drain_inflight(%{inflight: %{task: task, batch: b, todo: todo}} = s) do
    case Task.yield(task, @drain_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} when length(todo) == 1 -> settle(s, b, result)
      _ -> :skip
    end
  end

  defp settle(s, b, :ok), do: elem(advance(s, b.to), 0)
  defp settle(_s, _b, _error), do: :skip

  defp step(s), do: s |> maybe_flush() |> fill() |> schedule() |> track()

  defp track(s, progress? \\ false) do
    busy? = s.buf != nil or s.inflight != nil or s.cursor < s.head

    cond do
      busy? and (s.busy_since == nil or progress?) ->
        health_put(%{s | busy_since: System.monotonic_time(:millisecond)})

      not busy? and s.busy_since != nil ->
        health_put(%{s | busy_since: nil})

      true ->
        s
    end
  end

  defp health_put(s) do
    :ets.insert(@health, {s.table, s.busy_since})
    s
  rescue
    ArgumentError -> s
  end

  defp drain(head) do
    receive do
      {:wal_committed, _, to} -> drain(max(head, to))
    after
      0 -> head
    end
  end

  # -- insert results

  # one piece of the batch is in; the checkpoint moves once every piece is
  defp done(s, %{todo: [_, _ | _] = todo} = f),
    do: {:noreply, start(%{s | inflight: %{f | todo: tl(todo), attempt: 0, task: nil}})}

  defp done(s, f) do
    case advance(s, f.batch.to) do
      {:ok, s} ->
        emit(s, f, :ok)
        # an insert completed: progress, if there is still work
        s = %{s | inflight: nil, verified?: true} |> step() |> track(true)
        if s.buf == nil and s.inflight == nil, do: {:noreply, s, :hibernate}, else: {:noreply, s}

      {_error, s} ->
        # the rows are in; re-inserting the whole batch with its tokens is a no-op, then the checkpoint again
        retry(s, %{f | todo: [{0, f.batch.rows}]}, :checkpoint_failed)
    end
  end

  defp retry(s, f, reason) do
    emit(s, f, :error)

    Logger.warning(
      "batcher #{s.table}: insert failed (#{describe(reason)}), retry #{f.attempt + 1}"
    )

    Process.send_after(self(), :retry, min(@backoff_min * 2 ** f.attempt, @backoff_max))
    {:noreply, %{s | inflight: %{f | task: nil, attempt: f.attempt + 1}}}
  end

  # ClickHouse rejected these rows for their data: halve until the bad row is alone, then drop it
  defp bisect(s, %{todo: [{lo, hi} | rest], batch: b} = f, reason) do
    emit(s, f, :error)
    mid = div(lo + hi, 2)

    Logger.warning(
      "batcher #{s.table}: ClickHouse rejected rows #{lo}..#{hi - 1} of WAL #{pos(b.first)}-#{pos(b.to)} " <>
        "(#{describe(reason)}), bisecting"
    )

    start(%{s | inflight: %{f | todo: [{lo, mid}, {mid, hi} | rest], attempt: 0, task: nil}})
  end

  # a lone rejected row is dropped only once the column check passes again, so a schema change cannot drain a table
  defp drop_row(s, %{todo: [{i, _} | _], batch: b} = f, reason) do
    emit(s, f, :error)

    case verify(false, s.conn, s.table) do
      :ok ->
        env = b.data |> Enum.at(i) |> env_of()

        Logger.error(
          "batcher #{s.table}: dropped row #{i} of WAL #{pos(b.first)}-#{pos(b.to)}, env #{env_label(env)}: " <>
            "ClickHouse rejects it (#{describe(reason)})"
        )

        dropped(s, :rejected, env, "batch_rejected", 1)
        done(s, f)

      {:error, :schema_mismatch} ->
        Logger.error("batcher #{s.table}: ClickHouse columns differ from Ket.Ingest.Rows")
        {:stop, {:schema_mismatch, s.table}, %{s | inflight: nil}}

      {:error, e} ->
        retry(s, f, e)
    end
  end

  defp rejected?(%Ch.Error{code: 252, message: m}), do: m =~ "partitions"
  defp rejected?(%Ch.Error{code: code}), do: code in @data_errors
  defp rejected?(_), do: false

  # -- reading [cursor, stop): stop once a full batch waits behind the one in flight; the WAL keeps the rest

  defp fill(s), do: fill(s, s.head)

  defp fill(s, stop) do
    if blocked?(s) or s.read_wait or s.cursor >= stop, do: s, else: read(s, s.cursor, stop)
  end

  defp read(s, cursor, stop) do
    head_seg = elem(s.head, 0)

    case s.log.read_range(cursor, stop, @chunk) do
      {:ok, recs, next} ->
        take_read(s, recs, next, stop)

      # the records before a corrupt one are read first
      {:error, {:corrupt, at}} when at > cursor ->
        s = fill(s, at)
        if s.cursor == at, do: fill(s, stop), else: s

      {:error, {:corrupt, {seg, _} = at}} when seg < head_seg ->
        Logger.error(
          "batcher #{s.table}: corrupt WAL record at #{pos(at)}, skipping to segment #{seg + 1}"
        )

        dropped(s, :wal_corrupt, <<0::128>>, "wal_corrupt", 1)
        skip = {seg + 1, 0}
        fill(%{s | buf: add(s.buf, at, skip, []), cursor: skip}, stop)

      # the open segment, or the log is away: read again later
      {:error, reason} ->
        Logger.warning("batcher #{s.table}: WAL read failed (#{inspect(reason)}), retrying")
        Process.send_after(self(), :read_retry, @backoff_max)
        %{s | read_wait: true}
    end
  end

  defp take_read(s, recs, next, stop) do
    # a record ends where the next one starts; the last one at `next`, or at `stop` once the range is read
    last = if next == :eof, do: stop, else: next
    ends = Enum.map(Enum.drop(recs, 1), &elem(&1, 0)) ++ [last]

    case take(Enum.zip(recs, ends), s) do
      {:blocked, s} -> s
      {:ok, s} when next == :eof -> %{s | cursor: stop}
      {:ok, s} -> fill(%{s | cursor: next}, stop)
    end
  end

  defp take([], s), do: {:ok, s}

  defp take([{{pos, env_id, events}, to} | rest], s) do
    s = if replay_cut?(s, pos), do: replay_cut(s), else: s
    s = %{s | buf: add(s.buf, pos, to, encode(s, pos, env_id, events)), cursor: to}
    s = if replay_cut?(s, s.buf.to), do: replay_cut(s), else: cut(s)
    if blocked?(s), do: {:blocked, s}, else: take(rest, s)
  end

  # the replayed batch ends where the pending mark says: right after the record whose end is the mark, or before
  # the record that starts at or past it (a segment's end and the next segment's start are the same place)
  defp replay_cut?(%{replay_to: r, buf: b}, at), do: r != nil and b != nil and at >= r

  defp replay_cut(s) do
    s = %{s | replay_to: nil}
    if s.inflight == nil, do: flush(s), else: s
  end

  defp cut(s), do: if(full?(s), do: maybe_flush(s), else: s)

  defp encode(%{prepare: nil} = s, pos, env_id, events), do: encode_rows(s, pos, env_id, events)

  defp encode(s, pos, env_id, events) do
    prepared =
      try do
        s.prepare.(env_id, events)
      rescue
        e ->
          Logger.error(
            "batcher #{s.table}: prepare failed for WAL record #{pos(pos)}: #{Exception.message(e)}"
          )

          events
      end

    encode_rows(s, pos, env_id, prepared)
  end

  # a WAL record is permanent: an event that cannot be encoded is skipped, never retried
  defp encode_rows(s, pos, env_id, events) do
    Rows.encode_each(s.table, env_id, events)
  rescue
    _ ->
      each =
        Enum.map(events, fn ev ->
          try do
            {:ok, Rows.encode_each(s.table, env_id, [ev])}
          rescue
            _ -> :error
          end
        end)

      bad = Enum.count(each, &(&1 == :error))
      rows = for {:ok, r} <- each, row <- r, do: row

      Logger.error(
        "batcher #{s.table}: skipped #{bad} event(s) that do not encode in WAL record #{pos(pos)}, env #{env_id}"
      )

      env =
        case Ket.ID.decode(env_id, "env") do
          {:ok, bin} -> bin
          _ -> <<0::128>>
        end

      dropped(s, :encode, env, "encode_failed", bad)
      rows
  end

  # `first` is the first record's position, `to` the exclusive end of the last: the checkpoint after the insert
  defp add(nil, pos, to, rows),
    do: %{
      rows: length(rows),
      bytes: bytes(rows),
      data: Enum.reverse(rows),
      first: pos,
      last: pos,
      to: to,
      since: now()
    }

  defp add(b, pos, to, rows),
    do: %{
      b
      | rows: b.rows + length(rows),
        bytes: b.bytes + bytes(rows),
        data: Enum.reverse(rows, b.data),
        last: pos,
        to: to
    }

  defp bytes(rows), do: Enum.reduce(rows, 0, &(byte_size(&1) + &2))

  defp ordered(b), do: %{b | data: Enum.reverse(b.data)}

  defp full?(%{buf: nil}), do: false
  defp full?(%{buf: b} = s), do: b.rows >= s.max_rows or b.bytes >= s.max_bytes

  defp blocked?(s), do: s.inflight != nil and full?(s)

  # -- flushing

  defp maybe_flush(%{inflight: nil, buf: b} = s) when b != nil do
    if full?(s) or now() - b.since >= s.flush_ms, do: flush(s), else: s
  end

  defp maybe_flush(s), do: s

  # a range with no rows for this table only moves the checkpoint (still after every earlier insert); a failed
  # write keeps the buffer for the next tick
  defp flush(%{buf: b} = s) do
    if b.rows == 0 do
      case advance(s, b.to) do
        {:ok, s} -> %{s | buf: nil}
        {_error, s} -> s
      end
    else
      ordered = ordered(b)

      case mark_pending(s, ordered) do
        %{pending_at: to} = s when to == b.to ->
          start(%{
            s
            | buf: nil,
              inflight: %{batch: ordered, attempt: 0, task: nil, todo: [{0, b.rows}]}
          })

        # no insert without the mark (a replay could cut differently and duplicate); try again later
        s ->
          Logger.warning("batcher #{s.table}: WAL checkpoint write failed, flush delayed")
          %{s | timer: s.timer || Process.send_after(self(), :tick, 1_000)}
      end
    end
  end

  defp mark_pending(s, b) do
    case s.log.checkpoint(s.pending, b.to) do
      :ok -> %{s | pending_at: b.to}
      _ -> s
    end
  end

  # the pending mark never trails the checkpoint, so it never holds back WAL truncation
  defp advance(s, to) do
    s = if s.pending_at != nil and s.pending_at < to, do: mark_pending(s, %{to: to}), else: s

    case s.log.checkpoint(s.consumer, to) do
      :ok -> {:ok, s}
      error -> {error, s}
    end
  end

  defp start(%{inflight: f} = s),
    do: %{s | inflight: %{f | task: Task.async(insert_fun(s, f.batch, hd(f.todo)))}}

  defp insert(s, b), do: insert_fun(s, b, {0, b.rows}).()

  # the closure takes only what the insert needs, not the batcher state
  defp insert_fun(%{table: table, conn: conn, verified?: verified?}, b, {lo, hi}) do
    # record start positions, unlike `to` (a segment's end or the next one's start), read back the same
    range = "#{node()}:#{table}:#{pos(b.first)}-#{pos(b.last)}"

    {range, data} =
      if {lo, hi} == {0, b.rows},
        do: {range, b.data},
        else: {"#{range}:#{lo}-#{hi}", Enum.slice(b.data, lo, hi - lo)}

    fn ->
      with :ok <- verify(verified?, conn, table),
           do: insert_rows(conn, table, range, data)
    end
  end

  defp insert_rows(conn, table, range, data) do
    hash = :crypto.hash(:sha256, data) |> binary_part(0, 8) |> Base.encode16(case: :lower)

    Ket.CH.insert_rowbinary(Atom.to_string(table), Rows.columns(table), data,
      conn: conn,
      settings: Rows.settings(table) ++ [insert_deduplication_token: range <> ":" <> hash]
    )
  end

  # the boot check (02 §6.6), before this batcher's first insert; an unreachable ClickHouse is retried
  defp verify(true, _conn, _table), do: :ok

  defp verify(false, conn, table) do
    case Rows.verify(conn, table) do
      :ok -> :ok
      {:error, {_expected, _actual}} -> {:error, :schema_mismatch}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  # the age timer runs only while nothing is in flight; a finished insert re-runs `step/1`
  defp schedule(%{buf: %{since: since}, inflight: nil, timer: nil} = s),
    do: %{s | timer: Process.send_after(self(), :tick, max(since + s.flush_ms - now(), 0))}

  defp schedule(s), do: s

  defp emit(s, f, result) do
    :telemetry.execute(
      [:ket, :ingest, :batcher, :insert],
      %{rows: f.batch.rows, bytes: f.batch.bytes},
      %{
        table: s.table,
        consumer: s.consumer,
        attempt: f.attempt,
        result: result,
        first: f.batch.first,
        to: f.batch.to
      }
    )
  end

  # counter, plus an `ingest_warnings` row (best effort: ClickHouse may be the reason)
  defp dropped(s, reason, env, code, n) do
    :telemetry.execute([:ket, :ingest, :batcher, :dropped], %{rows: n}, %{
      table: s.table,
      reason: reason
    })

    row = [env, DateTime.utc_now(), code, Atom.to_string(s.table), n, "", ""]
    data = Ch.RowBinary.encode_rows([row], @warning_types)
    conn = s.conn

    Task.start(fn ->
      Ket.CH.insert_rowbinary("ingest_warnings", @warning_columns, data, conn: conn)
    end)

    :ok
  end

  # every table's first column is env_id; RowBinary writes a UUID as two little-endian halves
  defp env_of(<<hi::64-little, lo::64-little, _::binary>>), do: <<hi::64, lo::64>>

  defp env_label(<<0::128>>), do: "unknown"
  defp env_label(bin), do: Ket.ID.encode("env", bin)

  # error text can quote row data: log the code or the error kind only
  defp describe(%Ch.Error{code: code}), do: "ClickHouse code #{code}"
  defp describe(%{__exception__: true} = e), do: inspect(e.__struct__)
  defp describe({:exit, _}), do: "pool unavailable"
  defp describe(:checkpoint_failed), do: "checkpoint write failed"
  defp describe(_), do: "unknown"

  defp pos({seg, off}), do: "#{seg}:#{off}"

  defp now, do: System.monotonic_time(:millisecond)
end
