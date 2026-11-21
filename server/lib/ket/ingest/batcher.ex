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
  ahead; the rest stays in the WAL, so memory is bounded however long ClickHouse is down.

  Before its first insert a batcher compares its columns with `DESCRIBE TABLE` (`Rows.verify/2`, 02 §6.6 risk);
  a mismatch stops it (and, past the restart limit, the edge role), an unreachable ClickHouse is retried. On a
  graceful stop it waits for the insert in flight and flushes its buffer (≤ 10 s, 02 §6.1).

  Re-inserts are idempotent: a batch carries `insert_deduplication_token = "<node>:<table>:<first>-<to>:<hash>"`
  (WAL positions as `segment:offset`, a hash of the rows), so a range read again from the same checkpoint after a
  crash between insert and checkpoint is dropped by ClickHouse, and `events` (ReplacingMergeTree keyed by the event
  uuid) collapses ranges that were cut differently. The hash keeps a recreated WAL, whose positions start over,
  from having its new rows dropped as duplicates of old tokens.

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

  @type pos :: {non_neg_integer(), non_neg_integer()}

  @doc """
  Options: `:table` (required, `t:Ket.Ingest.Rows.table/0`), `:consumer` (checkpoint name, default
  `:"ch_<table>"`), `:log` (WAL module, default `Ket.Ingest.WAL.Log`), `:conn` (default `Ket.CH.Write`),
  `:max_rows` (100_000), `:max_bytes` (16 MiB), `:flush_ms` (1000), `:name`.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  def child_spec(opts),
    do: %{
      id: {__MODULE__, Keyword.fetch!(opts, :table)},
      start: {__MODULE__, :start_link, [opts]},
      shutdown: @drain_ms + 5_000
    }

  @impl true
  def init(opts) do
    # terminate/2 flushes on a graceful stop
    Process.flag(:trap_exit, true)
    table = Keyword.fetch!(opts, :table)
    log = Keyword.get(opts, :log, Ket.Ingest.WAL.Log)
    consumer = Keyword.get(opts, :consumer, :"ch_#{table}")

    # subscribe before reading the checkpoint: [checkpoint, head) is replayed, then the notifications follow
    {:ok, head} = log.subscribe(self())

    # a first start registers {0, 0} (the log starts reading at its oldest segment), so truncation waits for it
    cursor =
      case log.checkpoints() do
        %{^consumer => pos} -> pos
        _ -> if :ok == log.checkpoint(consumer, {0, 0}), do: {0, 0}, else: exit(:wal_unavailable)
      end

    {:ok,
     %{
       table: table,
       consumer: consumer,
       log: log,
       conn: Keyword.get(opts, :conn, Ket.CH.Write),
       max_rows: Keyword.get(opts, :max_rows, 100_000),
       max_bytes: Keyword.get(opts, :max_bytes, 16 * 1024 * 1024),
       flush_ms: Keyword.get(opts, :flush_ms, 1000),
       # exclusive: where the next read starts, the end of the last record taken into a batch
       cursor: cursor,
       # exclusive end of what is committed and readable
       head: head,
       verified?: false,
       buf: nil,
       inflight: nil,
       timer: nil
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

  def handle_info({ref, result}, %{inflight: %{task: %Task{ref: ref}} = f} = s) do
    Process.demonitor(ref, [:flush])

    case result do
      :ok ->
        :ok = s.log.checkpoint(s.consumer, f.batch.to)
        emit(s, f, :ok)
        s = step(%{s | inflight: nil, verified?: true})
        if s.buf == nil and s.inflight == nil, do: {:noreply, s, :hibernate}, else: {:noreply, s}

      {:error, :schema_mismatch} ->
        # 02 §6.6 risk: never insert into a table whose columns differ from Rows; the edge role stops
        Logger.error("batcher #{s.table}: ClickHouse columns differ from Ket.Ingest.Rows")
        {:stop, {:schema_mismatch, s.table}, %{s | inflight: nil}}

      {:error, reason} ->
        emit(s, f, :error)

        Logger.warning(
          "batcher #{s.table}: insert failed (#{describe(reason)}), retry #{f.attempt + 1}"
        )

        Process.send_after(self(), :retry, min(@backoff_min * 2 ** f.attempt, @backoff_max))
        {:noreply, %{s | inflight: %{f | task: nil, attempt: f.attempt + 1}}}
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
      settle(s, b, if(b.rows == 0, do: :ok, else: insert(s, b)))
    end
  end

  def terminate(_reason, _s), do: :ok

  defp drain_inflight(%{inflight: nil}), do: :ok
  # backing off: ClickHouse is failing, do not hold the shutdown
  defp drain_inflight(%{inflight: %{task: nil}}), do: :skip

  defp drain_inflight(%{inflight: %{task: task, batch: b}} = s) do
    case Task.yield(task, @drain_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> settle(s, b, result)
      _ -> :skip
    end
  end

  defp settle(s, b, :ok), do: s.log.checkpoint(s.consumer, b.to)
  defp settle(_s, _b, _error), do: :skip

  defp step(s), do: s |> maybe_flush() |> fill() |> schedule()

  defp drain(head) do
    receive do
      {:wal_committed, _, to} -> drain(max(head, to))
    after
      0 -> head
    end
  end

  # -- reading [cursor, head): stop once a full batch waits behind the one in flight; the WAL keeps the rest

  defp fill(s) do
    if blocked?(s) or s.cursor >= s.head do
      s
    else
      {:ok, recs, next} = s.log.read_range(s.cursor, s.head, @chunk)

      # a record ends where the next one starts; the last one at `next`, or at `head` once the range is read
      stop = if next == :eof, do: s.head, else: next
      ends = Enum.map(Enum.drop(recs, 1), &elem(&1, 0)) ++ [stop]

      case take(Enum.zip(recs, ends), s) do
        {:blocked, s} -> s
        {:ok, s} when next == :eof -> %{s | cursor: s.head}
        {:ok, s} -> fill(%{s | cursor: next})
      end
    end
  end

  defp take([], s), do: {:ok, s}

  defp take([{{pos, env_id, events}, to} | rest], s) do
    {n, bin} = Rows.encode(s.table, env_id, events)
    s = %{s | buf: add(s.buf, pos, to, n, bin), cursor: to}
    s = if full?(s), do: maybe_flush(s), else: s
    if blocked?(s), do: {:blocked, s}, else: take(rest, s)
  end

  # `first` is the first record's position, `to` the exclusive end of the last: the checkpoint after the insert
  defp add(nil, pos, to, n, bin),
    do: %{
      rows: n,
      bytes: byte_size(bin),
      data: data([], n, bin),
      first: pos,
      to: to,
      since: now()
    }

  defp add(b, _pos, to, n, bin),
    do: %{
      b
      | rows: b.rows + n,
        bytes: b.bytes + byte_size(bin),
        data: data(b.data, n, bin),
        to: to
    }

  defp data(acc, 0, _), do: acc
  defp data(acc, _, bin), do: [bin | acc]

  defp full?(%{buf: nil}), do: false
  defp full?(%{buf: b} = s), do: b.rows >= s.max_rows or b.bytes >= s.max_bytes

  defp blocked?(s), do: s.inflight != nil and full?(s)

  # -- flushing

  defp maybe_flush(%{inflight: nil, buf: b} = s) when b != nil do
    if full?(s) or now() - b.since >= s.flush_ms, do: flush(s), else: s
  end

  defp maybe_flush(s), do: s

  # a range with no rows for this table only moves the checkpoint (still after every earlier insert)
  defp flush(%{buf: b} = s) do
    if b.rows == 0 do
      :ok = s.log.checkpoint(s.consumer, b.to)
      %{s | buf: nil}
    else
      start(%{s | buf: nil, inflight: %{batch: b, attempt: 0, task: nil}})
    end
  end

  defp start(%{inflight: f} = s),
    do: %{s | inflight: %{f | task: Task.async(insert_fun(s, f.batch))}}

  defp insert(s, b), do: insert_fun(s, b).()

  # the closure takes only what the insert needs, not the batcher state
  defp insert_fun(%{table: table, conn: conn, verified?: verified?}, b) do
    range = "#{node()}:#{table}:#{pos(b.first)}-#{pos(b.to)}"

    fn ->
      with :ok <- verify(verified?, conn, table),
           do: insert_rows(conn, table, range, Enum.reverse(b.data))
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

  # error text can quote row data: log the code or the error kind only
  defp describe(%Ch.Error{code: code}), do: "ClickHouse code #{code}"
  defp describe(%{__exception__: true} = e), do: inspect(e.__struct__)
  defp describe({:exit, _}), do: "pool unavailable"
  defp describe(_), do: "unknown"

  defp pos({seg, off}), do: "#{seg}:#{off}"

  defp now, do: System.monotonic_time(:millisecond)
end
