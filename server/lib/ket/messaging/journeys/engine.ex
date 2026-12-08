defmodule Ket.Messaging.Journeys.Engine do
  @moduledoc """
  The journey engine (05 §11.2): enrollment, the step job's node execution, event matches (`wait_until`, `exit_on`,
  `goal`) and the per-node record of each step.

  Every move of an enrollment is a compare-and-set on `(id, step_seq)` that also bumps `step_seq`, so a stale step
  job, a timeout that lost to the awaited event or a step re-run after a jobs node died mid-run changes nothing. A
  step runs its node's side effect first (`Ket.Messaging.Journeys.Nodes`; each one idempotent under the step key
  `sha256(journey, enrollment, node, step_seq)`: the send pipeline's dedupe key, User Store `idem`, a deterministic
  event uuid), then in one transaction moves the enrollment, inserts the next step job (scheduled for waits) and
  bumps the node's counters; after the commit it records a `$journey_step` event (`$journey`, `$journey_id`, `$node`,
  `$node_type`, `$version`, `$port`, `$status`, `$duration_ms`, `$enrollment`; a deterministic uuid, so a re-run
  stores one). A crash between the effect and the commit re-runs the effect, which replays.

  Clock and profile seams (tests, `config :ket, Ket.Messaging.Journeys`): `clock` (a 0-arity fun returning a UTC
  `DateTime`), `profiles` (`(env_id, usr_id) -> %{props, counts, cohorts}`), `emit` (`(env_id, [event]) -> any`).
  Without them: the system clock, the user's cached profile at the shard owner (props from the analytics store when
  it is not cached), and server ingest on an edge node.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Error
  alias Ket.Flags.KIR.Eval
  alias Ket.Messaging.{Enrollment, Journey, JourneyNodeCount, JourneyVersion}
  alias Ket.Messaging.Jobs.Node, as: NodeJob
  alias Ket.Messaging.Jobs.Step
  alias Ket.Messaging.Journeys.{CustomNodes, Graph, Nodes}
  alias Ket.Repo
  alias Ket.Users.Read, as: UserRead

  @live ~w(active waiting)
  @max_vars 16_384
  @max_trace 200
  @shards 8
  @profile_ms 50

  # --- seams --------------------------------------------------------------------------------------------------------

  @doc "The engine's clock (UTC)."
  @spec now() :: DateTime.t()
  def now do
    case cfg()[:clock] do
      f when is_function(f, 0) -> usec(f.())
      _ -> DateTime.utc_now()
    end
  end

  defp usec(%DateTime{microsecond: {us, _}} = at), do: %{at | microsecond: {us, 6}}

  defp cfg, do: Application.get_env(:ket, Ket.Messaging.Journeys, [])

  @doc "The recipient's profile for KEX and sends: `%{props, counts, cohorts}`."
  @spec profile(String.t(), String.t()) :: map()
  def profile(env_id, usr) do
    case cfg()[:profiles] do
      f when is_function(f, 2) ->
        Map.merge(%{props: %{}, counts: %{}, cohorts: []}, f.(env_id, usr))

      _ ->
        stored_profile(env_id, usr)
    end
  end

  defp stored_profile(env_id, usr) do
    case Ket.Shard.user_profile(env_id, usr, timeout: @profile_ms) do
      {:ok, %{} = p} ->
        %{
          props: Map.get(p, :props) || %{},
          counts: Map.get(p, :event_counts) || %{},
          cohorts: Map.get(p, :cohorts) || []
        }

      _ ->
        %{props: analytics_props(env_id, usr), counts: %{}, cohorts: []}
    end
  rescue
    _ -> %{props: %{}, counts: %{}, cohorts: []}
  catch
    :exit, _ -> %{props: %{}, counts: %{}, cohorts: []}
  end

  defp analytics_props(env_id, usr) do
    case UserRead.get(env_id, usr, op: "journeys") do
      {:ok, p} -> p[:properties] || %{}
      _ -> %{}
    end
  end

  # --- KEX --------------------------------------------------------------------------------------------------------

  @doc """
  Evaluates a journey KEX condition for an enrollment-like `who` (`user_id`, `app_user_id`, `vars`, `event`)
  against the server context (profile props, counts, cohorts, the User Store, `vars.*`, `nodes.*`, `event.*`). A
  condition that does not compile or errors is false.
  """
  @spec matches?(String.t() | nil, String.t(), map(), map() | nil) :: boolean()
  def matches?(nil, _env_id, _who, _profile), do: true

  def matches?(src, env_id, who, profile) do
    with {:ok, loaded} <- Graph.kex(src),
         ctx = kex_ctx(env_id, who, profile || profile(env_id, who.user_id)),
         {:ok, true} <-
           Eval.eval_condition(loaded, ctx,
             now: DateTime.to_unix(now(), :millisecond),
             unit: who.user_id
           ) do
      true
    else
      _ -> false
    end
  end

  defp kex_ctx(env_id, who, p) do
    kv =
      case Ket.UserKV.list(env_id, who.user_id) do
        {:ok, entries} -> Map.new(entries, &{&1.key, &1.value})
        _ -> %{}
      end

    vars = who[:vars] || %{}

    %{
      "user" => %{
        "id" => who.user_id,
        "appId" => who[:app_user_id],
        "props" => p.props,
        "counts" => p.counts,
        "cohorts" => p.cohorts,
        "kv" => kv
      },
      "vars" => vars,
      "nodes" => vars["nodes"] || %{},
      "event" => who[:event]
    }
  end

  # --- enroll -------------------------------------------------------------------------------------------------------

  @doc """
  Enrolls `who` (`%{user_id, app_user_id}`) into `journey` at version `v` after the entry rules (05 §11.1 `entry`:
  consent, audience KEX, reentry, concurrency). `opts`: `vars`, `event` (`%{"name", "ts", "props"}`), `id` (a
  deterministic `enr_` id: a re-delivered trigger event enrolls once), `test` / `test_to` (test mode: entry rules
  skipped, waits compressed, email to `test_to`). `{:ok, %{status, enrollment_id, reason}}`, status `enrolled`,
  `already_enrolled` or `ineligible`.
  """
  @spec enroll(Journey.t(), JourneyVersion.t(), map(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def enroll(%Journey{} = j, %JourneyVersion{} = v, who, opts \\ []) do
    vars = Map.merge(get_in(opts, [:event, "props"]) || %{}, opts[:vars] || %{})

    who = Map.merge(who, %{vars: vars, event: opts[:event]})

    with :ok <- vars_size(vars),
         :ok <- gate(j, v, who, opts) do
      insert(j, v, who, opts)
    else
      {status, reason} when is_binary(status) ->
        {:ok, %{status: status, enrollment_id: nil, reason: reason}}

      {:error, _} = err ->
        err
    end
  end

  # test runs skip the entry rules
  defp gate(j, v, who, opts), do: if(opts[:test], do: :ok, else: admit(j, v, who))

  defp vars_size(vars) do
    if byte_size(Jason.encode!(vars)) <= @max_vars,
      do: :ok,
      else: {:error, Error.new(:invalid_input, "vars exceed 16 KB", %{field: "vars"})}
  end

  defp admit(j, v, who) do
    entry = v.compiled["entry"] || %{}
    p = profile(j.env_id, who.user_id)

    cond do
      entry["consent_purpose"] == "marketing" and p.props["$marketing_opt_out"] == true ->
        {"ineligible", "consent"}

      not matches?(entry["audience"], j.env_id, who, p) ->
        {"ineligible", "audience"}

      true ->
        reentry(j, who, entry)
    end
  end

  defp reentry(j, who, entry) do
    prior =
      Repo.all(
        from(e in Enrollment,
          where:
            e.env_id == ^j.env_id and e.user_id == ^who.user_id and e.journey_id == ^j.id and
              e.test == false,
          select: {e.state, e.inserted_at}
        )
      )

    live = Enum.count(prior, fn {s, _} -> s in @live end)
    reentry_rule(entry["reentry"] || "never", prior, live, entry["max_concurrent_per_user"] || 1)
  end

  defp reentry_rule("never", [_ | _], _live, _max), do: {"already_enrolled", "reentry"}

  defp reentry_rule(_rule, _prior, live, max) when live >= max,
    do: {"already_enrolled", "concurrency"}

  defp reentry_rule(%{"cooldown_ms" => ms}, prior, _live, _max), do: cooldown(prior, ms)
  defp reentry_rule(_rule, _prior, _live, _max), do: :ok

  defp cooldown(prior, ms) do
    since = DateTime.add(now(), -ms, :millisecond)

    if Enum.any?(prior, fn {_, at} -> DateTime.compare(at, since) == :gt end),
      do: {"ineligible", "cooldown"},
      else: :ok
  end

  defp insert(j, v, who, opts) do
    at = now()
    start = v.compiled["start"]

    row = %{
      id: opts[:id] || Ket.ID.generate("enr"),
      env_id: j.env_id,
      journey_id: j.id,
      version: v.version,
      user_id: who.user_id,
      app_user_id: who[:app_user_id],
      node: start,
      step_seq: 0,
      state: "active",
      vars: who.vars,
      event: opts[:event],
      test: opts[:test] == true,
      test_to: opts[:test_to],
      trace: if(opts[:test], do: []),
      inserted_at: at,
      updated_at: at
    }

    Repo.transact_write(fn ->
      with :ok <- recheck(j, v, who, opts),
           {1, _} <- Repo.insert_all(Enrollment, [row], on_conflict: :nothing) do
        enrolled(row.id, start)
      else
        {0, _} ->
          {:ok, %{status: "already_enrolled", enrollment_id: row.id, reason: "duplicate"}}

        {status, reason} ->
          {:ok, %{status: status, enrollment_id: nil, reason: reason}}
      end
    end)
  end

  # the reentry rules again under a per-(journey, user) lock: two concurrent triggers cannot both pass the read in
  # `admit/3` and enroll twice (SQLite: `transact_write` is IMMEDIATE, writers are already serialized)
  defp recheck(j, v, who, opts) do
    cond do
      opts[:test] ->
        :ok

      Repo.dialect() == :postgres ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
          "ket.journeys:" <> j.id <> ":" <> who.user_id
        ])

        reentry(j, who, v.compiled["entry"] || %{})

      true ->
        reentry(j, who, v.compiled["entry"] || %{})
    end
  end

  defp enrolled(id, start) do
    with :ok <- job(id, start, 0, nil),
         do: {:ok, %{status: "enrolled", enrollment_id: id, reason: nil}}
  end

  defp job(id, node, seq, at, extra \\ %{}) do
    args = Map.merge(%{"enrollment_id" => id, "node" => node, "step_seq" => seq}, extra)
    job = if at, do: Step.new(args, scheduled_at: at), else: Step.new(args)

    case Oban.insert(job) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, Error.new(:unavailable, "the journey step could not be queued")}
    end
  end

  # --- step ---------------------------------------------------------------------------------------------------------

  @doc """
  Runs one step job (`Ket.Messaging.Jobs.Step`): `args` `enrollment_id`, `node`, `step_seq` and, for a `wait_until`
  timeout, `timeout`. A no-op unless the enrollment is live at that node and `step_seq`.
  """
  @spec step(map()) :: :ok
  def step(%{"enrollment_id" => id, "node" => node, "step_seq" => seq} = args) do
    with %Enrollment{node: ^node, step_seq: ^seq, state: s} = e when s in @live <-
           Repo.get(Enrollment, id),
         %JourneyVersion{} = v <-
           Repo.get_by(JourneyVersion, journey_id: e.journey_id, version: e.version),
         %Journey{} = j <- Repo.get(Journey, e.journey_id) do
      cond do
        args["watchdog"] ->
          watchdog(e, j, v, node)

        j.status == "archived" or j.deleted_at != nil ->
          finish(e, j, v, node, "exited", "archived")

        j.status == "paused" and not e.test ->
          park(e, args)

        true ->
          run(e, j, v, node, args)
      end
    else
      _ -> :ok
    end
  end

  # a durable node whose job never finished (discarded after a crash or a lost last attempt) takes the error route
  defp watchdog(e, j, v, node_id) do
    if e.waiting_for == "node:" <> node_id do
      n = v.compiled["nodes"][node_id]
      msg = "the node did not finish within its attempts"
      result = CustomNodes.error(n, node_id, e, "node_timeout", msg, %{})
      apply_result(e, j, v, node_id, n, result, %{at: now(), ms: 0})
    else
      :ok
    end
  end

  # a paused journey holds the enrollment where it is; `resume` re-queues the parked job
  defp park(e, args) do
    parked = Map.take(args, ~w(node step_seq timeout))

    Repo.update_all(
      from(x in Enrollment, where: x.id == ^e.id and x.step_seq == ^e.step_seq),
      set: [
        state: "waiting",
        waiting_for: "$resume",
        vars: Map.put(e.vars, "$resume", parked),
        updated_at: now()
      ]
    )

    :ok
  end

  @doc "Re-queues the parked step of `e` (after `resume` / `archive`)."
  @spec unpark(Enrollment.t()) :: :ok | {:error, Error.t()}
  def unpark(%Enrollment{waiting_for: "$resume"} = e) do
    p = e.vars["$resume"] || %{}

    Repo.transact_write(fn ->
      {n, _} =
        Repo.update_all(
          from(x in Enrollment,
            where: x.id == ^e.id and x.step_seq == ^e.step_seq and x.waiting_for == "$resume"
          ),
          set: [state: "active", waiting_for: nil, vars: Map.delete(e.vars, "$resume")]
        )

      requeue(n, e, p)
    end)

    :ok
  end

  def unpark(_), do: :ok

  defp requeue(1, e, p) do
    with :ok <- job(e.id, e.node, e.step_seq, nil, Map.take(p, ["timeout"])), do: {:ok, :ok}
  end

  defp requeue(_n, _e, _p), do: {:ok, :ok}

  defp run(e, j, v, node_id, args) do
    node = v.compiled["nodes"][node_id]
    t0 = System.monotonic_time(:millisecond)
    at = now()

    result =
      try do
        Nodes.execute(node, %{e: e, j: j, v: v, node_id: node_id, now: at, args: args})
      rescue
        ex ->
          Logger.warning("journey #{j.id} node #{node_id}: #{Exception.message(ex)}")
          {:error, "internal error"}
      end

    ms = System.monotonic_time(:millisecond) - t0
    apply_result(e, j, v, node_id, node, result, %{at: at, ms: ms})
  end

  @doc """
  Runs one attempt of a durable custom node (`Ket.Messaging.Jobs.Node`): a no-op unless the enrollment still waits
  on `node` at `step_seq`. A failed attempt before `max` is `{:error, reason}` (Oban retries with backoff under the
  same idempotency key); a success or the last failure moves the enrollment (the port's target, or the error
  route).
  """
  @spec node_step(map(), pos_integer(), pos_integer()) :: :ok | {:error, String.t()}
  def node_step(
        %{"enrollment_id" => id, "node" => node_id, "step_seq" => seq} = args,
        attempt,
        max
      ) do
    waiting = "node:" <> node_id

    with %Enrollment{step_seq: ^seq, state: "waiting", waiting_for: ^waiting} = e <-
           Repo.get(Enrollment, id),
         %JourneyVersion{} = v <-
           Repo.get_by(JourneyVersion, journey_id: e.journey_id, version: e.version),
         %Journey{} = j <- Repo.get(Journey, e.journey_id) do
      if j.status == "archived" or j.deleted_at != nil,
        do: finish(e, j, v, node_id, "exited", "archived"),
        else: node_attempt(e, j, v, node_id, args["input"] || %{}, {attempt, max})
    else
      _ -> :ok
    end
  end

  defp node_attempt(e, j, v, node_id, input, {attempt, max}) do
    node = v.compiled["nodes"][node_id]
    t0 = System.monotonic_time(:millisecond)
    at = now()
    # the step that queued the job is step_seq - 1: the handler's idempotency key stays the step's
    outcome = CustomNodes.invoke(%{e | step_seq: e.step_seq - 1}, j, node, node_id, input)
    ms = System.monotonic_time(:millisecond) - t0

    case outcome do
      {:error, _code, msg} when attempt < max ->
        {:error, msg}

      _ ->
        result = CustomNodes.result(outcome, node, node_id, e, input)
        detail_result = with_attempt(result, attempt)
        apply_result(e, j, v, node_id, node, detail_result, %{at: at, ms: ms})
    end
  end

  defp with_attempt({:next, port, target, changes}, attempt),
    do:
      {:next, port, target,
       Map.update(changes, :detail, %{"attempt" => attempt}, &Map.put(&1, "attempt", attempt))}

  defp with_attempt({:error, reason, detail}, attempt),
    do: {:error, reason, Map.put(detail, "attempt", attempt)}

  # result -> {set fields, next job, port, status}
  defp apply_result(e, j, v, node_id, node, result, m) do
    seq = e.step_seq + 1

    {fields, next, port, status, detail} = transition(e, v, node_id, node, result)
    fields = Keyword.merge([step_seq: seq, updated_at: m.at], fields)
    entry = trace_entry(node_id, node, port, status, m, detail)
    fields = if e.test, do: Keyword.put(fields, :trace, trace(e, entry)), else: fields

    case commit(e, fields, next, {j.id, v.version, node_id, port, status}) do
      :advanced -> emit_step(e, j, node_id, node, port, status, m.ms)
      :stale -> :ok
    end

    :ok
  end

  defp transition(e, _v, _node_id, _node, {:next, port, target, changes}),
    do: advance(e, target, port, changes)

  defp transition(_e, _v, _node_id, _node, w) when elem(w, 0) == :wait, do: wait(w)

  defp transition(_e, _v, node_id, _node, {:await, event, timeout_at}),
    do: await(node_id, event, timeout_at)

  defp transition(_e, _v, _node_id, _node, {:done, state, port}),
    do: {[state: state], nil, port, "ok", %{}}

  defp transition(e, _v, node_id, node, {:durable, input}), do: durable(e, node_id, node, input)
  defp transition(_e, v, _node_id, _node, {:error, reason}), do: failure(v, reason)

  defp transition(_e, v, _node_id, _node, {:error, reason, detail}),
    do: failure(v, reason, detail)

  # next job: {node, scheduled_at | nil, extra args}, at the new step_seq
  defp advance(e, nil, port, changes),
    do: {[state: "completed", vars: vars(e, changes)], nil, port, "ok", changes[:detail] || %{}}

  defp advance(e, target, port, changes),
    do:
      {[node: target, state: "active", waiting_for: nil, vars: vars(e, changes)],
       {target, nil, %{}}, port, "ok", changes[:detail] || %{}}

  defp vars(_e, %{vars: v}) when is_map(v), do: v
  defp vars(e, _), do: e.vars

  # {:wait, target, until, port} or with the next job's extra args
  defp wait({:wait, target, until, port}), do: wait({:wait, target, until, port, %{}})
  defp wait({:wait, nil, _until, port, _extra}), do: {[state: "completed"], nil, port, "ok", %{}}

  defp wait({:wait, target, until, port, extra}),
    do:
      {[node: target, state: "waiting", next_at: until], {target, until, extra}, port, "ok", %{}}

  # the wait_until node stays current at step_seq + 1; its timeout job has the same step_seq
  defp await(node_id, event, timeout_at),
    do:
      {[state: "waiting", waiting_for: event, next_at: timeout_at],
       {node_id, timeout_at, %{"timeout" => true}}, "waiting", "ok", %{}}

  defp failure(v, reason, detail \\ %{}) do
    state = if v.compiled["on_error"] == "exit", do: "exited", else: "failed"
    {[state: state, waiting_for: nil], nil, "error", "error", Map.put(detail, "error", reason)}
  end

  # a durable custom node: the enrollment waits on its own job (05 §11.1.1), at the new step_seq
  defp durable(e, node_id, node, input) do
    args = %{
      "enrollment_id" => e.id,
      "node" => node_id,
      "step_seq" => e.step_seq + 1,
      "input" => input,
      "timeout_ms" => node["timeout_ms"]
    }

    attempts = node["max_attempts"] || 3

    deadline =
      DateTime.add(now(), NodeJob.deadline_ms(attempts, node["timeout_ms"]), :millisecond)

    {[state: "waiting", waiting_for: "node:" <> node_id, next_at: deadline],
     {:node_job, args, attempts, deadline}, "waiting", "ok", %{"input" => input}}
  end

  defp finish(e, j, v, node_id, state, reason) do
    m = %{at: now(), ms: 0}

    commit(
      e,
      [step_seq: e.step_seq + 1, state: state, waiting_for: nil, updated_at: m.at],
      nil,
      {j.id, v.version, node_id, reason, "ok"}
    )

    :ok
  end

  defp commit(e, fields, next, {jid, ver, node_id, port, status}) do
    Repo.transact_write(fn ->
      {n, _} =
        Repo.update_all(
          from(x in Enrollment, where: x.id == ^e.id and x.step_seq == ^e.step_seq),
          set: fields
        )

      with 1 <- n,
           :ok <- next_job(e.id, next, fields[:step_seq]),
           :ok <- bump(jid, ver, node_id, "", status, e.id),
           :ok <- bump(jid, ver, node_id, port || "", status, e.id) do
        {:ok, :advanced}
      else
        0 -> {:ok, :stale}
        {:error, _} = err -> err
      end
    end)
    |> case do
      {:ok, r} ->
        r

      {:error, err} ->
        Logger.warning("journey step of #{e.id} not committed: #{inspect(err)}")
        raise "journey step not committed"
    end
  end

  defp next_job(_id, nil, _seq), do: :ok

  # the node job plus a watchdog step at the deadline: a no-op once the node has moved the enrollment on
  defp next_job(id, {:node_job, args, attempts, deadline}, seq) do
    case Oban.insert(NodeJob.new(args, max_attempts: attempts)) do
      {:ok, _} -> job(id, args["node"], seq, deadline, %{"watchdog" => true})
      {:error, _} -> {:error, Error.new(:unavailable, "the custom node job could not be queued")}
    end
  end

  defp next_job(id, {node, at, extra}, seq), do: job(id, node, seq, at, extra)

  # per-node counters: the node's entries (port "") and the port taken
  defp bump(jid, ver, node, port, status, enr_id) do
    shard = :erlang.phash2(enr_id, @shards)

    q =
      from(c in JourneyNodeCount,
        where:
          c.journey_id == ^jid and c.version == ^ver and c.node == ^node and c.port == ^port and
            c.status == ^status and c.shard == ^shard
      )

    row = %{
      journey_id: jid,
      version: ver,
      node: node,
      port: port,
      status: status,
      shard: shard,
      count: 1
    }

    with {0, _} <- Repo.update_all(q, inc: [count: 1]),
         {0, _} <- Repo.insert_all(JourneyNodeCount, [row], on_conflict: :nothing) do
      Repo.update_all(q, inc: [count: 1])
    end

    :ok
  end

  defp trace_entry(node_id, node, port, status, m, detail),
    do:
      Map.merge(detail, %{
        "node" => node_id,
        "type" => node && node["type"],
        "port" => port,
        "status" => status,
        "at" => DateTime.to_iso8601(m.at),
        "duration_ms" => m.ms
      })

  defp trace(e, entry), do: Enum.take((e.trace || []) ++ [entry], -@max_trace)

  # --- events ---------------------------------------------------------------------------------------------------------

  @doc """
  An event matched for user `usr`: `waiting` enrollments awaiting `name` move on (`wait_until` port `event`, the
  event becomes the enrollment's `event`), `exit_on` matches exit, `goal` matches mark `goal_reached_at` (and exit
  with `goal.exit`). `idx` holds the env's watched names per journey version (`Ket.Messaging.Journeys.Triggers`).
  """
  @spec on_event(String.t(), String.t(), map(), map()) :: :ok
  def on_event(env_id, usr, ev, idx) do
    for e <- user_enrollments(env_id, usr) do
      key = {e.journey_id, e.version}

      # exits first: an exit commits step_seq + 1, so a later wait_until advance on the same `e` is stale (no-op)
      if ev["name"] in Map.get(idx.exits, key, []) and e.state in @live, do: exit(e, "exit_on")

      goal(e, Map.get(idx.goals, key), ev)

      if e.state == "waiting" and e.waiting_for == ev["name"], do: event_arrived(e, ev)
    end

    :ok
  end

  defp user_enrollments(env_id, usr),
    do:
      Repo.all(
        from(e in Enrollment,
          where:
            e.env_id == ^env_id and e.user_id == ^usr and
              (e.state in ^@live or (e.state == "completed" and is_nil(e.goal_reached_at)))
        )
      )

  defp event_arrived(e, ev) do
    with %JourneyVersion{} = v <-
           Repo.get_by(JourneyVersion, journey_id: e.journey_id, version: e.version),
         %{"type" => "wait_until"} = node <- v.compiled["nodes"][e.node] do
      m = %{at: now(), ms: 0}
      seq = e.step_seq + 1
      event = Map.take(ev, ~w(name ts props))

      {fields, next, _, _, _} = advance(e, node["next"], "event", %{})

      fields =
        Keyword.merge([step_seq: seq, updated_at: m.at, event: event, next_at: nil], fields)

      entry = trace_entry(e.node, node, "event", "ok", m, %{})
      fields = if e.test, do: Keyword.put(fields, :trace, trace(e, entry)), else: fields
      j = Repo.get(Journey, e.journey_id)

      if commit(e, fields, next, {e.journey_id, e.version, e.node, "event", "ok"}) == :advanced,
        do: emit_step(e, j, e.node, node, "event", "ok", 0)
    end

    :ok
  end

  @doc "Exits a live enrollment (`exit_on`, a goal with `exit`, `journeys.archive`)."
  @spec exit(Enrollment.t(), String.t()) :: :ok
  def exit(%Enrollment{} = e, reason) do
    commit(
      e,
      [step_seq: e.step_seq + 1, state: "exited", waiting_for: nil, updated_at: now()],
      nil,
      {e.journey_id, e.version, e.node, reason, "ok"}
    )

    :ok
  end

  defp goal(_e, nil, _ev), do: :ok

  defp goal(%Enrollment{goal_reached_at: nil} = e, %{"event" => name} = g, %{"name" => name}) do
    at = now()

    within? =
      g["within_ms"] == nil or
        DateTime.diff(at, e.inserted_at, :millisecond) <= g["within_ms"]

    if within? do
      {n, _} =
        Repo.update_all(
          from(x in Enrollment, where: x.id == ^e.id and is_nil(x.goal_reached_at)),
          set: [goal_reached_at: at]
        )

      if n == 1 and g["exit"] and e.state in @live,
        do: exit(%{e | goal_reached_at: at}, "goal")
    end

    :ok
  end

  defp goal(_e, _g, _ev), do: :ok

  # --- $journey_step ---------------------------------------------------------------------------------------------

  defp emit_step(%Enrollment{test: true}, _j, _node_id, _node, _port, _status, _ms), do: :ok
  defp emit_step(%Enrollment{app_user_id: nil}, _j, _node_id, _node, _port, _status, _ms), do: :ok

  defp emit_step(e, j, node_id, node, port, status, ms) do
    props =
      %{
        "$journey" => j.key,
        "$journey_id" => j.id,
        "$node" => node_id,
        "$node_type" => node && node["type"],
        "$version" => e.version,
        "$port" => port,
        "$status" => status,
        "$duration_ms" => ms,
        "$enrollment" => e.id
      }

    event = %{
      "event" => "$journey_step",
      "uuid" => uuid([e.id, node_id, Integer.to_string(e.step_seq)]),
      "ts" => DateTime.to_unix(now(), :millisecond),
      "app_user_id" => e.app_user_id,
      "properties" => props
    }

    emit(e.env_id, [event])
  end

  @doc "Appends server-built events (`$journey_step`, `event.track` actions)."
  @spec emit(String.t(), [map()]) :: :ok
  def emit(env_id, events) do
    case cfg()[:emit] do
      f when is_function(f, 2) -> f.(env_id, events)
      _ -> append(env_id, events)
    end

    :ok
  rescue
    e -> Logger.warning("journeys: events not emitted (#{Exception.message(e)})")
  end

  # server ingest runs where the WAL is: an edge node (this one when it is one, or there is no cluster)
  defp append(env_id, events) do
    target =
      case Ket.Cluster.members(:edge) do
        [] -> node()
        nodes -> if node() in nodes, do: node(), else: Enum.random(nodes)
      end

    case :erpc.call(
           target,
           Ket.Ingest,
           :append_server,
           [env_id, events, [key_id: "journeys"]],
           30_000
         ) do
      {:ok, _} -> :ok
      other -> Logger.warning("journeys: events not appended (#{inspect(other)})")
    end
  catch
    kind, e -> Logger.warning("journeys: events not appended (#{inspect({kind, e})})")
  end

  @doc "A deterministic event uuid from `parts`."
  @spec uuid([String.t()]) :: String.t()
  def uuid(parts),
    do: :sha256 |> :crypto.hash(Enum.join(parts, "|")) |> binary_part(0, 16) |> Ecto.UUID.load!()

  @doc "The idempotency key of an enrollment's step (05 §11.3 step 1)."
  @spec step_key(Enrollment.t(), String.t()) :: String.t()
  def step_key(e, node_id) do
    :sha256
    |> :crypto.hash(Enum.join([e.journey_id, e.id, node_id, Integer.to_string(e.step_seq)], "|"))
    |> Base.encode16(case: :lower)
  end
end
