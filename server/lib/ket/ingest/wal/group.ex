defmodule Ket.Ingest.WAL.Group do
  @moduledoc """
  A WAL consumer with one durable cursor per member (21 §5.2, #402): the OTel forwarders (one member per destination
  and environment); any sink that must not lose data while its other end is away can be one
  (`Ket.Ingest.WAL.consumer/3`).

  To `Ket.Ingest.WAL.Log` the group is one budgeted consumer named `name`, whose checkpoint is the slowest member's
  cursor (the head when there is no member), so a member that is behind holds the segments it still needs. The
  cursors are in one file next to the checkpoints (`Log.put_members/2`), written before the checkpoint every
  `check_ms` (1 s).

    * **Members** come from `members` (`(-> {:ok, %{key => arg}} | {:error, term})`), asked at start, on any message
      of the PubSub `topics` and every `reload_ms` (30 s). A new member starts where the log stood when members were
      last loaded, so nothing is missed between a change and this node noticing it; a removed member's cursor goes; a
      failed load keeps the members and cursors as they are.
    * **A member** is a process of the `start` module: `{mod, opts}` starts `mod.start_link(%{group, key, cursor,
      arg, opts})`. It reads the log itself (`Log.read_range/5` with its environment), calls `ack/3` with the
      position before which it is done, and gets `{:wal_member, arg}` when its argument changed, `{:wal_lag, %{bytes,
      ms}}` every check and `{:wal_skip, pos}` when it must give up everything before `pos`. A member that exits
      starts again from its cursor.
    * **Max lag**: a cursor more than `max_bytes` behind the head, or with unread records older than `max_lag_ms`,
      gets a skip to the oldest position inside both bounds. Ages come from samples of the head (at most 900 kept,
      every 15th stored with the cursors, so a restart does not reset them).

  Telemetry every check: `[:ket, :ingest, :wal, :member_lag]` (`bytes`, `ms`; meta `consumer`, `member`).

  shortcut: every member reads the whole node log and drops the other environments' records unread; share one reader
  between members at the head when a node has more than a few dozen of them.
  """
  use GenServer

  require Logger

  alias Ket.Ingest.WAL.Log

  @samples 900
  @stored_every 15

  @type key :: String.t()

  @doc """
  Options: `name` (checkpoint atom), `start` (`{module, opts}`), `members`, `max_lag_ms`, `max_bytes` (required);
  `topics` (`[]`), `check_ms` (1000, `:infinity`: only `check/1`), `reload_ms` (30 000), `server` (registered name),
  `now` (ms clock, tests).
  """
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, if(s = opts[:server], do: [name: s], else: []))

  @doc "A member is done with everything before `pos`."
  @spec ack(pid(), key(), Log.pos()) :: :ok
  def ack(group, key, pos), do: GenServer.cast(group, {:ack, key, pos})

  @doc "Loads the members now and runs the lag check; answers `status/1`."
  @spec check(GenServer.server()) :: map()
  def check(server), do: GenServer.call(server, :check, 60_000)

  @doc "`%{checkpoint, head, members: %{key => %{pid, cursor, lag_bytes, lag_ms}}}`."
  @spec status(GenServer.server()) :: map()
  def status(server), do: GenServer.call(server, :status, 60_000)

  ## server

  @impl true
  def init(opts) do
    # members are linked: their exits are messages, and they stop with the group
    Process.flag(:trap_exit, true)
    name = Keyword.fetch!(opts, :name)

    case Log.head() do
      nil ->
        {:stop, :wal_unavailable}

      head ->
        for t <- Keyword.get(opts, :topics, []), do: Phoenix.PubSub.subscribe(Ket.PubSub, t)
        {cursors, samples} = stored(name, head)

        st = %{
          name: name,
          start: Keyword.fetch!(opts, :start),
          load: Keyword.fetch!(opts, :members),
          max_lag_ms: Keyword.fetch!(opts, :max_lag_ms),
          max_bytes: Keyword.fetch!(opts, :max_bytes),
          check_ms: Keyword.get(opts, :check_ms, 1_000),
          reload_ms: Keyword.get(opts, :reload_ms, 30_000),
          now: Keyword.get(opts, :now, fn -> System.os_time(:millisecond) end),
          cursors: cursors,
          # newest first: `{head, ms}`
          samples: samples,
          args: %{},
          pids: %{},
          skips: %{},
          # where a member that is new to this node starts
          base: head,
          loaded?: false,
          reload: nil,
          saved: nil
        }

        tick(st.check_ms)
        {:ok, st, {:continue, :reload}}
    end
  end

  # a cursor past the recovered log (a torn tail was cut) goes back to its head
  defp stored(name, head) do
    case Log.members(name) do
      %{"cursors" => %{} = cursors, "samples" => samples} when is_list(samples) ->
        {Map.new(cursors, fn {k, pos} -> {k, min(pos, head)} end),
         Enum.filter(samples, fn {pos, _ms} -> pos <= head end)}

      _ ->
        {%{}, []}
    end
  end

  @impl true
  def handle_continue(:reload, st), do: {:noreply, reload(st)}

  @impl true
  def handle_call(:check, _from, st) do
    st = st |> reload() |> check_lag() |> save()
    {:reply, status_of(st), st}
  end

  def handle_call(:status, _from, st), do: {:reply, status_of(st), st}

  @impl true
  def handle_cast({:ack, key, pos}, st) do
    case st.cursors do
      %{^key => old} when pos > old ->
        {:noreply, %{st | cursors: Map.put(st.cursors, key, pos)}}

      _ ->
        {:noreply, st}
    end
  end

  @impl true
  def handle_info(:check, st) do
    tick(st.check_ms)
    {:noreply, st |> check_lag() |> save()}
  end

  def handle_info(:reload, st), do: {:noreply, reload(%{st | reload: nil})}

  def handle_info({:EXIT, pid, reason}, st) do
    case Enum.find(st.pids, fn {_k, p} -> p == pid end) do
      nil ->
        {:noreply, st}

      {key, _} ->
        Logger.warning(
          "ket wal: member #{key} of #{st.name} stopped, it restarts: #{why(reason)}"
        )

        {:noreply, schedule(%{st | pids: Map.delete(st.pids, key)}, 5_000)}
    end
  end

  # any message of `topics`: the members may have changed
  def handle_info(_msg, st), do: {:noreply, schedule(st, 50)}

  @impl true
  def terminate(_reason, st), do: save(st)

  # an exit reason can hold request data (a crashed call's state): only its shape is logged
  defp why({%{__exception__: true} = e, _stack}), do: Exception.message(e)
  defp why(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp why(_), do: "crashed"

  # `:infinity`: only `check/1` (tests)
  defp tick(:infinity), do: :ok
  defp tick(ms), do: Process.send_after(self(), :check, ms)

  # the nearest reload wins
  defp schedule(%{reload: {ref, at}} = st, ms) do
    if at > mono() + ms do
      Process.cancel_timer(ref)
      schedule(%{st | reload: nil}, ms)
    else
      st
    end
  end

  defp schedule(st, ms),
    do: %{st | reload: {Process.send_after(self(), :reload, ms), mono() + ms}}

  defp mono, do: System.monotonic_time(:millisecond)

  ## members

  defp reload(st) do
    # before the load: whatever a change lets into the log after it is read by a member that starts here
    head = Log.head() || st.base

    case load(st) do
      {:ok, wanted} ->
        st = Enum.reduce(Map.keys(st.cursors) -- Map.keys(wanted), st, &drop(&2, &1))
        st = Enum.reduce(wanted, st, &put(&2, &1))
        schedule(%{st | base: head, loaded?: true}, st.reload_ms)

      {:error, reason} ->
        Logger.warning("ket wal: the members of #{st.name} are unavailable: #{reason}")
        schedule(st, min(st.reload_ms, 5_000))
    end
  end

  defp load(st) do
    case st.load.() do
      {:ok, %{} = m} -> {:ok, m}
      {:error, reason} -> {:error, inspect(reason)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp drop(st, key) do
    if pid = st.pids[key], do: stop(pid)

    %{
      st
      | cursors: Map.delete(st.cursors, key),
        pids: Map.delete(st.pids, key),
        args: Map.delete(st.args, key),
        skips: Map.delete(st.skips, key)
    }
  end

  defp stop(pid) do
    Process.unlink(pid)
    Process.exit(pid, :shutdown)
  end

  defp put(st, {key, arg}) do
    st = %{st | cursors: Map.put_new(st.cursors, key, st.base)}

    cond do
      not is_map_key(st.pids, key) -> start(st, key, arg)
      st.args[key] != arg -> changed(st, key, arg)
      true -> st
    end
  end

  defp changed(st, key, arg) do
    send(st.pids[key], {:wal_member, arg})
    %{st | args: Map.put(st.args, key, arg)}
  end

  defp start(%{start: {mod, opts}} = st, key, arg) do
    m = %{group: self(), key: key, cursor: st.cursors[key], arg: arg, opts: opts}

    case mod.start_link(m) do
      {:ok, pid} ->
        %{
          st
          | pids: Map.put(st.pids, key, pid),
            args: Map.put(st.args, key, arg),
            skips: Map.delete(st.skips, key)
        }

      other ->
        Logger.warning("ket wal: member #{key} of #{st.name} did not start: #{why(other)}")
        st
    end
  end

  ## lag

  defp check_lag(st) do
    head = Log.head() || st.base
    now = st.now.()
    st = %{st | samples: sample(st, head, now)}
    floor = floor(st, head, now)

    Enum.reduce(st.cursors, st, fn {key, pos}, st ->
      lag = lag(st, pos, now)

      :telemetry.execute([:ket, :ingest, :wal, :member_lag], lag, %{
        consumer: st.name,
        member: key
      })

      if pid = st.pids[key], do: send(pid, {:wal_lag, lag})
      if pos < floor, do: skip(st, key, floor), else: st
    end)
  end

  defp skip(st, key, floor) do
    case {st.pids[key], st.skips[key]} do
      {nil, _} ->
        # not started yet: its reads begin at the cursor, the skip follows then
        st

      {_pid, sent} when sent != nil and sent >= floor ->
        st

      {pid, _} ->
        send(pid, {:wal_skip, floor})
        %{st | skips: Map.put(st.skips, key, floor)}
    end
  end

  # samples up to and past the horizon: the newest one older than `max_lag_ms` is where the lag bound lies
  defp sample(st, head, now) do
    spacing = div(st.max_lag_ms, @samples)

    samples =
      case st.samples do
        [{^head, _} | _] = s -> s
        [{_, at} | _] = s when now - at < spacing -> s
        s -> [{head, now} | s]
      end

    {young, old} = Enum.split_while(samples, fn {_, at} -> now - at < st.max_lag_ms end)
    young ++ Enum.take(old, 1)
  end

  # everything before the answer is out of bounds, by age or by bytes
  defp floor(st, head, now) do
    by_age =
      case List.last(st.samples) do
        {pos, at} when now - at >= st.max_lag_ms -> pos
        _ -> {0, 0}
      end

    if Log.bytes_between(by_age, head) <= st.max_bytes,
      do: by_age,
      else: by_bytes(st, head, by_age)
  end

  defp by_bytes(st, head, by_age) do
    st.samples
    |> Enum.map(&elem(&1, 0))
    |> Enum.take_while(&(&1 > by_age and Log.bytes_between(&1, head) <= st.max_bytes))
    |> List.last(head)
  end

  defp lag(st, pos, now) do
    # the oldest unread record is at least as old as the first sample past the cursor
    ms =
      case st.samples |> Enum.take_while(fn {p, _} -> p > pos end) |> List.last() do
        {_, at} -> max(now - at, 0)
        nil -> 0
      end

    %{bytes: Log.bytes_between(pos), ms: ms}
  end

  ## persistence

  defp save(st) do
    head = Log.head() || st.base
    low = st.cursors |> Map.values() |> Enum.min(fn -> head end)

    # with no members only the segment matters (what truncation may delete)
    state = if st.cursors == %{}, do: elem(low, 0), else: st.cursors

    if state == st.saved, do: st, else: save(st, low, state)
  end

  defp save(st, low, state) do
    samples = Enum.take_every(st.samples, @stored_every)

    with :ok <- Log.put_members(st.name, %{"cursors" => st.cursors, "samples" => samples}),
         :ok <- Log.checkpoint(st.name, low) do
      %{st | saved: state}
    else
      {:error, reason} ->
        Logger.warning("ket wal: the cursors of #{st.name} were not stored: #{inspect(reason)}")
        st
    end
  end

  defp status_of(st) do
    now = st.now.()

    %{
      checkpoint: Log.checkpoints()[st.name],
      head: Log.head(),
      members:
        Map.new(st.cursors, fn {k, pos} ->
          l = lag(st, pos, now)
          {k, %{pid: st.pids[k], cursor: pos, lag_bytes: l.bytes, lag_ms: l.ms}}
        end)
    }
  end
end
