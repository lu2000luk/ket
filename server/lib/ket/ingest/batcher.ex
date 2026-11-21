defmodule Ket.Ingest.Batcher do
  @moduledoc """
  One per ClickHouse table (02 §6.6, 01 §6.3). It reads committed WAL records from its checkpoint (woken by
  `{:wal_committed, from, to}`), encodes the rows routed to its table (`Ket.Ingest.Rows`) and flushes at
  `max_rows` / `max_bytes` / `flush_ms` (100k rows / 16 MiB / 1 s) with one `Ket.CH.insert_rowbinary/4`.

  The checkpoint moves only after the insert succeeded, so the WAL holds everything not yet in ClickHouse.
  One insert is in flight. A failed one is retried with the same rows and token, backing off 100 ms → 30 s,
  while at most one more batch is read ahead; the rest stays in the WAL, so memory is bounded however long
  ClickHouse is down.

  Re-inserts are idempotent: a batch carries `insert_deduplication_token = "<node>:<table>:<first>-<last>:<hash>"`
  (WAL positions as `segment:offset`, a hash of the rows), so a range read again from the same checkpoint after a
  crash between insert and checkpoint is dropped by ClickHouse, and `events` (ReplacingMergeTree keyed by the event
  uuid) collapses ranges that were cut differently. The hash keeps a recreated WAL, whose positions start over,
  from having its new rows dropped as duplicates of old tokens.

  Emits `[:ket, :ingest, :batcher, :insert]` with `%{rows, bytes}` and `%{table, consumer, attempt, result,
  first, last}` after each insert (after the checkpoint on success).
  """
  use GenServer
  require Logger

  alias Ket.Ingest.Rows

  @chunk 100
  @backoff_min 100
  @backoff_max 30_000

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
      start: {__MODULE__, :start_link, [opts]}
    }

  @impl true
  def init(opts) do
    table = Keyword.fetch!(opts, :table)
    log = Keyword.get(opts, :log, Ket.Ingest.WAL.Log)
    consumer = Keyword.get(opts, :consumer, :"ch_#{table}")
    log.subscribe(self())
    cp = Map.get(log.checkpoints(), consumer, :start)

    {:ok,
     %{
       table: table,
       consumer: consumer,
       log: log,
       conn: Keyword.get(opts, :conn, Ket.CH.Write),
       max_rows: Keyword.get(opts, :max_rows, 100_000),
       max_bytes: Keyword.get(opts, :max_bytes, 16 * 1024 * 1024),
       flush_ms: Keyword.get(opts, :flush_ms, 1000),
       # last record taken into a batch; records at or before it are skipped on read
       cursor: cp,
       read_from: cp,
       buf: nil,
       inflight: nil,
       timer: nil
     }, {:continue, :read}}
  end

  @impl true
  def handle_continue(:read, s), do: {:noreply, step(s)}

  @impl true
  def handle_info({:wal_committed, _, _}, s) do
    drain()
    {:noreply, step(s)}
  end

  def handle_info(:tick, s), do: {:noreply, step(%{s | timer: nil})}

  def handle_info(:retry, s), do: {:noreply, start(s)}

  def handle_info({ref, result}, %{inflight: %{task: %Task{ref: ref}} = f} = s) do
    Process.demonitor(ref, [:flush])

    case result do
      :ok ->
        s.log.checkpoint(s.consumer, f.batch.last)
        emit(s, f, :ok)
        s = step(%{s | inflight: nil})
        if s.buf == nil and s.inflight == nil, do: {:noreply, s, :hibernate}, else: {:noreply, s}

      {:error, reason} ->
        emit(s, f, :error)

        Logger.warning(
          "batcher #{s.table}: insert failed (#{describe(reason)}), retry #{f.attempt + 1}"
        )

        Process.send_after(self(), :retry, min(@backoff_min * 2 ** f.attempt, @backoff_max))
        {:noreply, %{s | inflight: %{f | task: nil, attempt: f.attempt + 1}}}
    end
  end

  defp step(s), do: s |> maybe_flush() |> fill() |> schedule()

  defp drain do
    receive do
      {:wal_committed, _, _} -> drain()
    after
      0 -> :ok
    end
  end

  # -- reading: stop once a full batch waits behind the one in flight; the WAL keeps the rest

  defp fill(s) do
    if blocked?(s) do
      s
    else
      {:ok, recs, next} = s.log.read_range(s.read_from, :end, @chunk)

      case take(recs, s) do
        {:blocked, s} -> %{s | read_from: s.cursor}
        {:ok, s} when recs == [] or next == :eof -> %{s | read_from: s.cursor}
        {:ok, s} -> fill(%{s | read_from: next})
      end
    end
  end

  defp take([], s), do: {:ok, s}

  defp take([{pos, env_id, events} | rest], s) do
    if after?(pos, s.cursor) do
      {n, bin} = Rows.encode(s.table, env_id, events)
      s = %{s | buf: add(s.buf, pos, n, bin), cursor: pos}
      s = if full?(s), do: maybe_flush(s), else: s
      if blocked?(s), do: {:blocked, s}, else: take(rest, s)
    else
      take(rest, s)
    end
  end

  defp after?(_pos, :start), do: true
  defp after?(pos, cursor), do: pos > cursor

  defp add(nil, pos, n, bin),
    do: %{
      rows: n,
      bytes: byte_size(bin),
      data: data([], n, bin),
      first: pos,
      last: pos,
      since: now()
    }

  defp add(b, pos, n, bin),
    do: %{
      b
      | rows: b.rows + n,
        bytes: b.bytes + byte_size(bin),
        data: data(b.data, n, bin),
        last: pos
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
      s.log.checkpoint(s.consumer, b.last)
      %{s | buf: nil}
    else
      start(%{s | buf: nil, inflight: %{batch: b, attempt: 0, task: nil}})
    end
  end

  defp start(%{inflight: f} = s) do
    %{table: table, conn: conn} = s
    b = f.batch
    range = "#{node()}:#{table}:#{pos(b.first)}-#{pos(b.last)}"

    task =
      Task.async(fn ->
        data = Enum.reverse(b.data)
        hash = :crypto.hash(:sha256, data) |> binary_part(0, 8) |> Base.encode16(case: :lower)
        token = range <> ":" <> hash

        Ket.CH.insert_rowbinary(
          Atom.to_string(table),
          Rows.columns(table),
          data,
          conn: conn,
          settings: Rows.settings(table) ++ [insert_deduplication_token: token]
        )
      end)

    %{s | inflight: %{f | task: task}}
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
        last: f.batch.last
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
