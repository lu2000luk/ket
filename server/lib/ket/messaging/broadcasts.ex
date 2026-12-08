defmodule Ket.Messaging.Broadcasts do
  @moduledoc """
  Broadcasts (05 §11.1–§11.2, §16, roadmap #118): journeys of kind `broadcast`, whose trigger
  `{"type": "broadcast", "cohort", "at", "recurrence"}` enrolls a cohort's members at a time, once or on a
  recurrence (`Ket.Messaging.Broadcasts.Recurrence`). Everything else (versions, pause, archive, test mode, stats,
  the send pipeline) is the journey's.

    * `create/2` makes the one-node shortcut (a `send` node to one template) or takes a full graph;
      `schedule/4` writes `at` / `recurrence` into the draft trigger, publishes it (`Ket.Messaging.Journeys.publish/3`)
      and sets `next_run_at`; `cancel/2` clears the schedule, cancels the runs started so far and exits their live
      enrollments.
    * `tick/1` (per-minute cron `Ket.Messaging.Jobs.BroadcastTick`) starts every due live broadcast: a
      compare-and-set on `run_seq` makes the run once, computes the next occurrence and inserts
      `Ket.Messaging.Jobs.BroadcastPlan`.
    * `plan/1` pages the cohort's members (keyset over `usr_` ids, 1000 per page, at most 50 pages per job, then
      a continuation job) and inserts one `Ket.Messaging.Jobs.BroadcastChunk` per page; `chunk/1` enrolls a page
      with one `insert_all` and its first step jobs in one transaction. Enrollment ids derive from the journey, the
      run and the user, and plan and chunk jobs are unique per page, so a retried or re-run job enrolls nobody
      twice.

  A run whose send nodes use a `per_message` React email (19 §10) is throttled to the sandbox pool's render
  capacity (`Ket.Messaging.Templates.ReactEmail.capacity/0`): chunks are scheduled one page per `1000 / rate`
  seconds, and the run records its `rate` and `render: "per_message"` so the ETA shows the throttled time.

  Entry rules are not evaluated per recipient: consent, topics, "unsubscribe from all", suppressions, caps and
  quiet hours are the send pipeline's (05 §11.3). The member source is a seam for tests
  (`config :ket, Ket.Messaging.Broadcasts, members: fn env_id, cohort_id, after -> {:ok, %{members, next}} end`);
  without it `Ket.Cohorts.members/3`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Messaging.{Audience, AudienceLists, Enrollment, Journey, Journeys, JourneyVersion}
  alias Ket.Messaging.Broadcasts.{Recurrence, Runs}
  alias Ket.Messaging.Jobs.{BroadcastChunk, BroadcastPlan, Step}
  alias Ket.Messaging.Journeys.Engine
  alias Ket.Messaging.Templates
  alias Ket.Messaging.Templates.ReactEmail

  @page 1_000
  @pages_per_plan 50
  @tick_batch 100
  # enrollments per second the engine sustains (05 F13 / F14 budgets): the ETA shown before and during a run
  @rate %{sqlite: 300, postgres: 475}
  @past_s 60

  # --- create / schedule / cancel -------------------------------------------------------------------------------

  @doc """
  Creates a broadcast in the target env. `attrs`: `key`, `name`, `description`, and either `draft` (a full graph
  whose trigger type is `broadcast`) or the shortcut fields `cohort`, `template`, `channel` (default `email`),
  `topic`, `connection`, `locale`.
  """
  @spec create(map(), map()) :: {:ok, Journey.t()} | {:error, term()}
  def create(target, attrs) do
    case attrs[:draft] || shortcut(attrs) do
      %{"trigger" => %{"type" => "broadcast"}} = draft ->
        Journeys.create(
          target,
          attrs |> Map.take([:key, :name, :description]) |> Map.put(:draft, draft)
        )

      _ ->
        {:error,
         Error.new(:invalid_input, "a broadcast's trigger type is broadcast", %{
           field: "draft.trigger"
         })}
    end
  end

  @doc """
  The one-node shortcut graph: the broadcast trigger, one `send` node, an exit. With `audience` or `broadcast`
  (#417, 22 §3): a `send_broadcast` node and the `broadcast` block (the given block, or one built from `audience`,
  `channel`, `connection`, `topic`, `template` and `locale`).
  """
  @spec shortcut(map()) :: map()
  def shortcut(%{broadcast: b} = a) when is_map(b), do: block_shortcut(a, b)

  def shortcut(%{audience: aud} = a) when is_map(aud) do
    content =
      %{"template" => a[:template], "locale" => a[:locale]}
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    channel =
      %{"channel" => a[:channel] || "email", "connection" => a[:connection], "topic" => a[:topic]}
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    block_shortcut(a, %{
      "audience" => aud,
      "channels" => [channel],
      "variants" => [
        %{"key" => "a", "weight" => 100_000, "content" => %{channel["channel"] => content}}
      ]
    })
  end

  def shortcut(a) do
    send =
      %{
        "type" => "send",
        "channel" => a[:channel] || "email",
        "template" => a[:template],
        "topic" => a[:topic],
        "connection" => a[:connection],
        "locale" => a[:locale],
        "next" => "exit",
        "canvas" => %{"x" => 0, "y" => 0}
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    %{
      "schema" => 1,
      "trigger" => %{"type" => "broadcast", "cohort" => a[:cohort]},
      "start" => "send",
      "nodes" => %{
        "send" => send,
        "exit" => %{"type" => "exit", "canvas" => %{"x" => 320, "y" => 0}}
      }
    }
  end

  defp block_shortcut(a, block) do
    %{
      "schema" => 1,
      "trigger" =>
        %{"type" => "broadcast"}
        |> Map.merge(if(a[:cohort], do: %{"cohort" => a[:cohort]}, else: %{})),
      "broadcast" => block,
      "start" => "send",
      "nodes" => %{
        "send" => %{
          "type" => "send_broadcast",
          "next" => "exit",
          "canvas" => %{"x" => 0, "y" => 0}
        },
        "exit" => %{"type" => "exit", "canvas" => %{"x" => 320, "y" => 0}}
      }
    }
  end

  @doc """
  Schedules a broadcast: `attrs` `at` (a `DateTime` or ISO 8601 string; nil = now; at most a minute in the past)
  and `recurrence` (`rrule:...` or nil) go into the draft trigger, the draft is published, and the first run is due
  at `at` (started at once when due and the broadcast is live). `{:ok, journey, version}`.
  """
  @spec schedule(map(), String.t(), map(), String.t()) ::
          {:ok, Journey.t(), JourneyVersion.t()} | {:error, Error.t()}
  def schedule(target, ref, attrs, by) do
    now = Engine.now()

    with {:ok, j} <- Journeys.get(target.env_id, ref),
         {:ok, draft, at} <- scheduled_draft(j, attrs, now),
         {:ok, _} <- Journeys.update_draft(target, j.id, %{draft: draft}),
         {:ok, j, v} <- Journeys.publish(target, j.id, by),
         {:ok, j} <- j |> Ecto.Changeset.change(next_run_at: at) |> Repo.update() do
      if j.status == "live" and DateTime.compare(at, now) != :gt, do: start_run(j, now)
      {:ok, Repo.get!(Journey, j.id), v}
    end
  end

  @doc """
  The draft of broadcast `j` with schedule `attrs` (`at`, `recurrence`) in its trigger, checked:
  `{:ok, draft, at}` (`at` in UTC, now when nil or just past).
  """
  @spec scheduled_draft(Journey.t(), map(), DateTime.t()) ::
          {:ok, map(), DateTime.t()} | {:error, Error.t()}
  def scheduled_draft(j, attrs, now \\ Engine.now()) do
    with :ok <- broadcast(j),
         {:ok, at} <- at(attrs[:at], now),
         :ok <- recurrence(attrs[:recurrence]) do
      trigger =
        Map.merge(j.draft["trigger"] || %{}, %{
          "type" => "broadcast",
          "at" => DateTime.to_iso8601(at),
          "recurrence" => attrs[:recurrence]
        })

      {:ok, Map.put(j.draft, "trigger", trigger), at}
    end
  end

  @doc """
  Cancels a broadcast: no further runs, the runs started so far stop planning and enrolling, and their live
  enrollments exit. `{:ok, journey, exited}`.
  """
  @spec cancel(map(), String.t()) :: {:ok, Journey.t(), non_neg_integer()} | {:error, Error.t()}
  def cancel(target, ref) do
    now = Engine.now()

    with {:ok, j} <- Journeys.get(target.env_id, ref),
         :ok <- broadcast(j),
         {:ok, n} <- Repo.transact_write(fn -> cancel_tx(j, now) end) do
      {:ok, Repo.get!(Journey, j.id), n}
    end
  end

  # cancelled_run comes from the row, not the earlier read: a run the tick claimed meanwhile is cancelled too
  defp cancel_tx(j, now) do
    Repo.update_all(
      from(x in Journey,
        where: x.id == ^j.id,
        update: [set: [next_run_at: nil, cancelled_run: x.run_seq, updated_at: ^now]]
      ),
      []
    )

    fresh = Repo.get!(Journey, j.id)

    last =
      Map.merge(fresh.last_run || %{}, %{"state" => "cancelled", "cancelled_at" => iso(now)})

    Repo.update_all(from(x in Journey, where: x.id == ^j.id), set: [last_run: last])
    Runs.cancel_all(j.id, now)

    {n, _} =
      Repo.update_all(
        from(e in Enrollment,
          where: e.journey_id == ^j.id and e.test == false and e.state in ["active", "waiting"]
        ),
        set: [state: "exited", waiting_for: nil, updated_at: now],
        inc: [step_seq: 1]
      )

    {:ok, n}
  end

  defp broadcast(%Journey{kind: "broadcast"}), do: :ok

  defp broadcast(_),
    do: {:error, Error.new(:conflict, "not a broadcast (its trigger type is not broadcast)")}

  defp at(nil, now), do: {:ok, now}

  defp at(s, now) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, at, _} -> at(at, now)
      _ -> {:error, Error.new(:invalid_input, "at must be an ISO 8601 time", %{field: "at"})}
    end
  end

  defp at(%DateTime{} = at, now) do
    if DateTime.diff(now, at) > @past_s,
      do: {:error, Error.new(:invalid_input, "at is in the past", %{field: "at"})},
      else: {:ok, at |> DateTime.shift_zone!("Etc/UTC") |> usec() |> max_now(now)}
  end

  defp max_now(at, now), do: if(DateTime.compare(at, now) == :lt, do: now, else: at)

  defp usec(nil), do: nil
  defp usec(%DateTime{microsecond: {us, _}} = at), do: %{at | microsecond: {us, 6}}

  defp recurrence(nil), do: :ok

  defp recurrence(r) do
    case Recurrence.parse(r) do
      {:ok, _} -> :ok
      {:error, m} -> {:error, Error.new(:invalid_input, m, %{field: "recurrence"})}
    end
  end

  # --- list -------------------------------------------------------------------------------------------------------

  @doc "A page of the env's broadcasts by key; filters `status`, `q`."
  @spec page(String.t(), map(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, filters, opts),
    do: Journeys.page(env_id, Map.put(filters, :kind, "broadcast"), opts)

  @doc """
  The broadcast fields of a journey: `cohort`, `at`, `recurrence` (the draft trigger), `next_run_at`, `runs`
  (started), `run` (the latest: `run`, `state` planning | planned | empty | cancelled, `version`, `started_at`,
  `planned`, `chunks`, `planned_at`, `cancelled_at`) and `eta_seconds` (time to enroll the planned audience).
  """
  @spec view(Journey.t()) :: map()
  def view(%Journey{} = j) do
    t = j.draft["trigger"] || %{}
    run = with_run_row(j.last_run)

    %{
      cohort: t["cohort"],
      audience: get_in(j.draft, ["broadcast", "audience"]),
      at: t["at"],
      recurrence: t["recurrence"],
      next_run_at: j.next_run_at,
      runs: j.run_seq,
      run: run,
      eta_seconds: if(is_map(run) and run["state"] == "planning", do: nil, else: eta(run))
    }
  end

  # a run of the `send_broadcast` shortcut (#418): its row's status and counts
  defp with_run_row(%{"run_id" => "bcr_" <> _ = id} = last) do
    case Repo.get(Ket.Messaging.BroadcastRun, id) do
      nil ->
        last

      r ->
        Map.merge(last, %{
          "state" => r.status,
          "planned" => r.counts["recipients"] || 0,
          "winner" => r.winner,
          "planned_at" => r.planned_at && iso(r.planned_at),
          "cancelled_at" => r.cancelled_at && iso(r.cancelled_at)
        })
    end
  end

  defp with_run_row(last), do: last

  defp eta(%{"planned" => n} = run) when is_integer(n), do: eta_seconds(n, run["rate"])
  defp eta(_), do: nil

  @doc """
  Seconds to enroll and step `n` recipients at `rate` per second (default: the engine's rate on this install's
  database).
  """
  @spec eta_seconds(non_neg_integer() | nil, pos_integer() | nil) :: non_neg_integer() | nil
  def eta_seconds(n, rate \\ nil)
  def eta_seconds(nil, _rate), do: nil
  def eta_seconds(n, rate) when is_integer(rate) and rate > 0, do: ceil(n / rate)
  def eta_seconds(n, _rate), do: ceil(n / engine_rate())

  defp engine_rate, do: Map.get(@rate, Repo.dialect(), @rate.postgres)

  @doc """
  Recipients per second a run of compiled version `compiled` takes in env `env_id`: the engine's rate, capped by the
  sandbox pool's render capacity when a send node uses a `per_message` React email. `{rate, per_message?}`.
  """
  @spec rate(String.t(), map()) :: {pos_integer(), boolean()}
  def rate(env_id, compiled) do
    if per_message?(env_id, compiled),
      do: {min(engine_rate(), ReactEmail.capacity()), true},
      else: {engine_rate(), false}
  end

  defp per_message?(env_id, compiled) do
    env = Ket.Tenancy.get_environment(env_id)

    (compiled["nodes"] || %{})
    |> Map.values()
    |> Enum.any?(&per_message_send?(env, &1))
  end

  defp per_message_send?(env, %{"type" => "send", "template_id" => id} = n)
       when is_binary(id) and env != nil do
    case Templates.for_send(env, id, n["template_version"]) do
      {:ok, _t, v} -> ReactEmail.per_message?(v.compiled)
      _ -> false
    end
  end

  defp per_message_send?(_env, _node), do: false

  # --- runs -------------------------------------------------------------------------------------------------------

  @doc "Starts every due live broadcast (the per-minute tick). Returns how many runs started."
  @spec tick(DateTime.t()) :: non_neg_integer()
  def tick(now \\ Engine.now()) do
    from(j in Journey,
      where:
        j.kind == "broadcast" and j.status == "live" and is_nil(j.deleted_at) and
          not is_nil(j.next_run_at) and j.next_run_at <= ^now,
      order_by: j.next_run_at,
      limit: @tick_batch
    )
    |> Repo.all()
    |> Enum.count(&(start_run(&1, now) == {:ok, :started}))
  end

  @doc "Starts run `run_seq + 1` of a broadcast with its live version (compare-and-set: once per run)."
  @spec start_run(Journey.t(), DateTime.t()) :: {:ok, :started | :stale} | {:error, term()}
  def start_run(%Journey{} = j, now) do
    with {:ok, v} <- Journeys.version(j, j.live_version) do
      run = j.run_seq + 1
      trigger = v.compiled["trigger"] || %{}

      run_id = if Runs.shortcut?(v.compiled), do: Ket.ID.generate("bcr")

      last = %{
        "run" => run,
        "run_id" => run_id,
        "state" => "planning",
        "version" => v.version,
        "started_at" => iso(now),
        "planned" => 0,
        "chunks" => 0
      }

      set = [
        run_seq: run,
        next_run_at: next_at(trigger, run, now),
        last_run: last,
        updated_at: now
      ]

      Repo.transact_write(fn -> claim_run(j, v, run, run_id, set, now) end)
    end
  end

  # compare-and-set on run_seq: only one caller plans run `run`; a cancel committed since the read (next_run_at
  # cleared, cancelled_run moved) makes the claim stale; a `send_broadcast` shortcut gets a run row (#418)
  defp claim_run(j, v, run, run_id, set, now) do
    q =
      from(x in Journey,
        where:
          x.id == ^j.id and x.run_seq == ^j.run_seq and not is_nil(x.next_run_at) and
            x.cancelled_run == ^j.cancelled_run
      )

    case Repo.update_all(q, set: set) do
      {1, _} when is_binary(run_id) ->
        with {:ok, _} <- Runs.create(j, v, run, max_at(j.next_run_at, now), run_id),
             do: {:ok, :started}

      {1, _} ->
        plan_job(j.id, run, v.version, 0, nil, 0)

      _ ->
        {:ok, :stale}
    end
  end

  defp max_at(nil, now), do: now
  defp max_at(at, now), do: if(DateTime.compare(at, now) == :gt, do: at, else: now)

  defp plan_job(jid, run, version, page, after_id, planned) do
    args = %{
      "journey_id" => jid,
      "run" => run,
      "version" => version,
      "page" => page,
      "after" => after_id,
      "planned" => planned
    }

    case Oban.insert(BroadcastPlan.new(args)) do
      {:ok, _} -> {:ok, :started}
      {:error, _} -> {:error, Error.new(:unavailable, "the broadcast plan could not be queued")}
    end
  end

  # the next occurrence after `now`, or nil (one-off, or the rule ended)
  defp next_at(%{"recurrence" => r} = t, runs, now) when is_binary(r) do
    case Recurrence.parse(r) do
      {:ok, rule} -> rule |> Recurrence.next(first_at(t, now), now, runs) |> usec()
      _ -> nil
    end
  end

  defp next_at(_t, _runs, _now), do: nil

  defp first_at(t, now) do
    case DateTime.from_iso8601(t["at"] || "") do
      {:ok, at, _} -> at
      _ -> now
    end
  end

  @doc """
  One `Ket.Messaging.Jobs.BroadcastPlan` job: args `journey_id`, `run`, `version`, `page`, `after` (the last
  `usr_` id planned), `planned` (members so far). Does nothing for a cancelled run or a deleted / archived
  broadcast.
  """
  @spec plan(map()) :: :ok | {:error, String.t()}
  def plan(%{"journey_id" => jid, "run" => run, "version" => ver} = args) do
    with %Journey{} = j <- Repo.get(Journey, jid),
         true <- active?(j, run),
         %JourneyVersion{} = v <- Repo.get_by(JourneyVersion, journey_id: jid, version: ver),
         src when not is_nil(src) <- source(v.compiled) do
      {rate, per?} = rate(j.env_id, v.compiled)
      # a throttled run spaces its chunks: one page of recipients per `page / rate` seconds
      gap = if per?, do: ceil(@page / rate), else: 0

      extra = if per?, do: %{"rate" => rate, "render" => "per_message"}, else: %{}

      st = %{
        j: j,
        run: run,
        ver: ver,
        cohort: src,
        page: args["page"] || 0,
        gap: gap,
        extra: extra
      }

      pages(st, args["after"], args["planned"] || 0, @pages_per_plan)
    else
      _ -> :ok
    end
  end

  defp pages(st, after_id, planned, 0) do
    progress(st, %{"planned" => planned, "chunks" => st.page})

    case plan_job(st.j.id, st.run, st.ver, st.page, after_id, planned) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e.message}
    end
  end

  defp pages(st, after_id, planned, left) do
    case members(st.j.env_id, st.cohort, after_id, left * @page) do
      {:ok, %{members: []}} ->
        done(st, planned)

      {:ok, page} ->
        queue_chunks(st, Enum.chunk_every(page.members, @page), page[:next], planned, left)

      {:error, e} ->
        {:error, if(is_struct(e, Error), do: e.message, else: inspect(e))}
    end
  end

  defp queue_chunks(st, [ids | rest], next, planned, left) do
    args = %{
      "journey_id" => st.j.id,
      "run" => st.run,
      "version" => st.ver,
      "page" => st.page,
      "users" => ids
    }

    st2 = %{st | page: st.page + 1}
    planned = planned + length(ids)

    job = BroadcastChunk.new(args, if(st.gap > 0, do: [schedule_in: st.page * st.gap], else: []))

    case Oban.insert(job) do
      {:ok, _} when rest != [] -> queue_chunks(st2, rest, next, planned, left - 1)
      {:ok, _} when next == nil -> done(st2, planned)
      {:ok, _} -> pages(st2, next, planned, left - 1)
      _ -> {:error, "the broadcast chunk could not be queued"}
    end
  end

  defp done(st, planned) do
    state = if planned == 0, do: "empty", else: "planned"

    progress(st, %{
      "state" => state,
      "planned" => planned,
      "chunks" => st.page,
      "planned_at" => iso(Engine.now())
    })

    :ok
  end

  # only the current, uncancelled run writes its state
  defp progress(st, changes) do
    Repo.update_all(
      from(x in Journey,
        where: x.id == ^st.j.id and x.run_seq == ^st.run and x.cancelled_run < ^st.run
      ),
      set: [last_run: (st.j.last_run || %{}) |> Map.merge(st.extra) |> Map.merge(changes)]
    )
  end

  # the block audience (22 §4, #417) when the version has one, else the trigger's cohort
  defp source(compiled) do
    case {get_in(compiled, ["broadcast", "audience"]), get_in(compiled, ["trigger", "cohort"])} do
      {%{} = a, _} -> {:audience, a}
      {nil, coh} when is_binary(coh) -> coh
      _ -> nil
    end
  end

  # one audience query fills every chunk of this plan job (an audience page re-runs the whole audience SQL)
  defp members(env_id, {:audience, a}, after_id, n),
    do: Audience.page(env_id, a, after_id, limit: n)

  defp members(env_id, cohort, after_id, _n) do
    case Application.get_env(:ket, __MODULE__, [])[:members] do
      f when is_function(f, 3) ->
        f.(env_id, cohort, after_id)

      _ ->
        env = Ket.Tenancy.get_environment(env_id)

        with {:ok, c} <- Ket.Cohorts.get(env.project_id, cohort),
             do: Ket.Cohorts.members(env_id, c, limit: @page, after: after_id)
    end
  end

  defp active?(j, run),
    do: is_nil(j.deleted_at) and j.status != "archived" and run > j.cancelled_run

  @doc """
  One `Ket.Messaging.Jobs.BroadcastChunk` job: enrolls `users` (≤ #{@page} `usr_` ids) into the run's version with
  one `insert_all` and their first step jobs in one transaction; users already enrolled in this run are skipped.
  """
  @spec chunk(map()) :: :ok | {:error, String.t()}
  def chunk(%{"journey_id" => jid, "run" => run, "version" => ver, "users" => users}) do
    with %Journey{} = j <- Repo.get(Journey, jid),
         true <- active?(j, run),
         %JourneyVersion{} = v <- Repo.get_by(JourneyVersion, journey_id: jid, version: ver),
         {:error, e} <- Repo.transact_write(fn -> enroll(j, v, run, users) end) do
      {:error, inspect(e)}
    else
      _ -> :ok
    end
  end

  defp enroll(j, v, run, users) do
    at = Engine.now()
    start = v.compiled["start"]
    users = for u <- Enum.uniq(users), match?({:ok, _}, Ket.ID.decode(u, "usr")), do: u
    lists = list_attrs(j.env_id, get_in(v.compiled, ["broadcast", "audience"]), users)

    rows =
      for u <- users do
        %{
          id: enrollment_id(j.id, run, u),
          env_id: j.env_id,
          journey_id: j.id,
          version: v.version,
          user_id: u,
          node: start,
          step_seq: 0,
          state: "active",
          vars: vars(run, lists[u]),
          test: false,
          inserted_at: at,
          updated_at: at
        }
      end

    ids = Enum.map(rows, & &1.id)
    have = MapSet.new(Repo.all(from(e in Enrollment, where: e.id in ^ids, select: e.id)))
    new = Enum.reject(rows, &MapSet.member?(have, &1.id))

    if new != [] do
      Repo.insert_all(Enrollment, new, on_conflict: :nothing)

      Oban.insert_all(
        for r <- new, do: Step.new(%{"enrollment_id" => r.id, "node" => start, "step_seq" => 0})
      )
    end

    {:ok, length(new)}
  end

  defp vars(run, nil), do: %{"$broadcast_run" => run}
  defp vars(run, attrs), do: %{"$broadcast_run" => run, "$list" => attrs}

  @doc false
  # the `list.<column>` template variables of the recipients from the audience's include lists (first list wins)
  def list_attrs(_env_id, nil, _users), do: %{}

  def list_attrs(env_id, a, users) do
    imports = Audience.imports(a)
    lists = for %{"list" => id} <- a["include"] || [], do: {id, imports[id]}
    AudienceLists.attrs(env_id, lists, users)
  end

  @doc "The enrollment id of `user_id` in run `run` of broadcast `jid` (deterministic)."
  @spec enrollment_id(String.t(), pos_integer(), String.t()) :: String.t()
  def enrollment_id(jid, run, user_id),
    do: Ket.ID.encode("enr", Ecto.UUID.dump!(Engine.uuid([jid, "run", run, user_id])))

  defp iso(at), do: DateTime.to_iso8601(at)
end
