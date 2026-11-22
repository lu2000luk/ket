defmodule Ket.Flags.Rollouts do
  @moduledoc """
  Incremental rollout plans (05 §5.1): one plan per (flag, env, rule) moves the `rollout` of that rule (or of
  `default_serve`, rule id `$default`) through a list of steps.

      {"mode": "steps", "steps": [{"at": "2026-12-01T09:00:00Z", "rollout": 1000}, {"after_ms": 86400000, "rollout": 10000}],
       "business_hours": {"tz": "Europe/Rome", "days": [1,2,3,4,5], "from": "09:00", "to": "17:00"},
       "split": [["on", 100000]]}
      {"mode": "linear", "from": 1000, "to": 100000, "step": 10000, "every_ms": 86400000, "start_at": "..."}

  A step is due at its `at`, or `after_ms` after the previous step was applied (the first: after the plan was set;
  neither = right away); `linear` is the steps `from, from + step, ...` up to `to`, the first at `start_at` (or right
  away), each next `every_ms` after the previous. With `business_hours` a due step waits for the next window (ISO
  weekdays `days`, `from` to `to` local time, DST gaps resolved forward). `split` (optional) is the variant split the
  rule gets; without it the rule keeps its split, and a `serve` rule (or a `{"variant"}` default) becomes
  `[[that variant, 100000]]`. A plan whose first step is due when it is set applies it at once.

  `tick/1` (`Ket.Flags.Jobs.RolloutTick`, every minute) applies the next step of every active plan that is due (at
  most #{500} per tick, one step per plan per tick) through `Ket.Flags.Store.update/5` as actor `system` on behalf
  of the plan's creator: revisioned, audited (`flags.rollout_step`), `config_version` bumped. The plan update is a
  compare-and-set on `current_step`, so a step is never applied twice. A step that fails (the rule is gone, the flag
  archived, the split names a removed variant) pauses the plan with that reason.

  A plan never fights a human (05 §5.1): a state write by anyone else that changes the plan rule's rollout or split
  pauses the plan (`manual_override`), one that removes the rule pauses it (`rule_missing`), and the kill switch
  (`enabled` true → false) pauses it (`kill_switch`). Resume is manual. Statuses: `active`, `paused`, `halted` (a
  guard fired, 05 §5.2), `completed`, `cancelled`; `halt_reason` says why a plan stopped.

  `guards` are validated and stored; shortcut: they are not evaluated yet, the guard checks (05 §5.2, roadmap #70)
  read them from this row and halt the plan.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Actor, Error, Repo, Tenancy}
  alias Ket.Flags.{Check, Flag, RolloutPlan, Store}

  @full 100_000
  @per_tick 500
  @max_steps 100
  @max_linear 1000
  @max_ms 366 * 86_400_000
  @min_every 60_000
  @max_guards 10
  @plan_keys ~w(mode steps from to step every_ms start_at business_hours split)
  @step_keys ~w(at after_ms rollout)
  @bh_keys ~w(tz days from to)
  @guard_keys ~w(metric event max_relative_increase max_relative_decrease max_absolute min_units action)
  @thresholds ~w(max_relative_increase max_relative_decrease max_absolute)
  @hm ~r/\A([01][0-9]|2[0-3]):([0-5][0-9])\z/

  # --- reads --------------------------------------------------------------------------------------------------

  @doc """
  The plan of `env_id` named by `ref`: `%{id: "frp_..."}` or `%{key: flag_key, rule_id: rule}` (`rule_id`
  defaults to `$default`).
  """
  @spec get(String.t(), map()) :: {:ok, RolloutPlan.t()} | {:error, Error.t()}
  def get(env_id, ref) do
    q = ref_query(from(p in plans(env_id), limit: 1), ref)

    case q && Repo.one(q) do
      %RolloutPlan{} = p -> {:ok, p}
      _ -> {:error, Error.new(:not_found, "rollout plan not found")}
    end
  end

  defp ref_query(q, %{id: id}) when is_binary(id) do
    if match?({:ok, _}, Ket.ID.decode(id, "frp")), do: where(q, [p], p.id == ^id)
  end

  defp ref_query(q, %{key: key} = ref) when is_binary(key) do
    rule = ref[:rule_id] || "$default"
    where(q, [p, f], f.key == ^key and p.rule_id == ^rule)
  end

  defp ref_query(_q, _ref), do: nil

  @doc "One page of the env's plans, oldest first; opts `key` (one flag), `status`, `limit`, `after`."
  @spec page(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, opts) do
    q = plans(env_id)
    q = if opts[:key], do: where(q, [p, f], f.key == ^opts[:key]), else: q
    q = if opts[:status], do: where(q, [p], p.status == ^opts[:status]), else: q
    Repo.Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  defp plans(env_id),
    do:
      from(p in RolloutPlan,
        join: f in Flag,
        on: f.id == p.flag_id,
        where: p.env_id == ^env_id,
        select_merge: %{key: f.key}
      )

  @doc """
  The plan's steps: `%{step, rollout, applied, due_at}`; `due_at` is when a step not yet applied is expected
  (nil once the plan is not active), assuming each step is applied when due.
  """
  @spec schedule(RolloutPlan.t()) :: [map()]
  def schedule(%RolloutPlan{} = p) do
    steps = steps(p.plan)

    {rows, _} =
      steps
      |> Enum.with_index()
      |> Enum.map_reduce(p.stepped_at, &schedule_row(p, &1, &2))

    rows
  end

  defp schedule_row(p, {{rollout, _}, i}, prev) when i < p.current_step,
    do: {%{step: i, rollout: rollout, applied: true, due_at: nil}, prev}

  defp schedule_row(%{status: :active} = p, {{rollout, timing}, i}, prev) when prev != nil do
    due = if i == p.current_step and p.next_at, do: p.next_at, else: due(timing, prev, p.plan)
    {%{step: i, rollout: rollout, applied: false, due_at: due}, due}
  end

  defp schedule_row(_p, {{rollout, _}, i}, _prev),
    do: {%{step: i, rollout: rollout, applied: false, due_at: nil}, nil}

  # --- writes -------------------------------------------------------------------------------------------------

  @doc """
  Sets the plan of rule `attrs.rule_id` of flag `key` (replacing any plan of that rule, whatever its status) and
  applies its first step if that is due at `now`. `attrs`: `rule_id`, `plan`, `guards` (optional). The first step is
  checked against the flag's state either way (a rolled-back write when it is not due yet).
  """
  @spec set(String.t(), String.t(), map(), Actor.t(), DateTime.t()) ::
          {:ok, RolloutPlan.t()} | {:error, Error.t()}
  def set(env_id, key, attrs, actor, now \\ DateTime.utc_now()) do
    now = usec(now)

    tx(fn ->
      with {:ok, env} <- env(env_id),
           {:ok, flag} <- Store.get_definition(env.project_id, key),
           {:ok, rule_id} <- rule_id(attrs[:rule_id]),
           {:ok, plan} <- check_plan(json(attrs[:plan]), flag),
           {:ok, guards} <- check_guards(json(attrs[:guards] || [])),
           {:ok, state} <- Store.get(env.id, key),
           {:ok, _} <- target(state, rule_id),
           {:ok, row} <- upsert(flag, env.id, rule_id, plan, guards, actor, now),
           do: start(%{row | key: key}, now, actor)
    end)
  end

  # a first step due now is applied; a later one is tried in a rolled-back write
  defp start(row, now, actor) do
    [{rollout, _} | _] = steps(row.plan)

    if DateTime.compare(row.next_at, now) != :gt,
      do: apply_step(row, now, actor, [:active]),
      else: probe(row, rollout, actor)
  end

  defp probe(row, rollout, actor) do
    with {:ok, _, _} <- Store.preview(fn -> put_rollout(row, rollout, actor) end, fn -> nil end),
         do: {:ok, row}
  end

  defp upsert(flag, env_id, rule_id, plan, guards, actor, now) do
    existing = Repo.get_by(RolloutPlan, flag_id: flag.id, env_id: env_id, rule_id: rule_id)

    (existing || %RolloutPlan{flag_id: flag.id, env_id: env_id, rule_id: rule_id})
    |> Ecto.Changeset.change(%{
      plan: plan,
      guards: guards,
      status: :active,
      current_step: 0,
      stepped_at: now,
      applied_rollout: nil,
      halt_reason: nil,
      created_by: actor_id(actor),
      next_at: next_due(plan, 0, now)
    })
    |> Repo.insert_or_update()
    |> result()
  end

  @doc "Pauses an active plan (it stops advancing; the rollout stays where it is)."
  @spec pause(String.t(), map(), Actor.t(), String.t() | nil, DateTime.t()) ::
          {:ok, RolloutPlan.t()} | {:error, Error.t()}
  def pause(env_id, ref, actor, comment \\ nil, now \\ DateTime.utc_now()) do
    with {:ok, p} <- get(env_id, ref),
         :ok <- status_in(p, [:active], "pause") do
      stop(p, :paused, reason("manual", actor, now, comment))
    end
  end

  @doc """
  Resumes a paused or halted plan: the next step is due when its timing says, counted from the last step, but not
  before `now`.
  """
  @spec resume(String.t(), map(), Actor.t(), DateTime.t()) ::
          {:ok, RolloutPlan.t()} | {:error, Error.t()}
  def resume(env_id, ref, _actor, now \\ DateTime.utc_now()) do
    now = usec(now)

    with {:ok, p} <- get(env_id, ref),
         :ok <- status_in(p, [:paused, :halted], "resume") do
      # past the last step (cannot normally happen) the next tick completes the plan
      due = next_due(p.plan, p.current_step, p.stepped_at || now) || now
      due = if DateTime.compare(due, now) == :lt, do: in_hours(now, p.plan), else: due
      save(p, status: :active, halt_reason: nil, next_at: due)
    end
  end

  @doc "Cancels a plan that is not finished; the rollout stays where it is."
  @spec cancel(String.t(), map(), Actor.t(), String.t() | nil, DateTime.t()) ::
          {:ok, RolloutPlan.t()} | {:error, Error.t()}
  def cancel(env_id, ref, actor, comment \\ nil, now \\ DateTime.utc_now()) do
    with {:ok, p} <- get(env_id, ref),
         :ok <- status_in(p, [:active, :paused, :halted], "cancel") do
      stop(p, :cancelled, reason("cancelled", actor, now, comment))
    end
  end

  @doc "Applies the next step of an active or paused plan now (a paused plan becomes active again)."
  @spec advance(String.t(), map(), Actor.t(), DateTime.t()) ::
          {:ok, RolloutPlan.t()} | {:error, Error.t()}
  def advance(env_id, ref, actor, now \\ DateTime.utc_now()) do
    tx(fn ->
      with {:ok, p} <- get(env_id, ref),
           :ok <- status_in(p, [:active, :paused], "advance"),
           do: apply_step(p, usec(now), actor, [:active, :paused])
    end)
  end

  @doc """
  Applies the next step of every active plan due at `now` (at most #{@per_tick}); returns how many advanced. A step
  that fails pauses its plan.
  """
  @spec tick(DateTime.t()) :: non_neg_integer()
  def tick(now \\ DateTime.utc_now()) do
    now = usec(now)

    from(p in RolloutPlan,
      join: f in Flag,
      on: f.id == p.flag_id,
      where: p.status == :active and p.next_at <= ^now,
      order_by: [p.next_at, p.id],
      limit: @per_tick,
      select_merge: %{key: f.key}
    )
    |> Repo.all()
    |> Enum.count(&tick_one(&1, now))
  end

  @doc false
  # one plan of a tick; `p` is the row the tick selected, re-read in the transaction (a human may have paused,
  # replaced or stepped it since)
  def tick_one(p, now) do
    org = org_id(p.env_id)
    actor = %Actor{kind: :system, id: "system", org_id: org, on_behalf_of: p.created_by}

    case Repo.transact_write(fn -> tick_step(p, now, actor) end) do
      {:ok, _} ->
        true

      {:error, %Error{code: :conflict, details: %{cas: true}}} ->
        false

      # a concurrent state write took the revision version (unique constraint): retry next tick
      {:error, %Error{code: :conflict, details: %{errors: _}}} ->
        false

      {:error, %Error{} = e} ->
        _ = Repo.transact_write(fn -> pause_on_error(p, e, now) end)
        false
    end
  end

  defp tick_step(p, now, actor) do
    case get(p.env_id, %{id: p.id}) do
      {:ok, %{status: :active, current_step: n, next_at: %DateTime{} = due} = fresh}
      when n == p.current_step ->
        if DateTime.compare(due, now) == :gt,
          do: changed(),
          else: apply_step(fresh, now, actor, [:active])

      _ ->
        changed()
    end
  end

  defp changed, do: {:error, Error.new(:conflict, "the plan changed meanwhile", %{cas: true})}

  defp pause_on_error(p, e, now) do
    with {:ok, p} <- get(p.env_id, %{id: p.id}),
         do: stop(p, :paused, %{"reason" => "error", "message" => e.message, "at" => now})
  end

  # --- applying a step ----------------------------------------------------------------------------------------

  # `statuses`: the plan statuses the step's compare-and-set accepts (only advance steps a paused plan)
  defp apply_step(p, now, actor, statuses) do
    steps = steps(p.plan)
    n = p.current_step

    case Enum.at(steps, n) do
      nil ->
        save(p, status: :completed, next_at: nil)

      {rollout, _} ->
        step_to(p, rollout, n + 1 == length(steps), now, actor, statuses)
    end
  end

  defp step_to(p, rollout, last?, now, actor, statuses) do
    with {:ok, old} <- put_rollout(p, rollout, actor),
         :ok <- stepped(p, rollout, last?, now, statuses),
         :ok <- audit_step(p, actor, old, rollout, p.current_step) do
      telemetry(p, if(last?, do: :completed, else: :step))
      get(p.env_id, %{id: p.id})
    end
  end

  # compare-and-set on current_step: a step is recorded once
  defp stepped(p, rollout, last?, now, statuses) do
    n = p.current_step

    from(x in RolloutPlan,
      where: x.id == ^p.id and x.current_step == ^n and x.status in ^statuses
    )
    |> Repo.update_all(
      set: [
        current_step: n + 1,
        applied_rollout: rollout,
        stepped_at: now,
        status: if(last?, do: :completed, else: :active),
        halt_reason: nil,
        next_at: if(last?, do: nil, else: next_due(p.plan, n + 1, now)),
        updated_at: now
      ]
    )
    |> case do
      {1, _} -> :ok
      {0, _} -> changed()
    end
  end

  # writes `rollout` (and the plan's split) into the plan's rule; returns the rule's serve fields before
  defp put_rollout(p, rollout, actor) do
    with {:ok, state} <- Store.get(p.env_id, p.key),
         {:ok, target} <- target(state, p.rule_id),
         changes = changes(state, p.rule_id, serve(target, rollout, p.plan["split"])),
         {:ok, _} <- Store.update(p.env_id, p.key, changes, actor, plan: p.id),
         do: {:ok, target}
  end

  defp serve(m, rollout, split) do
    field = if Map.has_key?(m, "variant"), do: "variant", else: "serve"
    split = split || m["split"] || [[m[field], @full]]
    m |> Map.drop([field]) |> Map.merge(%{"rollout" => rollout, "split" => split})
  end

  defp changes(_state, "$default", serve), do: %{default_serve: serve}

  defp changes(state, rule_id, serve),
    do: %{
      rules:
        Enum.map(state.rules, fn r ->
          if r["id"] == rule_id, do: r |> Map.delete("serve") |> Map.merge(serve), else: r
        end)
    }

  defp target(state, "$default"), do: {:ok, state.default_serve}

  defp target(state, rule_id) do
    case Enum.find(state.rules || [], &(&1["id"] == rule_id)) do
      nil -> Check.err("rule_id", "no rule #{inspect(rule_id)} in this environment")
      r -> {:ok, Map.take(r, ~w(serve rollout split))}
    end
  end

  # what a plan compares to see a manual change: the rollout and split of a split rule, or the served variant
  defp rollout_of(%{"split" => split} = m), do: {Map.get(m, "rollout", @full), split}
  defp rollout_of(m), do: {:serve, m["serve"] || m["variant"]}

  defp audit_step(%{} = p, %Actor{kind: :system} = actor, old, rollout, n) do
    env = Tenancy.get_environment(p.env_id)

    %{
      org_id: actor.org_id,
      project_id: env.project_id,
      env_id: p.env_id,
      actor_kind: "system",
      actor_id: actor.id,
      on_behalf_of: actor.on_behalf_of,
      op: "flags.rollout_step",
      resource_type: "flags",
      resource_id: p.id,
      changes: %{
        "key" => [nil, p.key],
        "rule_id" => [nil, p.rule_id],
        "rollout" => [old["rollout"], rollout],
        "current_step" => [n, n + 1]
      }
    }
    |> Ket.Audit.record()
    |> case do
      {:ok, _} -> :ok
      {:error, _} -> {:error, Error.new(:internal, "audit insert failed")}
    end
  end

  # a caller's Op is audited by Ket.Ops
  defp audit_step(_p, _actor, _old, _rollout, _n), do: :ok

  # --- reacting to state writes (05 §5.1: never fight a human) -------------------------------------------------

  @doc false
  # called by Ket.Flags.Store after every state write of an existing flag, in the write's transaction; `plan_id`
  # is the plan doing the write (nil = anyone else)
  def state_written(flag, env_id, old, new, actor, plan_id) do
    from(p in RolloutPlan,
      where: p.flag_id == ^flag.id and p.env_id == ^env_id and p.status == :active
    )
    |> Repo.all()
    |> Enum.reject(&(&1.id == plan_id))
    |> Enum.each(fn p ->
      why =
        cond do
          old.enabled and not new.enabled -> "kill_switch"
          match?({:error, _}, target(new, p.rule_id)) -> "rule_missing"
          moved?(old, new, p.rule_id) -> "manual_override"
          true -> nil
        end

      if why do
        {:ok, _} =
          stop(%{p | key: flag.key}, :paused, reason(why, actor, DateTime.utc_now(), nil))
      end
    end)
  end

  defp moved?(old, new, rule_id) do
    with {:ok, a} <- target(old, rule_id),
         {:ok, b} <- target(new, rule_id) do
      rollout_of(a) != rollout_of(b)
    else
      _ -> false
    end
  end

  # --- plan checks ----------------------------------------------------------------------------------------------

  defp rule_id("$default"), do: {:ok, "$default"}

  defp rule_id(id) when is_binary(id) do
    if id =~ ~r/\A[A-Za-z0-9_.-]{1,64}\z/,
      do: {:ok, id},
      else: Check.err("rule_id", "must be a rule id or $default")
  end

  defp rule_id(_), do: Check.err("rule_id", "must be a rule id or $default")

  @doc false
  # validates a plan (string keys) for `flag`; returns it with only the known keys
  def check_plan(plan, flag) when is_map(plan) do
    keys = Enum.map(flag.variants, & &1["key"])

    with :ok <- known(plan, @plan_keys, "plan"),
         :ok <- mode(plan),
         :ok <- business_hours(plan["business_hours"]),
         :ok <- if(plan["split"], do: Check.split(plan["split"], "plan.split", keys), else: :ok),
         do: {:ok, plan}
  end

  def check_plan(_plan, _flag), do: Check.err("plan", "must be an object")

  defp mode(%{"mode" => "steps", "steps" => steps} = plan)
       when is_list(steps) and steps != [] and length(steps) <= @max_steps do
    with :ok <- absent(plan, ~w(from to step every_ms start_at)),
         do: each(steps, &step(&1, "plan.steps[#{&2}]"))
  end

  defp mode(%{"mode" => "steps"}),
    do: Check.err("plan.steps", "needs 1 to #{@max_steps} steps")

  defp mode(%{"mode" => "linear"} = plan) do
    {from, to, step} = {plan["from"], plan["to"], plan["step"]}

    with :ok <-
           ensure(not Map.has_key?(plan, "steps"), "plan.steps", "linear plans have no steps"),
         :ok <- ensure(rollout?(from), "plan.from", "must be an integer 0..100000"),
         :ok <-
           ensure(rollout?(to) and to > from, "plan.to", "must be above from, at most 100000"),
         :ok <- ensure(is_integer(step) and step > 0, "plan.step", "must be a positive integer"),
         :ok <-
           ensure(
             div(to - from + step - 1, step) + 1 <= @max_linear,
             "plan.step",
             "at most #{@max_linear} steps"
           ),
         :ok <-
           ensure(
             ms?(plan["every_ms"], @min_every),
             "plan.every_ms",
             "must be #{@min_every}..#{@max_ms} ms"
           ),
         do: ensure(time?(plan["start_at"]), "plan.start_at", "must be an ISO 8601 date-time")
  end

  defp mode(_plan), do: Check.err("plan.mode", "must be steps or linear")

  defp step(s, path) when is_map(s) do
    with :ok <- known(s, @step_keys, path),
         :ok <- ensure(rollout?(s["rollout"]), path <> ".rollout", "must be an integer 0..100000"),
         :ok <-
           ensure(
             not (Map.has_key?(s, "at") and Map.has_key?(s, "after_ms")),
             path,
             "at and after_ms are exclusive"
           ),
         :ok <- ensure(time?(s["at"]), path <> ".at", "must be an ISO 8601 date-time"),
         do:
           ensure(
             s["after_ms"] == nil or ms?(s["after_ms"], 0),
             path <> ".after_ms",
             "must be 0..#{@max_ms} ms"
           )
  end

  defp step(_s, path), do: Check.err(path, "must be an object {at | after_ms, rollout}")

  defp business_hours(nil), do: :ok

  defp business_hours(%{} = bh) do
    with :ok <- known(bh, @bh_keys, "plan.business_hours"),
         :ok <- ensure(zone?(bh["tz"]), "plan.business_hours.tz", "must be an IANA time zone"),
         :ok <-
           ensure(
             weekdays?(bh["days"]),
             "plan.business_hours.days",
             "must be distinct ISO weekdays 1 (Monday) .. 7"
           ),
         do:
           ensure(
             hours?(hm(bh["from"]), hm(bh["to"])),
             "plan.business_hours",
             "from and to are HH:MM with from before to"
           )
  end

  defp business_hours(_), do: Check.err("plan.business_hours", "must be an object")

  defp zone?(tz),
    do: is_binary(tz) and match?({:ok, _}, DateTime.shift_zone(DateTime.utc_now(), tz))

  defp weekdays?(days),
    do:
      is_list(days) and days != [] and Enum.all?(days, &(&1 in 1..7)) and Enum.uniq(days) == days

  defp hours?({_, _} = from, {_, _} = to), do: from < to
  defp hours?(_from, _to), do: false

  defp check_guards(guards) when is_list(guards) and length(guards) <= @max_guards do
    with :ok <- each(guards, &guard(&1, "guards[#{&2}]")), do: {:ok, guards}
  end

  defp check_guards(_), do: Check.err("guards", "must be a list of at most #{@max_guards} guards")

  defp guard(g, path) when is_map(g) do
    limits = Map.take(g, @thresholds)

    with :ok <- known(g, @guard_keys, path),
         :ok <-
           ensure(text?(g["metric"], 100), path <> ".metric", "must be a metric id or $metric"),
         :ok <-
           ensure(
             g["action"] in ~w(pause rollback),
             path <> ".action",
             "must be pause or rollback"
           ),
         :ok <- ensure(limits != %{}, path, "needs a threshold: #{Enum.join(@thresholds, ", ")}"),
         :ok <-
           ensure(
             Enum.all?(Map.values(limits), &(is_number(&1) and &1 >= 0)),
             path,
             "thresholds are numbers >= 0"
           ),
         :ok <-
           ensure(
             g["min_units"] == nil or (is_integer(g["min_units"]) and g["min_units"] >= 0),
             path <> ".min_units",
             "must be an integer >= 0"
           ),
         do:
           ensure(
             g["event"] == nil or text?(g["event"], 200),
             path <> ".event",
             "must be an event name"
           )
  end

  defp guard(_g, path), do: Check.err(path, "must be an object")

  defp text?(s, max), do: is_binary(s) and byte_size(s) in 1..max

  # the first error of `check.(item, index)` over `list`, else :ok
  defp each(list, check) do
    list
    |> Enum.with_index()
    |> Enum.find_value(:ok, fn {x, i} ->
      case check.(x, i) do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp ensure(true, _path, _msg), do: :ok
  defp ensure(false, path, msg), do: Check.err(path, msg)

  defp known(m, keys, path) do
    case Map.keys(m) -- keys do
      [] -> :ok
      _ -> Check.err(path, "allowed fields: #{Enum.join(keys, ", ")}")
    end
  end

  defp absent(m, keys) do
    case Enum.find(keys, &Map.has_key?(m, &1)) do
      nil -> :ok
      k -> Check.err("plan.#{k}", "is for linear plans")
    end
  end

  defp rollout?(r), do: is_integer(r) and r in 0..@full
  defp ms?(ms, min), do: is_integer(ms) and ms >= min and ms <= @max_ms
  defp time?(nil), do: true
  defp time?(s), do: match?({:ok, _}, parse_time(s))

  defp hm(s) when is_binary(s) do
    case Regex.run(@hm, s) do
      [_, h, m] -> {String.to_integer(h), String.to_integer(m)}
      _ -> nil
    end
  end

  defp hm(_), do: nil

  defp parse_time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> {:ok, usec(dt)}
      _ -> :error
    end
  end

  defp parse_time(_), do: :error

  # --- timing -------------------------------------------------------------------------------------------------

  @doc false
  # the plan's steps as [{rollout, timing}], timing {:at, dt} | {:after, ms}
  def steps(%{"mode" => "linear"} = p) do
    values =
      p["from"] |> Stream.iterate(&(&1 + p["step"])) |> Enum.take_while(&(&1 < p["to"]))

    values = values ++ [p["to"]]
    first = if p["start_at"], do: at(p["start_at"]), else: {:after, 0}
    Enum.zip(values, [first | List.duplicate({:after, p["every_ms"]}, length(values) - 1)])
  end

  def steps(%{"steps" => steps}) do
    for s <- steps,
        do: {s["rollout"], if(s["at"], do: at(s["at"]), else: {:after, s["after_ms"] || 0})}
  end

  defp at(s) do
    {:ok, dt} = parse_time(s)
    {:at, dt}
  end

  # when step `i` is due given the time the previous one was applied (or the plan set); nil past the last step
  defp next_due(plan, i, prev) do
    case Enum.at(steps(plan), i) do
      nil -> nil
      {_, timing} -> due(timing, prev, plan)
    end
  end

  defp due({:at, dt}, _prev, plan), do: in_hours(dt, plan)

  defp due({:after, ms}, prev, plan),
    do: prev |> DateTime.add(ms, :millisecond) |> usec() |> in_hours(plan)

  @doc false
  # the first instant >= dt inside the plan's business hours (dt itself without them)
  def in_hours(dt, %{"business_hours" => %{"tz" => tz, "days" => days} = bh}) do
    {from, to} = {hm(bh["from"]), hm(bh["to"])}
    today = dt |> DateTime.shift_zone!(tz) |> DateTime.to_date()

    Enum.find_value(0..7, fn d ->
      date = Date.add(today, d)

      if Date.day_of_week(date) in days,
        do: window(dt, local(date, from, tz), local(date, to, tz))
    end)
  end

  def in_hours(dt, _plan), do: dt

  # dt inside [open, close), the opening when dt is earlier, nil when the window has passed
  defp window(dt, open, close) do
    cond do
      DateTime.compare(dt, close) != :lt -> nil
      DateTime.compare(dt, open) == :lt -> open
      true -> dt
    end
  end

  defp local(date, {h, m}, tz) do
    case DateTime.from_naive(NaiveDateTime.new!(date, Time.new!(h, m, 0)), tz) do
      {:ok, dt} -> dt
      {:ambiguous, first, _} -> first
      {:gap, _, after_gap} -> after_gap
    end
    |> DateTime.shift_zone!("Etc/UTC")
    |> usec()
  end

  # --- helpers ------------------------------------------------------------------------------------------------

  defp stop(p, status, why) do
    with {:ok, row} <- save(p, status: status, halt_reason: json(why), next_at: nil) do
      telemetry(row, status)
      {:ok, row}
    end
  end

  defp save(p, fields) do
    p
    |> Ecto.Changeset.change(fields)
    |> Repo.update()
    |> result()
    |> case do
      {:ok, row} -> {:ok, %{row | key: p.key}}
      error -> error
    end
  end

  defp status_in(p, allowed, what) do
    if p.status in allowed,
      do: :ok,
      else: {:error, Error.new(:conflict, "cannot #{what} a #{p.status} rollout plan")}
  end

  defp reason(why, actor, now, comment) do
    %{"reason" => why, "by" => actor_id(actor), "at" => usec(now)}
    |> then(&if(comment, do: Map.put(&1, "comment", comment), else: &1))
  end

  defp telemetry(p, outcome),
    do:
      :telemetry.execute([:ket, :flags, :rollout], %{count: 1}, %{
        env_id: p.env_id,
        plan_id: p.id,
        outcome: outcome
      })

  defp org_id(env_id) do
    with %{project_id: pid} <- Tenancy.get_environment(env_id),
         %{org_id: org} <- Tenancy.get_project(pid),
         do: org
  end

  defp env(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "environment not found")}
      env -> {:ok, env}
    end
  end

  defp json(v), do: v |> Jason.encode!() |> Jason.decode!()

  defp usec(%DateTime{microsecond: {us, _}} = t), do: %{t | microsecond: {us, 6}}

  defp actor_id(%Actor{id: id, kind: kind}), do: id || Atom.to_string(kind)

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))

  defp result({:ok, _} = ok), do: ok
  defp result({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}
end
