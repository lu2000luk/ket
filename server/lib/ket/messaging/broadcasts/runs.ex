defmodule Ket.Messaging.Broadcasts.Runs do
  @moduledoc """
  Broadcast runs (22 §3, §5, §7, R-41, #418): how a broadcast whose graph is the `send_broadcast` shortcut sends,
  without journey enrollments. Broadcasts with more steps keep the enrollment path of
  `Ket.Messaging.Broadcasts` (their `send_broadcast` node picks the variant by the journey split hash).

    * **Start** (`create/5`, from the per-minute tick): a `broadcast_runs` row (`bcr_`, `planning`) with the
      compiled block as `config`; `ab.reuse_winner` on a recurring `test_then_winner` broadcast sends the last run's
      winner to everyone instead of testing again (`winner_reason` `reused`).
    * **Plan** (`plan/1`, job `BroadcastRunPlan`): pages the audience (`Ket.Messaging.Audience.page/4`, 1000 per
      page, 20 pages per job, then a continuation), assigns each recipient a phase and variant (`assign/4`: the
      journey split hash `ket1.<journey>.b.<bcr>.<usr>`, first the holdout, then the test fraction split by the
      weights, then the remainder; `split` gives every non-holdout recipient a variant, `off` the first one), and
      writes `broadcast_recipients` on the analytics backend (a re-written row replaces itself). The counts go on the
      run, which turns `scheduled` (or `empty`).
    * **Send** (`dispatch/1`, job `BroadcastRunSend`): from `at`, pages the phase being sent (`all`, `test`, then
      `remainder`) in `(slot_at, user_id)` order, inserts one `BroadcastRunChunk` per page of due recipients and
      itself for the next page (spaced by `schedule.throttle_per_min`; at the next slot when the rest is not due).
      The cursor lives on the run (`progress`), so pause stops between pages and resume continues from it (a new
      `epoch`; jobs of an older epoch do nothing). `chunk/1` sends each recipient its variant on the block's
      channels (`first_reachable` or `all`) through the `send_broadcast` node and `Ket.Messaging.Send.deliver/2`
      with the idempotency key `sha256(bcr.usr.channel)`, `run_id` and `variant`: a re-run job, or two jobs racing
      after a node died, send nothing twice.
    * **Decide** (`decide/1`, job `BroadcastDecide`): `ab.decide_after_ms` after the test pages are out, the test
      outcomes (`Ket.Messaging.Broadcasts.Outcomes`) go to `Ket.Messaging.Broadcasts.Decide`: a winner starts the
      remainder with the winner's content; too few delivered re-checks hourly up to 3 × `decide_after_ms`; `manual`
      waits in `waiting_for_winner` for `select_winner/4`.
    * `pause/2`, `resume/2`, `select_winner/4`, `cancel_all/2`; `page/3` (runs), `recipients/3` (the snapshot with
      each recipient's deliveries).

  Webhook events (22 §6.3, #420; the outbound bus, `Ket.Webhooks`): `broadcast.run_planned` (the snapshot is written:
  counts per phase and variant), `broadcast.run_started` (the first page goes out), `broadcast.winner_selected` (the
  A/B winner with its reason and decision), `broadcast.run_completed` (every chunk is queued, or the run is empty)
  and `broadcast.run_failed` (`fail/2`: the plan or send job gave up). Each carries `broadcast_id`, `key`, `name`
  and the run (`view/1`), queued in the transaction of the change.

  Each recipient's slot comes from `Ket.Messaging.Broadcasts.SendTime` (`absolute`, `recipient_local`, `sto`,
  #419). As built: holdout recipients get no deliveries row (the snapshot holds them); cancel stops sending without writing `suppressed`
  rows for the rest.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Actor, Error, Repo}
  alias Ket.Flags.Hash
  alias Ket.Messaging.{Audience, BroadcastRun, Delivery, Journey, JourneyVersion}
  alias Ket.Messaging.Broadcasts
  alias Ket.Messaging.Broadcasts.{Decide, Outcomes, SendTime}

  alias Ket.Messaging.Jobs.{
    BroadcastDecide,
    BroadcastRunChunk,
    BroadcastRunPlan,
    BroadcastRunSend
  }

  alias Ket.Messaging.Journeys.{Engine, Nodes}

  @parts 100_000
  @page 1_000
  @pages_per_plan 20
  @retention_days 400
  @recheck_s 3_600
  @table "broadcast_recipients"
  @cols ~w(env_id run_id journey_id user_id phase variant slot_at planned_at retention_days)
  @types [
    "UUID",
    "UUID",
    "UUID",
    "UUID",
    "String",
    "String",
    "DateTime64(3, 'UTC')",
    "DateTime64(3, 'UTC')",
    "UInt16"
  ]
  @live ~w(scheduled sending deciding waiting_for_winner)
  @system %Actor{kind: :system, id: "system"}

  # --- start --------------------------------------------------------------------------------------------------------

  @doc "Whether a compiled graph is the `send_broadcast` shortcut (sent by runs, not enrollments)."
  @spec shortcut?(map()) :: boolean()
  def shortcut?(%{"broadcast" => %{}, "start" => start, "nodes" => nodes}) do
    case nodes[start] do
      %{"type" => "send_broadcast"} = n -> is_nil(n["next"]) or nodes[n["next"]]["type"] == "exit"
      _ -> false
    end
  end

  def shortcut?(_), do: false

  @doc """
  Creates run `run` (row id `id`) of broadcast `j` with version `v` due at `at` and queues its plan (inside the
  tick's compare-and-set transaction). `{:ok, run}`.
  """
  @spec create(Journey.t(), JourneyVersion.t(), pos_integer(), DateTime.t(), String.t()) ::
          {:ok, BroadcastRun.t()} | {:error, term()}
  def create(j, v, run, at, id) do
    {config, winner} = config(j, v.compiled["broadcast"])

    with {:ok, r} <-
           Repo.insert(%BroadcastRun{
             id: id,
             env_id: j.env_id,
             journey_id: j.id,
             run: run,
             version: v.version,
             status: "planning",
             at: at,
             config: config,
             winner: winner,
             winner_reason: if(winner, do: "reused")
           }),
         {:ok, _} <- Oban.insert(BroadcastRunPlan.new(%{"run_id" => r.id, "page" => 0})) do
      {:ok, r}
    end
  end

  # `ab.reuse_winner`: the last winner of this broadcast, sent to everyone (no test)
  defp config(j, %{"ab" => %{"mode" => "test_then_winner", "reuse_winner" => true}} = b) do
    last =
      Repo.one(
        from(r in BroadcastRun,
          where: r.journey_id == ^j.id and not is_nil(r.winner),
          order_by: [desc: r.run],
          limit: 1,
          select: r.winner
        )
      )

    case Enum.find(b["variants"], &(&1["key"] == last)) do
      nil ->
        {b, nil}

      v ->
        ab = Map.merge(b["ab"], %{"mode" => "off", "test_fraction" => 0})
        {%{b | "ab" => ab, "variants" => [%{v | "weight" => @parts}]}, last}
    end
  end

  defp config(_j, b), do: {b, nil}

  # --- assignment ---------------------------------------------------------------------------------------------------

  @doc """
  The `{phase, variant}` of `usr` in run `run_id` of journey `salt` for block `b` (22 §5.1): deterministic, by the
  bucket of `ket1.<salt>.b.<run_id>.<usr>`.
  """
  @spec assign(map(), String.t(), String.t(), String.t()) :: {String.t(), String.t()}
  def assign(b, salt, run_id, usr) do
    bucket = Hash.bucket(salt, "b", run_id <> "." <> usr)
    holdout = get_in(b, ["holdout", "fraction"]) || 0
    mode = get_in(b, ["ab", "mode"])

    if bucket < holdout,
      do: {"holdout", ""},
      else: assign_mode(mode, b, bucket - holdout, holdout)
  end

  defp assign_mode("test_then_winner", b, x, _holdout) do
    test = get_in(b, ["ab", "test_fraction"]) || 0

    if x < test,
      do: {"test", pick(b["variants"] || [], scale(x, test))},
      else: {"remainder", ""}
  end

  defp assign_mode("split", b, x, holdout),
    do: {"all", pick(b["variants"] || [], scale(x, @parts - holdout))}

  defp assign_mode(_off, b, _x, _holdout),
    do: {"all", (List.first(b["variants"] || []) || %{})["key"] || ""}

  defp scale(x, range), do: div(x * @parts, range)

  defp pick(vs, b), do: pick(vs, b, 0)
  defp pick([v], _b, _acc), do: v["key"]

  defp pick([v | rest], b, acc),
    do: if(b < acc + v["weight"], do: v["key"], else: pick(rest, b, acc + v["weight"]))

  # --- plan ---------------------------------------------------------------------------------------------------------

  @doc "One `BroadcastRunPlan` job: args `run_id`, `page`, `after` (the last `usr_` planned), `counts` so far."
  @spec plan(map()) :: :ok | {:error, String.t()}
  def plan(%{"run_id" => id} = args) do
    case Repo.get(BroadcastRun, id) do
      %BroadcastRun{status: "planning"} = r ->
        counts = args["counts"] || %{"recipients" => 0, "phases" => %{}, "variants" => %{}}

        with {:ok, st} <- Audience.st(r.env_id, pool: :write),
             {:ok, time} <- SendTime.prepare(r, st, args["best"]) do
          plan_pages(
            r,
            Map.put(st, :send_time, time),
            args["page"] || 0,
            args["after"],
            counts,
            @pages_per_plan
          )
        else
          {:error, e} -> {:error, e.message}
        end

      _ ->
        :ok
    end
  end

  defp plan_pages(r, st, page, after_id, counts, 0) do
    args = %{
      "run_id" => r.id,
      "page" => page,
      "after" => after_id,
      "counts" => counts,
      "best" => SendTime.best(st.send_time)
    }

    case Oban.insert(BroadcastRunPlan.new(args)) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "the plan continuation could not be queued"}
    end
  end

  defp plan_pages(r, st, page, after_id, counts, left) do
    case Audience.page(r.env_id, r.config["audience"], after_id) do
      {:ok, %{members: ids, next: next}} ->
        assigned = for u <- ids, do: {u, assign(r.config, r.journey_id, r.id, u)}

        with {:ok, slots} <- slots(st, assigned),
             :ok <- write(r, st, assigned, slots),
             do: plan_next(r, st, page, next, count(assigned, counts), left)

      {:error, e} ->
        {:error, e.message}
    end
  end

  defp plan_next(r, _st, _page, nil, counts, _left), do: planned(r, counts)

  defp plan_next(r, st, page, next, counts, left),
    do: plan_pages(r, st, page + 1, next, counts, left - 1)

  defp slots(st, assigned) do
    case SendTime.slots(st.send_time, st, assigned) do
      {:ok, slots} -> {:ok, slots}
      {:error, e} -> {:error, "send times could not be computed (#{e.message})"}
    end
  end

  defp write(_r, _st, [], _slots), do: :ok

  defp write(r, st, assigned, slots) do
    now = Engine.now()
    {env, run, jrn} = {bin(r.env_id, "env"), bin(r.id, "bcr"), bin(r.journey_id, "jrn")}

    rows =
      for {u, {phase, variant}} <- assigned,
          do: [
            env,
            run,
            jrn,
            bin(u, "usr"),
            phase,
            variant,
            slots[u] || r.at,
            now,
            @retention_days
          ]

    case Ket.Analytics.insert("#{st.ctx.database}.#{@table}", rows,
           conn: st.conn,
           columns: @cols,
           types: @types
         ) do
      :ok -> :ok
      {:error, e} -> {:error, "recipients could not be written (#{inspect(e)})"}
    end
  end

  defp count(assigned, counts) do
    Enum.reduce(assigned, counts, fn {_u, {phase, variant}}, c ->
      c = c |> Map.update!("recipients", &(&1 + 1)) |> bump(["phases", phase])
      if variant == "", do: c, else: bump(c, ["variants", variant])
    end)
  end

  defp bump(c, path), do: update_in(c, path, &((&1 || 0) + 1))

  defp planned(r, counts) do
    now = Engine.now()
    status = if counts["recipients"] == 0, do: "empty", else: "scheduled"

    set = [
      status: status,
      counts: counts,
      planned_at: now,
      completed_at: if(status == "empty", do: now),
      updated_at: now
    ]

    Repo.transact_write(fn ->
      case Repo.update_all(
             from(x in BroadcastRun, where: x.id == ^r.id and x.status == "planning"),
             set: set
           ) do
        {1, _} -> planned_events(struct(r, set), status)
        _ -> {:ok, :done}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, e} -> {:error, inspect(e)}
    end
  end

  defp planned_events(r, status) do
    event("broadcast.run_planned", r)

    if status == "scheduled" do
      send_job(r, first_phase(r.config), 0, nil, r.at)
    else
      event("broadcast.run_completed", r)
      {:ok, :done}
    end
  end

  defp first_phase(%{"ab" => %{"mode" => "test_then_winner"}}), do: "test"
  defp first_phase(_), do: "all"

  # --- send ---------------------------------------------------------------------------------------------------------

  # queues the page job of `phase` from `cursor` (`[slot ms, user uuid]` or nil) at `at` in epoch `epoch`
  defp send_job(r, phase, epoch, cursor, at, seq \\ 0) do
    progress = %{"phase" => phase, "epoch" => epoch, "cursor" => cursor, "seq" => seq}

    Repo.update_all(from(x in BroadcastRun, where: x.id == ^r.id), set: [progress: progress])

    args = %{
      "run_id" => r.id,
      "phase" => phase,
      "epoch" => epoch,
      "seq" => seq,
      "cursor" => cursor
    }

    opts = if DateTime.compare(at, Engine.now()) == :gt, do: [scheduled_at: at], else: []

    case Oban.insert(BroadcastRunSend.new(args, opts)) do
      {:ok, _} -> {:ok, :queued}
      {:error, _} -> {:error, Error.new(:unavailable, "the broadcast send could not be queued")}
    end
  end

  @doc "One `BroadcastRunSend` job: one page of due recipients of `phase` into a chunk, then the next page."
  @spec dispatch(map()) :: :ok | {:error, String.t()}
  def dispatch(%{"run_id" => id, "phase" => phase, "epoch" => epoch} = args) do
    with %BroadcastRun{} = r <- Repo.get(BroadcastRun, id),
         true <- r.status in ~w(scheduled sending) and r.progress["epoch"] == epoch,
         r = started(r),
         {:ok, st} <- Audience.st(r.env_id, pool: :write),
         {:ok, rows} <- due_page(r, st, phase, args["cursor"]) do
      next_page(r, phase, epoch, args["seq"] || 0, args["cursor"], rows)
    else
      {:error, %Error{} = e} -> {:error, e.message}
      _ -> :ok
    end
  end

  defp started(%BroadcastRun{status: "scheduled"} = r) do
    {n, _} =
      Repo.update_all(from(x in BroadcastRun, where: x.id == ^r.id and x.status == "scheduled"),
        set: [status: "sending", updated_at: Engine.now()]
      )

    r = %{r | status: "sending"}
    if n == 1, do: event("broadcast.run_started", r)
    r
  end

  defp started(r), do: r

  # the next page in (slot_at, user_id) order after `cursor`: `[{usr, variant, slot_ms}]`
  defp due_page(r, st, phase, cursor) do
    d = Ket.Analytics.dialect()
    [slot, user] = cursor || [-1, "00000000-0000-0000-0000-000000000000"]
    slot_ms = d.to_unix_ms("slot_at")

    sql = """
    SELECT #{d.str("user_id")}, variant, #{slot_ms} FROM #{d.final("#{st.ctx.database}.#{@table}")}
    WHERE env_id = {env:UUID} AND run_id = {run:UUID} AND phase = {phase:String}
      AND #{d.tuple_gt([slot_ms, "user_id"], ["{cs:Int64}", "{cu:UUID}"])}
    ORDER BY slot_at, user_id LIMIT #{page_size(r)}
    """

    params = %{
      "env" => st.ctx.env_id,
      "run" => Audience.uuid!(r.id, "bcr"),
      "phase" => phase,
      "cs" => slot,
      "cu" => user
    }

    with {:ok, rows} <- Audience.query(st, sql, params),
         do: {:ok, for([u, v, ms] <- rows, do: {u, v, int(ms)})}
  end

  defp next_page(r, phase, epoch, seq, cursor, rows) do
    now_ms = DateTime.to_unix(Engine.now(), :millisecond)
    {due, later} = Enum.split_with(rows, fn {_, _, ms} -> ms <= now_ms end)

    with :ok <- chunk_job(r, phase, epoch, seq, due) do
      cursor =
        case List.last(due) do
          {u, _, ms} -> [ms, u]
          nil -> cursor
        end

      cond do
        later != [] ->
          {_, _, ms} = hd(later)
          continue(r, phase, epoch, cursor, seq, later_at(r, length(due), ms))

        length(rows) == page_size(r) ->
          continue(r, phase, epoch, cursor, seq, throttled(r, length(due)))

        true ->
          finish_phase(r, phase)
      end
    end
  end

  defp continue(r, phase, epoch, cursor, seq, at) do
    case send_job(r, phase, epoch, cursor, at, seq + 1) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e.message}
    end
  end

  # the next slot, or later when the throttle has not yet passed this page's `n` sends
  defp later_at(r, n, slot_ms) do
    slot = DateTime.from_unix!(slot_ms, :millisecond)
    throttle = throttled(r, n)
    if DateTime.compare(slot, throttle) == :gt, do: slot, else: throttle
  end

  # a page (one chunk) holds at most a minute of the throttle, so a chunk never bursts past the rate
  defp page_size(r) do
    case get_in(r.config, ["schedule", "throttle_per_min"]) do
      t when is_integer(t) and t > 0 -> min(t, @page)
      _ -> @page
    end
  end

  # the next page waits for the throttle (`schedule.throttle_per_min`) to pass `n` sends
  defp throttled(r, n) do
    case get_in(r.config, ["schedule", "throttle_per_min"]) do
      t when is_integer(t) and t > 0 -> DateTime.add(Engine.now(), ceil(n * 60 / t), :second)
      _ -> Engine.now()
    end
  end

  defp chunk_job(_r, _phase, _epoch, _seq, []), do: :ok

  defp chunk_job(r, phase, epoch, seq, due) do
    args = %{
      "run_id" => r.id,
      "phase" => phase,
      "epoch" => epoch,
      "seq" => seq,
      "users" => for({u, v, _} <- due, do: [Audience.usr(u), v])
    }

    case Oban.insert(BroadcastRunChunk.new(args)) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "the broadcast chunk could not be queued"}
    end
  end

  # the phase is out: the test waits for its decision, the rest completes the run
  defp finish_phase(r, "test") do
    now = Engine.now()

    at =
      DateTime.add(now, get_in(r.config, ["ab", "decide_after_ms"]) || 14_400_000, :millisecond)

    Repo.transact_write(fn ->
      case Repo.update_all(
             from(x in BroadcastRun, where: x.id == ^r.id and x.status == "sending"),
             set: [status: "deciding", test_sent_at: now, decide_at: at, updated_at: now]
           ) do
        {1, _} ->
          Oban.insert(BroadcastDecide.new(%{"run_id" => r.id, "check" => 0}, scheduled_at: at))

        _ ->
          {:ok, :stale}
      end
    end)
    |> ok()
  end

  defp finish_phase(r, _phase) do
    now = Engine.now()

    {n, _} =
      Repo.update_all(from(x in BroadcastRun, where: x.id == ^r.id and x.status == "sending"),
        set: [status: "completed", completed_at: now, updated_at: now]
      )

    if n == 1, do: event("broadcast.run_completed", %{r | status: "completed", completed_at: now})
    :ok
  end

  defp ok({:ok, _}), do: :ok
  defp ok({:error, e}), do: {:error, inspect(e)}

  @doc """
  One `BroadcastRunChunk` job: sends `users` (`[[usr_, variant]]`, the remainder's variant is the winner) through the
  `send_broadcast` node. A paused run snoozes the chunk; a stopped one drops it.
  """
  @spec chunk(map()) :: :ok | {:snooze, pos_integer()} | {:error, String.t()}
  def chunk(%{"run_id" => id, "users" => users} = args) do
    with %BroadcastRun{} = r <- Repo.get(BroadcastRun, id),
         {:go, r} <- go(r),
         %Journey{} = j <- Repo.get(Journey, r.journey_id),
         # a cancel after the last page was queued (run already `completed`) still stops its pending chunks
         true <- r.run > j.cancelled_run,
         %JourneyVersion{} = v <-
           Repo.get_by(JourneyVersion, journey_id: j.id, version: r.version) do
      send_users(r, j, v, args["phase"], users)
    else
      {:snooze, s} -> {:snooze, s}
      _ -> :ok
    end
  end

  defp go(%BroadcastRun{status: "paused"}), do: {:snooze, 60}
  # a completed run has every chunk queued; they still send
  defp go(%BroadcastRun{status: s} = r)
       when s in ~w(sending deciding waiting_for_winner completed),
       do: {:go, r}

  defp go(_), do: :stop

  defp send_users(r, j, v, phase, users) do
    now = Engine.now()
    v = %{v | compiled: Map.put(v.compiled, "broadcast", r.config)}
    node_id = v.compiled["start"]
    node = v.compiled["nodes"][node_id]
    ids = Enum.map(users, &hd/1)
    lists = Broadcasts.list_attrs(r.env_id, r.config["audience"], ids)

    Enum.each(users, fn [u, variant] ->
      key = if phase == "remainder", do: r.winner, else: variant

      s = %{
        e: %{
          id: r.id,
          env_id: r.env_id,
          journey_id: j.id,
          user_id: u,
          app_user_id: nil,
          version: r.version,
          step_seq: 0,
          vars: if(lists[u], do: %{"$list" => lists[u]}, else: %{}),
          event: nil,
          test: false,
          test_to: nil
        },
        j: j,
        v: v,
        node_id: node_id,
        now: now,
        args: %{},
        variant: key,
        key_base: r.id <> "." <> u,
        run_id: r.id
      }

      Nodes.execute(node, s)
    end)
  end

  # --- decide -------------------------------------------------------------------------------------------------------

  @doc "One `BroadcastDecide` job: args `run_id`, `check` (re-checks so far)."
  @spec decide(map()) :: :ok | {:error, String.t()}
  def decide(%{"run_id" => id} = args) do
    with %BroadcastRun{status: "deciding"} = r <- Repo.get(BroadcastRun, id),
         {:ok, outcomes} <- Outcomes.fetch(r) do
      ab = r.config["ab"]
      keys = Enum.map(r.config["variants"], & &1["key"])
      now = Engine.now()

      deadline =
        DateTime.add(r.test_sent_at || now, 3 * (ab["decide_after_ms"] || 0), :millisecond)

      deadline? = DateTime.compare(now, deadline) != :lt
      decision = &Map.put(&1, "at", DateTime.to_iso8601(now))

      case Decide.decide(ab, keys, outcomes, deadline?) do
        {:winner, key, reason, d} ->
          set_winner(r, key, reason, decision.(d)) |> result()

        {:wait, d} ->
          recheck(r, decision.(d), args["check"] || 0)

        {:manual, d} ->
          waiting(r, decision.(d))
      end
    else
      {:error, %Error{} = e} -> {:error, e.message}
      _ -> :ok
    end
  end

  defp result({:ok, _}), do: :ok
  defp result({:error, %Error{} = e}), do: {:error, e.message}
  defp result({:error, e}), do: {:error, inspect(e)}

  defp recheck(r, d, n) do
    at = DateTime.add(Engine.now(), @recheck_s, :second)
    Repo.update_all(from(x in BroadcastRun, where: x.id == ^r.id), set: [decision: d])

    case Oban.insert(BroadcastDecide.new(%{"run_id" => r.id, "check" => n + 1}, scheduled_at: at)) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "the decision re-check could not be queued"}
    end
  end

  defp waiting(r, d) do
    Repo.update_all(from(x in BroadcastRun, where: x.id == ^r.id and x.status == "deciding"),
      set: [status: "waiting_for_winner", decision: d, updated_at: Engine.now()]
    )

    Logger.info("broadcasts: run #{r.id} waits for a manual winner")
    :ok
  end

  # the winner goes on the run and the remainder starts (when it has recipients)
  defp set_winner(r, key, reason, d) do
    now = Engine.now()
    remainder = get_in(r.counts, ["phases", "remainder"]) || 0
    status = if remainder > 0, do: "sending", else: "completed"

    Repo.transact_write(fn ->
      case Repo.update_all(
             from(x in BroadcastRun,
               where: x.id == ^r.id and x.status in ["deciding", "waiting_for_winner"]
             ),
             set: [
               status: status,
               winner: key,
               winner_reason: reason,
               decision: d,
               completed_at: if(status == "completed", do: now),
               updated_at: now
             ]
           ) do
        {1, _} ->
          winner_events(Repo.get!(BroadcastRun, r.id), remainder, now)

        _ ->
          {:error,
           Error.new(:conflict, "the run's winner is already chosen", %{status: r.status})}
      end
    end)
  end

  defp winner_events(r, remainder, now) do
    event("broadcast.winner_selected", r)

    if remainder > 0 do
      start_remainder(r, now)
    else
      event("broadcast.run_completed", r)
      {:ok, r}
    end
  end

  defp start_remainder(r, now) do
    with {:ok, _} <- send_job(r, "remainder", (r.progress["epoch"] || 0) + 1, nil, now),
         do: {:ok, r}
  end

  # --- controls -----------------------------------------------------------------------------------------------------

  @doc "The run `ref` (`bcr_` id; nil: the broadcast's latest run) of broadcast `j`."
  @spec get(Journey.t(), String.t() | nil) :: {:ok, BroadcastRun.t()} | {:error, Error.t()}
  def get(j, nil) do
    case Repo.one(
           from(r in BroadcastRun,
             where: r.journey_id == ^j.id,
             order_by: [desc: r.run],
             limit: 1
           )
         ) do
      nil -> {:error, Error.new(:not_found, "the broadcast has no runs yet")}
      r -> {:ok, r}
    end
  end

  def get(j, ref) do
    case Ket.ID.decode(ref, "bcr") do
      {:ok, _} ->
        case Repo.one(from(r in BroadcastRun, where: r.id == ^ref and r.journey_id == ^j.id)) do
          nil -> {:error, Error.new(:not_found, "run not found", %{field: "run"})}
          r -> {:ok, r}
        end

      _ ->
        {:error, Error.new(:invalid_input, "run must be a bcr_ id", %{field: "run"})}
    end
  end

  @doc "Pauses a live run: no new pages or chunks until `resume/1`. `{:ok, run}`."
  @spec pause(BroadcastRun.t()) :: {:ok, BroadcastRun.t()} | {:error, Error.t()}
  def pause(%BroadcastRun{status: s} = r) when s in @live do
    case Repo.update_all(from(x in BroadcastRun, where: x.id == ^r.id and x.status == ^s),
           set: [status: "paused", paused_from: s, updated_at: Engine.now()]
         ) do
      {1, _} -> {:ok, Repo.get!(BroadcastRun, r.id)}
      _ -> {:error, Error.new(:conflict, "the run changed; read it again")}
    end
  end

  def pause(r),
    do: {:error, Error.new(:conflict, "a #{r.status} run cannot be paused", %{status: r.status})}

  @doc "Resumes a paused run where it stopped (a new send epoch; a pending decision is re-checked). `{:ok, run}`."
  @spec resume(BroadcastRun.t()) :: {:ok, BroadcastRun.t()} | {:error, Error.t()}
  def resume(%BroadcastRun{status: "paused"} = r) do
    now = Engine.now()
    to = r.paused_from || "sending"

    Repo.transact_write(fn ->
      case Repo.update_all(from(x in BroadcastRun, where: x.id == ^r.id and x.status == "paused"),
             set: [status: to, paused_from: nil, updated_at: now]
           ) do
        {1, _} -> restart(Repo.get!(BroadcastRun, r.id), now)
        _ -> {:error, Error.new(:conflict, "the run changed; read it again")}
      end
    end)
    |> case do
      {:ok, _} -> {:ok, Repo.get!(BroadcastRun, r.id)}
      e -> e
    end
  end

  def resume(r),
    do: {:error, Error.new(:conflict, "only a paused run resumes", %{status: r.status})}

  defp restart(%{status: s} = r, now) when s in ~w(scheduled sending) do
    p = r.progress
    at = if s == "scheduled" and DateTime.compare(r.at, now) == :gt, do: r.at, else: now
    send_job(r, p["phase"] || first_phase(r.config), (p["epoch"] || 0) + 1, p["cursor"], at)
  end

  defp restart(%{status: "deciding"} = r, now) do
    at = if r.decide_at && DateTime.compare(r.decide_at, now) == :gt, do: r.decide_at, else: now

    Oban.insert(
      BroadcastDecide.new(%{"run_id" => r.id, "check" => 0, "resumed" => true}, scheduled_at: at)
    )
  end

  defp restart(_r, _now), do: {:ok, :waiting}

  @doc """
  Picks the winner of a `test_then_winner` run by hand (before the remainder starts) and starts the remainder.
  `{:ok, run}`.
  """
  @spec select_winner(BroadcastRun.t(), String.t(), String.t() | nil) ::
          {:ok, BroadcastRun.t()} | {:error, Error.t()}
  def select_winner(r, key, by) do
    cond do
      get_in(r.config, ["ab", "mode"]) != "test_then_winner" ->
        {:error,
         Error.new(:conflict, "the run has no A/B test (ab.mode is not test_then_winner)")}

      not Enum.any?(r.config["variants"], &(&1["key"] == key)) ->
        {:error, Error.new(:invalid_input, "no variant #{inspect(key)}", %{field: "variant"})}

      r.status not in ~w(deciding waiting_for_winner) ->
        {:error,
         Error.new(
           :conflict,
           "a winner can be picked while the run decides (it is #{r.status})",
           %{
             status: r.status
           }
         )}

      true ->
        d =
          (r.decision || %{})
          |> Map.merge(%{"reason" => "picked by hand", "picked_by" => by})
          |> Map.put("at", DateTime.to_iso8601(Engine.now()))

        set_winner(r, key, "manual", d)
    end
  end

  @doc """
  Marks run `id` `failed` with `error` (the plan or send job gave up after its last attempt) and queues
  `broadcast.run_failed`; a run that is already over stays as it is.
  """
  @spec fail(String.t(), String.t()) :: :ok
  def fail(id, error) do
    now = Engine.now()

    Repo.transact_write(fn ->
      case Repo.update_all(
             from(x in BroadcastRun,
               where:
                 x.id == ^id and x.status not in ["completed", "cancelled", "failed", "empty"]
             ),
             set: [status: "failed", error: String.slice(error, 0, 1000), updated_at: now]
           ) do
        {1, _} -> {:ok, event("broadcast.run_failed", Repo.get!(BroadcastRun, id))}
        _ -> {:ok, :done}
      end
    end)

    :ok
  end

  @doc "Cancels every unfinished run of broadcast `jid` (inside `Ket.Messaging.Broadcasts.cancel/2`)."
  @spec cancel_all(String.t(), DateTime.t()) :: non_neg_integer()
  def cancel_all(jid, now) do
    {n, _} =
      Repo.update_all(
        from(x in BroadcastRun,
          where:
            x.journey_id == ^jid and x.status not in ["completed", "cancelled", "failed", "empty"]
        ),
        set: [status: "cancelled", cancelled_at: now, updated_at: now]
      )

    n
  end

  # --- reads --------------------------------------------------------------------------------------------------------

  @doc "A page of broadcast `j`'s runs, newest first."
  @spec page(Journey.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(j, opts) do
    from(r in BroadcastRun, where: r.journey_id == ^j.id)
    |> Repo.Page.query([desc: :run], opts[:limit], opts[:after])
  end

  @doc """
  A page of run `r`'s recipients (by `usr_` id after `after`, filters `phase`, `variant`): `{:ok, %{recipients,
  next}}`, each `%{user_id, phase, variant, slot_at, deliveries: [%{delivery_id, channel, status, reason}]}`.
  """
  @spec recipients(BroadcastRun.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def recipients(r, filters, opts) do
    d = Ket.Analytics.dialect()
    n = min(max(opts[:limit] || 50, 1), 200)

    with {:ok, st} <- Audience.st(r.env_id, []),
         {:ok, after_uuid} <- after_uuid(opts[:after]) do
      {where, params} =
        Enum.reduce([phase: filters[:phase], variant: filters[:variant]], {"", %{}}, fn
          {_, nil}, acc -> acc
          {k, v}, {w, p} -> {w <> " AND #{k} = {#{k}:String}", Map.put(p, "#{k}", v)}
        end)

      sql = """
      SELECT #{d.str("user_id")}, phase, variant, #{d.to_unix_ms("slot_at")}
      FROM #{d.final("#{st.ctx.database}.#{@table}")}
      WHERE env_id = {env:UUID} AND run_id = {run:UUID} AND user_id > {after:UUID}#{where}
      ORDER BY user_id LIMIT #{n}
      """

      params =
        Map.merge(params, %{
          "env" => st.ctx.env_id,
          "run" => Audience.uuid!(r.id, "bcr"),
          "after" => after_uuid
        })

      with {:ok, rows} <- Audience.query(st, sql, params), do: {:ok, recipient_page(r, rows, n)}
    end
  end

  defp recipient_page(r, rows, n) do
    rows = for [u, p, v, ms] <- rows, do: {Audience.usr(u), p, v, int(ms)}
    sends = deliveries(r, Enum.map(rows, &elem(&1, 0)))

    recipients =
      for {u, p, v, ms} <- rows do
        %{
          user_id: u,
          phase: p,
          variant: if(v == "" and p == "remainder", do: r.winner, else: v),
          slot_at: DateTime.from_unix!(ms, :millisecond),
          deliveries: Map.get(sends, u, [])
        }
      end

    %{recipients: recipients, next: if(length(rows) == n, do: elem(List.last(rows), 0))}
  end

  defp deliveries(_r, []), do: %{}

  defp deliveries(r, users) do
    from(x in Delivery,
      where: x.run_id == ^r.id and x.user_id in ^users,
      order_by: x.id,
      select:
        {x.user_id, %{delivery_id: x.id, channel: x.channel, status: x.status, reason: x.reason}}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp after_uuid(nil), do: {:ok, "00000000-0000-0000-0000-000000000000"}

  defp after_uuid(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, b} -> Ecto.UUID.load(b)
      :error -> {:error, Error.new(:invalid_input, "after must be a usr_ id", %{field: "after"})}
    end
  end

  @doc """
  The `data.object` of a `broadcast.*` webhook event about run `r` (22 §6.3): the broadcast's id, key and name and the
  run's view.
  """
  @spec event_object(BroadcastRun.t()) :: map()
  def event_object(%BroadcastRun{} = r) do
    j =
      Repo.one(
        from(j in Journey, where: j.id == ^r.journey_id, select: %{key: j.key, name: j.name})
      )

    %{
      broadcast_id: r.journey_id,
      key: j && j.key,
      name: j && j.name,
      run: view(r)
    }
  end

  # queued with the change (callers run inside its transaction where there is one)
  defp event(type, r) do
    Ket.Webhooks.enqueue(type, r.env_id, @system, event_object(r))
  end

  @doc "The JSON view of a run."
  @spec view(BroadcastRun.t()) :: map()
  def view(%BroadcastRun{} = r),
    do: %{
      id: r.id,
      run: r.run,
      version: r.version,
      status: r.status,
      paused_from: r.paused_from,
      at: r.at,
      mode: get_in(r.config, ["ab", "mode"]),
      counts: r.counts,
      phase: if(r.status in ~w(sending paused), do: r.progress["phase"]),
      winner: r.winner,
      winner_reason: r.winner_reason,
      decision: r.decision,
      error: r.error,
      planned_at: r.planned_at,
      test_sent_at: r.test_sent_at,
      decide_at: r.decide_at,
      completed_at: r.completed_at,
      cancelled_at: r.cancelled_at,
      created_at: r.inserted_at
    }

  defp bin(id, prefix) do
    {:ok, b} = Ket.ID.decode(id, prefix)
    b
  end

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: trunc(n)
  defp int(n) when is_binary(n), do: String.to_integer(n)
end
