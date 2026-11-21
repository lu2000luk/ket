defmodule Ket.IngestWALLogFake do
  @moduledoc """
  In-memory stand-in for `Ket.Ingest.WAL.Log` (`read_range/3`, `checkpoint/2`, `checkpoints/0`, `subscribe/1`).
  One instance at a time (`start_supervised!({Ket.IngestWALLogFake, self()})`): the owner gets
  `{:checkpoint, consumer, pos}` for every stored checkpoint. `read_range/3` is inclusive of `from`; records roll
  over to a new segment every 4, so batches cross segments.
  """
  # test-only code: unchecked boundary
  use Boundary, check: [in: false, out: false]
  use Agent

  @per_segment 4

  def start_link(owner),
    do:
      Agent.start_link(
        fn -> %{owner: owner, recs: [], n: 0, cps: %{}, subs: [], crash: 0} end,
        name: __MODULE__
      )

  @doc "Appends one record and notifies subscribers; returns its position."
  def append(env_id, events) do
    {pos, subs} =
      Agent.get_and_update(__MODULE__, fn s ->
        pos = {div(s.n, @per_segment), rem(s.n, @per_segment) * 100}
        {{pos, s.subs}, %{s | recs: s.recs ++ [{pos, env_id, events}], n: s.n + 1}}
      end)

    for pid <- subs, do: send(pid, {:wal_committed, pos, pos})
    pos
  end

  def read_range(from, to, max) do
    recs = Agent.get(__MODULE__, & &1.recs)
    rest = Enum.drop_while(recs, fn {p, _, _} -> from != :start and p < from end)
    rest = Enum.take_while(rest, fn {p, _, _} -> to == :end or p <= to end)

    case Enum.split(rest, max) do
      {page, [{next, _, _} | _]} -> {:ok, page, next}
      {page, []} -> {:ok, page, :eof}
    end
  end

  def checkpoint(consumer, pos) do
    owner =
      Agent.get_and_update(__MODULE__, fn
        %{crash: n} = s when n > 0 -> {:crash, %{s | crash: n - 1}}
        s -> {s.owner, %{s | cps: Map.put(s.cps, consumer, pos)}}
      end)

    if owner == :crash, do: raise("simulated crash between insert and checkpoint")
    send(owner, {:checkpoint, consumer, pos})
    :ok
  end

  def checkpoints, do: Agent.get(__MODULE__, & &1.cps)

  def subscribe(pid), do: Agent.update(__MODULE__, &%{&1 | subs: [pid | &1.subs]})

  @doc "Makes the next `n` checkpoint calls raise (the caller crashes after its insert)."
  def crash_checkpoints(n), do: Agent.update(__MODULE__, &%{&1 | crash: n})
end
