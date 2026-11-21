defmodule Ket.IngestWALLogFake do
  @moduledoc """
  In-memory stand-in for `Ket.Ingest.WAL.Log` (`read_range/3`, `checkpoint/2`, `checkpoints/0`, `subscribe/1`)
  with its semantics: `read_range/3` is half-open (`from <= pos < to`, `next` the exclusive end of the last
  record returned when `max` cut it short), a checkpoint is the exclusive resume point, `subscribe/1` answers
  the committed head and each append sends `{:wal_committed, pos, end}`.

  One instance at a time (`start_supervised!({Ket.IngestWALLogFake, self()})`): the owner gets
  `{:checkpoint, consumer, pos}` for every stored checkpoint. Every record is 100 bytes and a segment holds 4, so
  batches cross segments and a segment's end `{s, 400}` is the same place as `{s + 1, 0}`.
  """
  # test-only code: unchecked boundary
  use Boundary, check: [in: false, out: false]
  use Agent

  @per_segment 4
  @size 100

  def start_link(owner),
    do:
      Agent.start_link(
        fn -> %{owner: owner, recs: [], n: 0, cps: %{}, subs: [], crash: {0, nil, false}} end,
        name: __MODULE__
      )

  @doc "Appends one record and notifies subscribers; returns its position."
  def append(env_id, events) do
    {pos, subs} =
      Agent.get_and_update(__MODULE__, fn s ->
        pos = {div(s.n, @per_segment), rem(s.n, @per_segment) * @size}
        {{pos, s.subs}, %{s | recs: s.recs ++ [{pos, env_id, events}], n: s.n + 1}}
      end)

    for pid <- subs, do: send(pid, {:wal_committed, pos, end_of(pos)})
    pos
  end

  @doc "The exclusive end of the record at `pos`."
  def end_of({seg, off}), do: {seg, off + @size}

  @doc "The committed head: the exclusive end of the last record."
  def head, do: Agent.get(__MODULE__, &head/1)

  defp head(%{recs: []}), do: {0, 0}
  defp head(%{recs: recs}), do: recs |> List.last() |> elem(0) |> end_of()

  def read_range(from, to, max) do
    recs = Agent.get(__MODULE__, & &1.recs)
    rest = Enum.drop_while(recs, fn {p, _, _} -> from != :start and p < from end)
    rest = Enum.take_while(rest, fn {p, _, _} -> to == :end or p < to end)

    case Enum.split(rest, max) do
      {page, [_ | _]} -> {:ok, page, page |> List.last() |> elem(0) |> end_of()}
      {page, []} -> {:ok, page, :eof}
    end
  end

  def checkpoint(consumer, pos) do
    owner =
      Agent.get_and_update(__MODULE__, fn
        %{crash: {n, c, hold}} = s when n > 0 and (c == nil or c == consumer) ->
          {{:crash, hold && s.owner}, %{s | crash: {n - 1, c, hold}}}

        s ->
          {s.owner, %{s | cps: Map.put(s.cps, consumer, pos)}}
      end)

    case owner do
      {:crash, hold} ->
        # held: the owner appends more records while the caller waits for :go, then it dies
        if hold do
          send(hold, {:crashing, self()})

          receive do
            :go -> :ok
          end
        end

        raise "simulated crash between insert and checkpoint"

      owner ->
        send(owner, {:checkpoint, consumer, pos})
        :ok
    end
  end

  def checkpoints, do: Agent.get(__MODULE__, & &1.cps)

  def subscribe(pid),
    do: Agent.get_and_update(__MODULE__, &{{:ok, head(&1)}, %{&1 | subs: [pid | &1.subs]}})

  @doc """
  Makes the next `n` checkpoint calls (of `consumer`, or any) raise (the caller crashes after its insert). With
  `hold`, the caller first sends the owner `{:crashing, pid}` and waits for `:go`.
  """
  def crash_checkpoints(n, consumer \\ nil, hold \\ false),
    do: Agent.update(__MODULE__, &%{&1 | crash: {n, consumer, hold}})
end
