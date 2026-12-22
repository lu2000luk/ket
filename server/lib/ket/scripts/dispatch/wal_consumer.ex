defmodule Ket.Scripts.Dispatch.WalConsumer do
  @moduledoc """
  The edge's hook WAL consumer (03 §10.1, ADR-16): durable event hooks (`events.trigger.background:<name>` with
  `durable: true`) are driven from this node's WAL, with no DB row per event. One per edge node, inside the WAL
  pipeline (`Ket.Ingest.WAL.children/1`, budgeted consumer `:scripts_hooks`), reading only its own node's log.

    * It follows the log (`Ket.Ingest.WAL.Log.subscribe/1`), reads each new record and, for every event whose name
      has a durable handler in its env (`Ket.Scripts.Dispatch.durable_events/1`, one ETS read per record), starts
      one invocation per handler (`Ket.Scripts.Dispatch.durable_jobs/4` args, then `run_durable/2`, which goes to a
      `scripts` node when this one has none), at most `max_inflight` at a time, never in the ingest path.
    * A failed first attempt is handed to Oban (`Ket.Scripts.Jobs.Invoke`, queue `scripts`, retried with backoff,
      then a dead letter), after 10 s or the longer `Retry-After` of an external tool. Its checkpoint (`:scripts_hooks`) moves past a record once each of its invocations
      completed or was handed over, written every `check_ms` (1 s); a restart resumes there (at-least-once; bridge
      writes dedupe by the idempotency key `sha256(hook ‖ event uuid ‖ dpl)`). A failure whose Oban insert fails
      (app DB down) is not handed over: its record stays unfinished and it runs again after `retry_ms` (10 s), until
      it succeeds, is handed over, or the budget spills it.
    * Budget: when the log past its checkpoint exceeds `max_bytes` (`KET_SCRIPTS_WAL_HOOK_MAX_BYTES`, 2 GiB) or its
      oldest unfinished record is older than `max_lag_s` (`KET_SCRIPTS_WAL_HOOK_MAX_LAG_S`, 3600 s), it **spills**:
      the running invocations are stopped, and they, the queued ones and every durable invocation of the unread range
      up to the head are inserted into queue `scripts_spill` (500 per insert), then the checkpoint jumps to the head
      and the segments are released. A failed insert drops them (`[:ket, :scripts, :hook, :dropped]`, an error log).
    * It never slows ingest: its checkpoint does not count for the WAL's 503 gate, and the log stops waiting for it
      once twice its byte budget lies past it (`Ket.Ingest.WAL.Log` `budgeted:`), so a consumer that crashed for
      good cannot hold segments either; a crash loop stops it (its `:transient` supervisor) instead of the pipeline.
      Records truncated past it are reported (`[:ket, :scripts, :wal_consumer, :lost]`, an error log).
    * While no env has a durable event hook it does not read the log at all, it only moves its checkpoint. Until
      the registry's boot load finished (`Ket.Scripts.Dispatch.registry_ready?/0`) it neither reads nor spills, so
      a restart does not skip records whose env is not installed yet.
    * Each read takes at most 100 records or 32 MiB (also per spill chunk), so a backlog never sits in its heap.

  Telemetry every check: `[:ket, :scripts, :wal_consumer, :lag]` (`bytes`, `ms`, `inflight`, `queued`), the lag
  the ingest plan exposes (03 §10 risks); spills emit `[:ket, :scripts, :wal_consumer, :spill]` (`count`, `bytes`,
  `ms`). `status/1` answers the same numbers.

  The ctx is the `EventContext` from the WAL record (`event`, `user` with `id`/`appId`/`anonymousId`/`verified`,
  `client`, `data` from `$script_data`). shortcut: `userTriggerCount` is 0 and `ctx.user` has no shard snapshot
  until the shard-owner event dispatch (#50) builds event ctx; route through it then.
  """
  use GenServer

  require Logger

  alias Ket.Ingest.WAL.Log
  alias Ket.Scripts.Dispatch
  alias Ket.Scripts.Jobs.Invoke

  @name :scripts_hooks
  # one read: at most 100 records (the batchers' chunk) or 32 MiB of them, also per spill chunk
  @read 100
  @read_bytes 32 * 1024 * 1024
  @gib 1024 * 1024 * 1024
  # the handed-over first failure waits one backoff step before its retry
  @retry_in_s 10

  @doc "The consumer's WAL checkpoint name."
  def checkpoint_name, do: @name

  @doc """
  The `Ket.Ingest.WAL.children/1` entry for the edge role: `[{:scripts_hooks, child_spec, cap}]`, the budget from
  `boot` (`scripts_wal_hook_max_bytes`, `scripts_wal_hook_max_lag_s`) and the log's cap at twice the byte budget.
  The consumer runs under a `:transient` supervisor that gives up after 10 restarts in 60 s.
  """
  @spec budgeted(keyword()) :: [{atom(), Supervisor.child_spec(), pos_integer()}]
  def budgeted(boot) do
    max_bytes = boot[:scripts_wal_hook_max_bytes] || 2 * @gib
    opts = [max_bytes: max_bytes, max_lag_s: boot[:scripts_wal_hook_max_lag_s] || 3_600]

    spec = %{
      id: __MODULE__.Supervisor,
      type: :supervisor,
      restart: :transient,
      start:
        {Supervisor, :start_link,
         [[{__MODULE__, opts}], [strategy: :one_for_one, max_restarts: 10, max_seconds: 60]]}
    }

    [{@name, spec, 2 * max_bytes}]
  end

  @doc """
  Options: `max_bytes`, `max_lag_s`, `max_inflight` (256), `check_ms` (1000, or `:infinity`), `retry_ms` (10 000, the
  re-run delay of a failure Oban did not take), `server` (registered name, default
  this module), `name` (checkpoint, `:scripts_hooks`) and `run` (`(args, attempt -> result)`, default
  `Ket.Scripts.Dispatch.run_durable/2`).
  """
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :server, __MODULE__))

  @doc "Runs the budget check now (spilling when over it) and answers `status/1`."
  @spec check(GenServer.server()) :: map()
  def check(server \\ __MODULE__), do: GenServer.call(server, :check, :infinity)

  @doc """
  `%{checkpoint, head, lag_bytes, lag_ms, inflight, queued, waiting, records, retried, spilled, dropped}`: `waiting`
  failures Oban did not take (re-run after `retry_ms`), `retried` first attempts handed to Oban, `spilled`
  invocations moved to `scripts_spill`, `dropped` the ones no spill insert took.
  """
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  ## server

  @impl true
  def init(opts) do
    name = Keyword.get(opts, :name, @name)

    with {:ok, head} <- Log.subscribe(self()),
         ckpt = Map.get(Log.checkpoints(), name),
         :ok <- if(ckpt, do: :ok, else: Log.checkpoint(name, head)) do
      # a fresh consumer starts at the head: hooks fire for events after they exist, not for the log's history
      ckpt = ckpt || head
      {:ok, tasks} = Task.Supervisor.start_link()
      check_ms = Keyword.get(opts, :check_ms, 1_000)
      tick(check_ms)

      st = %{
        name: name,
        ckpt: ckpt,
        saved: ckpt,
        next: ckpt,
        head: head,
        # records with unfinished invocations, oldest first: pos => {left, received_ms}
        recs: %{},
        order: :queue.new(),
        queued: :queue.new(),
        inflight: %{},
        tasks: tasks,
        run: Keyword.get(opts, :run, &Dispatch.run_durable/2),
        max_inflight: Keyword.get(opts, :max_inflight, 256),
        max_bytes: Keyword.get(opts, :max_bytes, 2 * @gib),
        max_lag_ms: Keyword.get(opts, :max_lag_s, 3_600) * 1_000,
        check_ms: check_ms,
        # first failures Oban did not take: re-run after `retry_ms`, their records stay unfinished
        waiting: [],
        retry_ms: Keyword.get(opts, :retry_ms, @retry_in_s * 1_000),
        retry_timer: nil,
        retried: 0,
        spilled: 0,
        dropped: 0
      }

      {:ok, lost(st), {:continue, :fill}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:fill, st), do: {:noreply, fill(st)}

  @impl true
  def handle_call(:check, _from, st) do
    st = st |> check_budget() |> fill()
    {:reply, status_of(st), st}
  end

  def handle_call(:status, _from, st), do: {:reply, status_of(st), st}

  @impl true
  def handle_info({:wal_committed, _from, to}, st),
    do: {:noreply, fill(%{st | head: max(st.head, to)})}

  def handle_info(:check, st) do
    tick(st.check_ms)
    {:noreply, st |> check_budget() |> fill()}
  end

  def handle_info(:retry, st) do
    queued = Enum.reduce(Enum.reverse(st.waiting), st.queued, &:queue.in/2)
    {:noreply, fill(%{st | waiting: [], retry_timer: nil, queued: queued})}
  end

  # a finished invocation (Task.Supervisor.async_nolink reply)
  def handle_info({ref, result}, %{inflight: inflight} = st) when is_map_key(inflight, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, st |> finished(ref, result) |> advance() |> fill()}
  end

  # the task crashed: hand the invocation to Oban as a failed attempt
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{inflight: inflight} = st)
      when is_map_key(inflight, ref) do
    {_task, _pos, args} = inflight[ref]
    {:noreply, st |> finished(ref, handoff(args)) |> advance() |> fill()}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  # `:infinity`: only `check/1` runs the budget check (tests)
  defp tick(:infinity), do: :ok
  defp tick(ms), do: Process.send_after(self(), :check, ms)

  ## reading and invoking

  defp fill(st) do
    st = start_queued(st)

    cond do
      map_size(st.inflight) >= st.max_inflight or not :queue.is_empty(st.queued) ->
        st

      st.next >= st.head ->
        advance(st)

      # the boot load has not installed every env yet: a record skipped now would never run, so hold
      not Dispatch.registry_ready?() ->
        st

      # nothing anywhere to invoke: skip the reads
      not Dispatch.durable_any?() ->
        advance(%{st | next: st.head})

      true ->
        st |> read() |> fill_after_read()
    end
  end

  defp read(st) do
    case Log.read_range(st.next, st.head, @read, @read_bytes) do
      {:ok, entries, cursor} ->
        stop = if cursor == :eof, do: st.head, else: cursor
        {:ok, advance(%{Enum.reduce(entries, st, &take/2) | next: stop})}

      {:error, reason} ->
        # retried on the next commit or check; the budget spills past a range that stays unreadable
        Logger.error("ket scripts: hook WAL consumer cannot read the WAL: #{inspect(reason)}")
        {:error, st}
    end
  end

  defp fill_after_read({:ok, st}), do: fill(st)
  defp fill_after_read({:error, st}), do: st

  defp take({pos, env_id, events}, st) do
    case invocations(env_id, events) do
      {[], _ms} ->
        st

      {args, ms} ->
        queued = Enum.reduce(args, st.queued, &:queue.in({pos, &1}, &2))

        %{
          st
          | recs: Map.put(st.recs, pos, {length(args), ms}),
            order: :queue.in(pos, st.order),
            queued: queued
        }
    end
  end

  defp start_queued(st) do
    with true <- map_size(st.inflight) < st.max_inflight,
         {{:value, {pos, args}}, rest} <- :queue.out(st.queued) do
      run = st.run
      task = Task.Supervisor.async_nolink(st.tasks, fn -> attempt(run, args) end)

      start_queued(%{
        st
        | queued: rest,
          inflight: Map.put(st.inflight, task.ref, {task, pos, args})
      })
    else
      _ -> st
    end
  end

  # runs in the task: one attempt, a failure goes to Oban before the record counts as done
  defp attempt(run, args) do
    case run.(args, 1) do
      :ok -> :ok
      {:cancel, _} -> :ok
      # an external tool's Retry-After (12 §5.3)
      {:error, {:retry_after, _status, s}} -> handoff(args, max(s, @retry_in_s))
      _failed -> handoff(args)
    end
  end

  # `:unsaved`: the Oban insert failed (app DB down), the invocation must not count as handed over
  defp handoff(args, wait_s \\ @retry_in_s) do
    case Invoke.spill([Map.put(args, "a0", 1)], :scripts, schedule_in: wait_s) do
      1 -> :retried
      0 -> :unsaved
    end
  end

  # an unsaved failure keeps its record unfinished and runs again after `retry_ms` (or spills with the backlog)
  defp finished(st, ref, :unsaved) do
    {{_task, pos, args}, inflight} = Map.pop(st.inflight, ref)
    timer = st.retry_timer || Process.send_after(self(), :retry, st.retry_ms)
    %{st | inflight: inflight, waiting: [{pos, args} | st.waiting], retry_timer: timer}
  end

  defp finished(st, ref, result) do
    {{_task, pos, _args}, inflight} = Map.pop(st.inflight, ref)
    {left, ms} = Map.fetch!(st.recs, pos)

    %{
      st
      | inflight: inflight,
        recs: Map.put(st.recs, pos, {left - 1, ms}),
        retried: st.retried + if(result == :retried, do: 1, else: 0)
    }
  end

  # the checkpoint is the oldest record with unfinished invocations, or the read cursor when there is none
  defp advance(st) do
    with {:value, pos} <- :queue.peek(st.order),
         {0, _} <- Map.fetch!(st.recs, pos) do
      advance(%{st | order: :queue.drop(st.order), recs: Map.delete(st.recs, pos)})
    else
      :empty -> %{st | ckpt: st.next}
      {_left, _ms} -> %{st | ckpt: :queue.get(st.order)}
    end
  end

  ## the WAL record -> invocation args

  # a poison record must not stop the consumer: it is logged and skipped
  defp invocations(env_id, events) do
    case Dispatch.durable_events(env_id) do
      nil ->
        {[], nil}

      names ->
        hooked =
          for e <- events, {ev, cols} = pair(e), ev != nil, elem(ev, 0) in names, do: {ev, cols}

        {Enum.flat_map(hooked, fn {ev, cols} -> event_jobs(env_id, ev, cols) end),
         received(hooked)}
    end
  rescue
    e ->
      Logger.error("ket scripts: hook WAL consumer skipped a record: #{Exception.message(e)}")
      {[], nil}
  end

  # the WAL form is `{event, columns}`; other entries (`{:crash_raw, _}`) are not events
  defp pair({ev, %{} = cols}) when is_tuple(ev) and tuple_size(ev) == 14, do: {ev, cols}
  defp pair(ev) when is_tuple(ev) and tuple_size(ev) == 14, do: {ev, %{}}
  defp pair(_), do: {nil, nil}

  defp received([{_ev, %{received_at: %DateTime{} = at}} | _]),
    do: DateTime.to_unix(at, :millisecond)

  defp received(_), do: System.os_time(:millisecond)

  defp event_jobs(env_id, ev, cols) do
    {name, ts, anon, app, ses, _ctx, _consent, uuid, props, _set, _once, _unset, _groups,
     verified} =
      ev

    props = decode(props)
    id = uuid(uuid)
    user = user_id(env_id, anon, app)

    # shortcut: the WAL record has no ingest key kind, and an end user's verified pk event could forge
    # `$script_chain`/`$script_depth` to skip or break hooks, so no WAL event carries an origin (script-emitted
    # events lose loop protection on this path only); carry the key kind in the WAL columns to restore it

    ctx = %{
      "event" => %{
        "id" => "evt_" <> String.replace(id, "-", ""),
        "name" => name,
        "ts" => ts,
        "receivedAt" => received([{ev, cols}]),
        "props" => Map.drop(props, ~w($script_data $script_chain $script_depth)),
        "sessionId" => ses && uuid(ses),
        "deviceId" => cols[:device_id],
        "source" => source(props["$source"]),
        "context" => context(cols)
      },
      "client" => cols[:client_id],
      "userTriggerCount" => 0,
      "user" =>
        user && %{"id" => user, "appId" => app, "anonymousId" => anon, "verified" => verified},
      "data" => if(is_map(props["$script_data"]), do: props["$script_data"], else: %{})
    }

    Dispatch.durable_jobs(env_id, "events.trigger.background:" <> name, ctx,
      trigger_id: id,
      user: user
    )
  end

  defp decode(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = props} -> props
      _ -> %{}
    end
  end

  defp decode(_), do: %{}

  defp uuid(<<_::128>> = bin), do: Ecto.UUID.load!(bin)
  defp uuid(other) when is_binary(other), do: other

  defp user_id(_env, nil, nil), do: nil
  defp user_id(env, anon, nil), do: Ket.ID.derive_user(env, :anonymous, anon)
  defp user_id(env, _anon, app), do: Ket.ID.derive_user(env, :app_user, app)

  defp source(s) when s in ["api", "script", "import", "webhook"], do: s
  defp source(_), do: "sdk"

  @context [
    os: "os",
    browser: "browser",
    device_type: "deviceType",
    country_code: "country",
    url: "url",
    app_version: "appVersion",
    locale: "locale"
  ]

  defp context(cols),
    do: for({c, k} <- @context, v = cols[c], is_binary(v) and v != "", into: %{}, do: {k, v})

  ## budget

  defp check_budget(st) do
    st = lost(st)
    {bytes, ms} = lag(st)

    :telemetry.execute(
      [:ket, :scripts, :wal_consumer, :lag],
      %{bytes: bytes, ms: ms, inflight: map_size(st.inflight), queued: :queue.len(st.queued)},
      %{consumer: st.name}
    )

    # before the boot load nothing knows the durable hooks of the range, so a spill would drop them all
    over? = bytes > st.max_bytes or ms > st.max_lag_ms
    st = if over? and Dispatch.registry_ready?(), do: spill(st, bytes, ms), else: st
    save(st)
  end

  defp lag(st) do
    ms =
      case :queue.peek(st.order) do
        {:value, pos} -> max(System.os_time(:millisecond) - elem(st.recs[pos], 1), 0)
        :empty -> 0
      end

    {Log.bytes_between(st.ckpt, st.head), ms}
  end

  defp save(%{ckpt: ckpt, saved: ckpt} = st), do: st

  defp save(st) do
    case Log.checkpoint(st.name, st.ckpt) do
      :ok ->
        %{st | saved: st.ckpt}

      {:error, reason} ->
        Logger.warning("ket scripts: hook WAL consumer checkpoint failed: #{inspect(reason)}")
        st
    end
  end

  # the log stopped waiting for us (over twice the budget while stuck): what it deleted is gone for the hooks
  defp lost(st) do
    case Log.oldest() do
      oldest when oldest != nil and st.ckpt < oldest ->
        Logger.error(
          "ket scripts: the WAL was truncated past the hook consumer (#{inspect(st.ckpt)} < #{inspect(oldest)}): " <>
            "durable event hooks of those records are lost"
        )

        :telemetry.execute([:ket, :scripts, :wal_consumer, :lost], %{count: 1}, %{
          consumer: st.name
        })

        %{st | ckpt: oldest, next: max(st.next, oldest)}

      _ ->
        st
    end
  end

  defp spill(st, bytes, ms) do
    Logger.warning(
      "ket scripts: hook WAL consumer over budget (#{bytes} bytes, #{ms} ms behind): spilling to Oban"
    )

    # an invocation that finished meanwhile is not spilled again
    held =
      for {_ref, {task, _pos, args}} <- st.inflight,
          not match?({:ok, _}, Task.shutdown(task, :brutal_kill)),
          do: args

    held = held ++ for({_pos, args} <- :queue.to_list(st.queued) ++ st.waiting, do: args)
    target = st.head
    {n, total} = add(spill_args(held), spill_range(st, st.next, target))

    :telemetry.execute(
      [:ket, :scripts, :wal_consumer, :spill],
      %{count: n, bytes: bytes, ms: ms},
      %{consumer: st.name}
    )

    %{
      st
      | recs: %{},
        order: :queue.new(),
        queued: :queue.new(),
        waiting: [],
        inflight: %{},
        next: target,
        ckpt: target,
        spilled: st.spilled + n,
        dropped: st.dropped + total - n
    }
  end

  # {stored, tried}
  defp spill_args([]), do: {0, 0}
  defp spill_args(args), do: {Invoke.spill(args, :scripts_spill), length(args)}

  defp add({a, b}, {c, d}), do: {a + c, b + d}

  defp spill_range(_st, from, target) when from >= target, do: {0, 0}

  defp spill_range(st, from, target) do
    case Log.read_range(from, target, @read, @read_bytes) do
      {:ok, entries, cursor} ->
        args =
          Enum.flat_map(entries, fn {_pos, env, evs} -> env |> invocations(evs) |> elem(0) end)

        n = spill_args(args)
        stop = if cursor == :eof, do: target, else: cursor
        # release the segments as the spill moves on
        _ = Log.checkpoint(st.name, stop)
        add(n, spill_range(st, stop, target))

      {:error, reason} ->
        Logger.error(
          "ket scripts: hook WAL consumer cannot read #{inspect(from)}..#{inspect(target)} to spill it, " <>
            "its durable event hooks are dropped: #{inspect(reason)}"
        )

        :telemetry.execute([:ket, :scripts, :wal_consumer, :lost], %{count: 1}, %{
          consumer: st.name
        })

        {0, 0}
    end
  end

  defp status_of(st) do
    {bytes, ms} = lag(st)

    %{
      checkpoint: st.ckpt,
      head: st.head,
      lag_bytes: bytes,
      lag_ms: ms,
      inflight: map_size(st.inflight),
      queued: :queue.len(st.queued),
      waiting: length(st.waiting),
      records: map_size(st.recs),
      retried: st.retried,
      spilled: st.spilled,
      dropped: st.dropped
    }
  end
end
