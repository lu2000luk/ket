defmodule Ket.Scripts.Deployments do
  @moduledoc """
  Deployments (03 §9.3–§9.5): `deploy/3`, `rollback/3`, `promote/3`, `pause/3`, `resume/3`, run inside the Op's
  transaction (`Ket.Ops.run/4`), and the handler registry compiled from the live rows (`fetch/1`, the registry
  source of `Ket.Scripts.Dispatch.reload/1`).

  Deploy: the version must be `ready`; the capability escalation over the env's stable grant
  (`Ket.Scripts.Capabilities.escalation/2`) needs `scripts:grant` (else `forbidden`, and `confirmation_required`
  for agent/MCP actors, both with `details.capabilities`); then the live row of the same `(env, script, track)` is
  `superseded`, the new row inserted `active` with `granted_caps` = the manifest's request and `previous_id` = the row
  it replaced, the schedules materialized from the stable manifest, and `environments.config_version` bumped. After
  commit (`changed/2`): the registry is compiled and installed on every node (`Ket.Scripts.Dispatch.install/2`,
  version = the env's config version), PubSub `deploy:<env_id>` gets `{:script_deployed, env_id, dpl_id,
  version_key}`, `cfg:<env_id>` gets `{:cfg_changed, :scripts, version}`, and the version is prewarmed on its top
  two processes of every `scripts` node (bounded at 5 s). In-flight invocations finish on the version they started.

  Rollback: a new stable deployment of `to_version_id` (default: the version of the deployment the current one
  replaced); the current one becomes `rolled_back`. On the canary track it ends the canary. It reuses the version's
  bundle, so it is a registry swap plus a prewarm. Promote: in one transaction the stable row is `superseded` and the
  canary row becomes the stable one (with `rollout_bp` < 10000 it only sets the canary's share). Canary deploys start
  `Ket.Scripts.Jobs.CanaryMonitor`, whose verdicts (`Ket.Scripts.Canary`) `canary_act/4` applies. Pause: `paused`,
  skipped by the registry; the watchdog's quarantine pauses the version's active deployments as `quarantined`
  (actor `system`, audited). Resume: back to `active` (a quarantined
  version is released on every scripts node).

  Registry: per script its active stable deployment (or, with none, its active canary alone), per hook its
  `script_hooks` row, with the canary as `canary` target at `rollout_bp` when the canary version registers the same
  hook. shortcut: hooks only the canary registers are installed at promotion; branch deployments (03 §21.7) and the
  deploy-request gate of protected environments (01 §4.5, `dpr_`) arrive with roadmap #159/#160.
  """
  import Ecto.Query

  require Logger

  alias Ket.{Actor, Error, Repo}
  alias Ket.Repo.Page
  alias Oban.Cron.Expression

  alias Ket.Scripts.{
    Capabilities,
    Deployment,
    Dispatch,
    Hook,
    HookCatalog,
    Runtime,
    Script,
    Store,
    Version
  }

  alias Ket.Scripts.Jobs.CanaryMonitor
  alias Ket.Scripts.Schedules.Schedule

  @system %Actor{kind: :system, id: "system"}

  # --- deploy ------------------------------------------------------------------------------------------------

  @doc "Deploys `input.version_id` of `input.script_id` to the target env (see the moduledoc)."
  def deploy(%Actor{} = actor, t, input) do
    track = input[:track] || :stable

    with {:ok, s} <- Store.get_script(t.project_id, input.script_id),
         {:ok, v} <- ready_version(s, input.version_id),
         stable = live(t.env_id, s.id, :stable),
         :ok <- canary_base(track, stable),
         {:ok, approved_by} <-
           gate(actor, t, stable && stable.granted_caps, v.manifest["capabilities"]),
         {:ok, auto} <- auto_rollback(input[:auto_rollback]) do
      put(actor, t, s, v, %{
        track: track,
        rollout_bp: input[:rollout_bp] || if(track == :canary, do: 1_000, else: 10_000),
        auto_rollback: auto,
        reason: input[:reason],
        approved_by: approved_by,
        replaces: live(t.env_id, s.id, track),
        replaced_status: :superseded
      })
    end
  end

  defp ready_version(s, version_id) do
    case Repo.one(from(v in Version, where: v.id == ^version_id and v.script_id == ^s.id)) do
      %Version{status: :ready} = v ->
        {:ok, v}

      %Version{status: st} ->
        {:error, Error.new(:conflict, "version #{version_id} is #{st}, not ready")}

      nil ->
        {:error, Error.new(:not_found, "script version not found")}
    end
  end

  defp canary_base(:canary, nil),
    do: {:error, Error.new(:conflict, "deploy a stable version before a canary")}

  defp canary_base(_, _), do: :ok

  # 03 §9.3 step 2: escalation needs scripts:grant; an agent always asks a human
  defp gate(actor, t, old, new) do
    case Capabilities.escalation(old, new) do
      [] ->
        {:ok, nil}

      diff ->
        details = %{capabilities: diff, permission: "scripts:grant"}

        cond do
          actor.kind in [:agent, :mcp] ->
            {:error,
             Error.new(
               :confirmation_required,
               "the deploy adds capabilities: #{Enum.join(diff, ", ")}",
               details
             )}

          Ket.Authz.can?(actor, "scripts:grant", t) ->
            {:ok, actor.id}

          true ->
            {:error,
             Error.new(
               :forbidden,
               "adding capabilities needs scripts:grant: #{Enum.join(diff, ", ")}",
               details
             )}
        end
    end
  end

  @auto ~w(enabled max_error_rate_x min_invocations p99_x p99_floor_us steps step_every_s)

  defp auto_rollback(nil), do: {:ok, %{}}

  defp auto_rollback(%{} = a) do
    a = Map.new(a, fn {k, v} -> {to_string(k), v} end)

    ok? =
      Enum.all?(a, fn
        {"steps", s} -> is_list(s) and Enum.all?(s, &(is_integer(&1) and &1 in 1..100))
        {"enabled", e} -> is_boolean(e)
        {"p99_floor_us", f} -> is_integer(f) and f >= 0
        {k, v} when k in @auto -> is_number(v) and v > 0
        _ -> false
      end)

    if ok?,
      do: {:ok, a},
      else:
        {:error,
         Error.new(
           :invalid_input,
           "auto_rollback takes #{Enum.join(@auto, ", ")} (steps: percents 1..100, enabled: boolean)"
         )}
  end

  # the row change of every Op here: end `replaces`, insert the new live row, schedules, config version
  defp put(actor, t, s, v, o) do
    now = DateTime.utc_now()
    if o.replaces, do: finish!(o.replaces, o.replaced_status, now, o.reason)

    attrs = %{
      env_id: t.env_id,
      script_id: s.id,
      script_version_id: v.id,
      track: o.track,
      branch: "",
      rollout_bp: o.rollout_bp,
      status: :active,
      granted_caps: v.manifest["capabilities"] || %{},
      auto_rollback: o.auto_rollback,
      previous_id: o.replaces && o.replaces.id,
      reason: o.reason,
      created_by: actor.id,
      approved_by: o.approved_by
    }

    with {:ok, d} <- Repo.insert(Ecto.Changeset.change(%Deployment{}, attrs)) do
      if o.track == :stable, do: sync_schedules(t.env_id, s, v)
      if o.track == :canary, do: Repo.after_commit(fn -> CanaryMonitor.start(d.id) end)
      committed(t.env_id, [Version.version_key(v, t.env_id)], d.id)
      {:ok, d}
    end
  end

  defp finish!(d, status, now, reason) do
    {:ok, _} =
      Repo.update(
        Ecto.Changeset.change(d, status: status, ended_at: now, reason: reason || d.reason)
      )
  end

  defp committed(env_id, keys, dpl_id) do
    v = Ket.Tenancy.bump_config_version(env_id)
    Repo.after_commit(fn -> changed(env_id, keys, dpl_id, v) end)
  end

  @doc "The live (active, paused or quarantined) deployment of `(env, script, track)` on the env branch, or nil."
  def live(env_id, script_id, track) do
    Repo.one(
      from(d in Deployment,
        where:
          d.env_id == ^env_id and d.script_id == ^script_id and d.track == ^track and
            d.branch == "" and
            d.status in ^Deployment.live()
      )
    )
  end

  # --- rollback, promote, pause, resume ----------------------------------------------------------------------

  @doc "Rolls the stable track back to `to_version_id` (default: the previous deployment's version), or ends the canary."
  def rollback(%Actor{} = actor, t, input) do
    track = input[:track] || :stable

    with {:ok, s} <- Store.get_script(t.project_id, input.script_id),
         {:ok, cur} <- live!(t.env_id, s.id, track) do
      if track == :canary,
        do: end_canary(t, cur, input),
        else: rollback_stable(actor, t, s, cur, input)
    end
  end

  defp end_canary(t, cur, input) do
    finish!(cur, :rolled_back, DateTime.utc_now(), input[:reason] || "canary rolled back")
    committed(t.env_id, [], cur.id)
    {:ok, Repo.reload(cur)}
  end

  defp rollback_stable(actor, t, s, cur, input) do
    with {:ok, v} <- rollback_version(s, cur, input[:to_version_id]),
         {:ok, approved_by} <- gate(actor, t, cur.granted_caps, v.manifest["capabilities"]) do
      put(actor, t, s, v, %{
        track: :stable,
        rollout_bp: 10_000,
        auto_rollback: cur.auto_rollback,
        reason: input[:reason] || "rollback",
        approved_by: approved_by,
        replaces: cur,
        replaced_status: :rolled_back
      })
    end
  end

  defp live!(env_id, script_id, track) do
    case live(env_id, script_id, track) do
      nil ->
        {:error,
         Error.new(:not_found, "no live #{track} deployment of this script in the environment")}

      d ->
        {:ok, d}
    end
  end

  defp rollback_version(s, _cur, to) when is_binary(to), do: ready_version(s, to)

  defp rollback_version(s, %Deployment{previous_id: nil}, nil),
    do:
      {:error,
       Error.new(
         :conflict,
         "#{s.slug} has no previous deployment in this environment; pass to_version_id"
       )}

  defp rollback_version(s, %Deployment{previous_id: prev}, nil) do
    case Repo.get(Deployment, prev) do
      %Deployment{script_version_id: vid} -> ready_version(s, vid)
      nil -> {:error, Error.new(:conflict, "the previous deployment is gone; pass to_version_id")}
    end
  end

  @doc """
  Promotes the active canary to stable in one transaction (03 §9.5); with `rollout_bp` below 10000 it only sets
  the canary's share (a manual rollout step, which restarts the step clock).
  """
  def promote(%Actor{}, t, input) do
    with {:ok, s} <- Store.get_script(t.project_id, input.script_id),
         {:ok, canary} <- live!(t.env_id, s.id, :canary),
         :ok <-
           if(canary.status == :active,
             do: :ok,
             else: {:error, Error.new(:conflict, "the canary is #{canary.status}")}
           ) do
      case input[:rollout_bp] do
        bp when is_integer(bp) and bp < 10_000 -> set_share(t, canary, bp, input[:reason])
        _ -> promote_canary(t, s, canary, input)
      end
    end
  end

  defp set_share(t, canary, bp, reason) do
    {:ok, d} =
      Repo.update(
        Ecto.Changeset.change(canary,
          rollout_bp: bp,
          rollout_at: DateTime.utc_now(),
          reason: reason || canary.reason
        )
      )

    committed(t.env_id, [], d.id)
    {:ok, d}
  end

  defp promote_canary(t, s, canary, input) do
    now = DateTime.utc_now()
    stable = live(t.env_id, s.id, :stable)

    if stable,
      do: finish!(stable, :superseded, now, input[:reason] || "promoted canary #{canary.id}")

    {:ok, d} =
      Repo.update(
        Ecto.Changeset.change(canary,
          track: :stable,
          rollout_bp: 10_000,
          rollout_at: now,
          previous_id: stable && stable.id,
          reason: input[:reason] || canary.reason
        )
      )

    v = Repo.get!(Version, d.script_version_id)
    sync_schedules(t.env_id, s, v)
    committed(t.env_id, [Version.version_key(v, t.env_id)], d.id)
    {:ok, d}
  end

  @doc "Pauses the live deployment of a track: the registry skips it."
  def pause(%Actor{}, t, input), do: set_status(t, input, [:active], :paused, "paused")

  @doc "Resumes a paused or quarantined deployment."
  def resume(%Actor{}, t, input) do
    with {:ok, d} <- set_status(t, input, [:paused, :quarantined], :active, "resumed") do
      v = Repo.get!(Version, d.script_version_id)
      key = Version.version_key(v, t.env_id)
      Repo.after_commit(fn -> each_scripts_node(:release_local, [key]) end)
      {:ok, d}
    end
  end

  defp set_status(t, input, from, to, verb) do
    track = input[:track] || :stable

    with {:ok, s} <- Store.get_script(t.project_id, input.script_id),
         {:ok, d} <- live!(t.env_id, s.id, track) do
      if d.status in from do
        {:ok, d} =
          Repo.update(Ecto.Changeset.change(d, status: to, reason: input[:reason] || d.reason))

        committed(t.env_id, [], d.id)
        {:ok, d}
      else
        {:error,
         Error.new(:conflict, "the #{track} deployment is #{d.status}; nothing to mark #{verb}")}
      end
    end
  end

  # --- list --------------------------------------------------------------------------------------------------

  @doc "The env's deployments, newest first; filters `script_id`, `status`, `track`."
  def list(env_id, opts) do
    from(d in Deployment, where: d.env_id == ^env_id)
    |> filter(:script_id, opts[:script_id])
    |> filter(:status, opts[:status])
    |> filter(:track, opts[:track])
    |> Page.query([desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  defp filter(q, _f, nil), do: q
  defp filter(q, f, v), do: where(q, [d], field(d, ^f) == ^v)

  # --- schedules ---------------------------------------------------------------------------------------------

  # rows of `Ket.Scripts.Schedules`, keyed as its per-tick registry sync keys them (script id, slug), so the two agree
  defp sync_schedules(env_id, %Script{id: script_id, slug: slug}, %Version{} = v) do
    scheds = v.manifest["schedules"] || []
    names = Enum.map(scheds, & &1["name"])

    catch_up =
      for %{"id" => "schedules.cron:" <> n, "options" => %{"catchUp" => true}} <-
            v.manifest["hooks"] || [],
          into: MapSet.new(),
          do: n

    Repo.delete_all(
      from(s in Schedule,
        where: s.env_id == ^env_id and s.script_id == ^script_id and s.name not in ^names
      )
    )

    for %{"name" => n, "cron" => c, "tz" => tz} <- scheds do
      Repo.insert!(
        %Schedule{
          env_id: env_id,
          script_id: script_id,
          name: n,
          script: slug,
          cron: c,
          timezone: tz,
          catch_up: n in catch_up,
          next_run_at: next_run(c, tz)
        },
        on_conflict:
          {:replace, [:script, :cron, :timezone, :catch_up, :next_run_at, :updated_at]},
        conflict_target: [:env_id, :script_id, :name]
      )
    end

    :ok
  end

  @doc false
  # the next minute the cron matches; zones other than UTC need a tz database (absent: computed in UTC)
  def next_run(cron, tz) do
    expr = Expression.parse!(cron)

    at =
      try do
        Expression.next_at(expr, tz)
      rescue
        _ -> Expression.next_at(expr, "Etc/UTC")
      end

    case at do
      %DateTime{} = dt -> dt |> DateTime.shift_zone!("Etc/UTC") |> Map.put(:microsecond, {0, 6})
      # @reboot has no next minute
      :unknown -> DateTime.utc_now() |> Map.put(:microsecond, {0, 6})
    end
  end

  # --- registry ----------------------------------------------------------------------------------------------

  @doc """
  The registry source (`Ket.Scripts.Dispatch.reload/1`): `{:ok, %{version, project_id, org_id, hooks}}` compiled from
  the env's active deployments, or `:none` when it has none.
  """
  @spec fetch(String.t()) :: {:ok, map()} | :none
  def fetch(env_id) do
    with %{} = env <- Ket.Tenancy.get_environment(env_id),
         %{} = prj <- Ket.Tenancy.get_project(env.project_id),
         [_ | _] = rows <- active(env_id) do
      hooks = rows |> Enum.map(fn {_, v, _} -> v.id end) |> Enum.uniq() |> hooks_by_version()

      handlers =
        rows
        |> Enum.group_by(fn {_, _, s} -> s.id end)
        |> Enum.flat_map(fn {_, rs} -> script_handlers(env_id, rs, hooks) end)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      {:ok,
       %{
         version: env.config_version,
         project_id: env.project_id,
         org_id: prj.org_id,
         hooks: handlers
       }}
    else
      _ -> :none
    end
  end

  defp active(env_id) do
    Repo.all(
      from(d in Deployment,
        join: v in Version,
        on: v.id == d.script_version_id,
        join: s in Script,
        on: s.id == d.script_id,
        where:
          d.env_id == ^env_id and d.status == :active and d.branch == "" and is_nil(s.deleted_at),
        select: {d, v, s}
      )
    )
  end

  defp hooks_by_version(ids),
    do:
      Repo.all(from(h in Hook, where: h.script_version_id in ^ids))
      |> Enum.group_by(& &1.script_version_id)

  defp script_handlers(env_id, rows, hooks) do
    stable = Enum.find(rows, fn {d, _, _} -> d.track == :stable end)
    canary = Enum.find(rows, fn {d, _, _} -> d.track == :canary end)
    {base, can} = if stable, do: {stable, canary}, else: {canary, nil}
    {d, v, s} = base

    can_hooks =
      if can,
        do: MapSet.new(Map.get(hooks, elem(can, 1).id, []), & &1.hook_id),
        else: MapSet.new()

    for h <- Map.get(hooks, v.id, []),
        # a cron handler without a schedule never runs (the manifest warns) and would fail Dispatch.install
        (schedule = schedule(v, h)) != :missing do
      canary_target = if can && MapSet.member?(can_hooks, h.hook_id), do: target(env_id, can)
      o = h.options

      {h.hook_id,
       %{
         script: s.slug,
         script_id: s.id,
         priority: h.priority,
         stable: target(env_id, {d, v, s}),
         canary: canary_target,
         canary_bp: if(canary_target, do: elem(can, 0).rollout_bp, else: 0),
         prefilter: nil,
         sample: o["sample"],
         timeout_ms: o["timeoutMs"],
         decide: "decide" in List.wrap(d.granted_caps["ai"]),
         fail_mode: if(o["onError"] == "closed", do: :closed),
         durable: h.durable,
         ttl_ms: o["ttlMs"],
         auth: auth(o["auth"]),
         cors: cors(o["cors"]),
         rate_limit: rate(o["rateLimit"]),
         schedule: schedule
       }}
    end
  end

  # the `schedule` `Ket.Scripts.Schedules` reads off a `schedules.cron:<name>` handler, from the version's manifest
  defp schedule(v, %{hook_id: id, options: o}) do
    case HookCatalog.parse_id(id) do
      {:ok, %{family: "schedules.cron", key: name}} ->
        case Enum.find(v.manifest["schedules"] || [], &(&1["name"] == name)) do
          %{"cron" => c} = s -> %{cron: c, timezone: s["tz"], catch_up: o["catchUp"] == true}
          nil -> :missing
        end

      _ ->
        nil
    end
  end

  defp target(env_id, {d, v, _s}) do
    member =
      Enum.find(
        [d.approved_by, d.created_by],
        &(is_binary(&1) and String.starts_with?(&1, "mem_"))
      )

    %{
      deployment_id: d.id,
      version_key: Version.version_key(v, env_id),
      scv_id: v.id,
      capabilities: Capabilities.grants(d.granted_caps),
      on_behalf_of: member
    }
  end

  defp auth("sk"), do: :sk
  defp auth("pk"), do: :pk
  defp auth("pk_verified"), do: :pk_verified
  defp auth(_), do: nil

  defp cors(%{"origins" => o} = c),
    do: %{
      origins: o,
      credentials: c["credentials"] == true,
      expose: c["expose"] || [],
      max_age: c["maxAge"]
    }

  defp cors(_), do: nil

  defp rate(%{"perSecond" => r} = l),
    do: %{
      rate: r,
      burst: l["burst"] || max(1, ceil(r)),
      by: %{"key" => :key, "user" => :user}[l["by"]] || :ip
    }

  defp rate(_), do: nil

  # --- after commit ------------------------------------------------------------------------------------------

  @doc """
  Re-installs `env_id`'s registry on every node, announces the deploy and prewarms `keys` (call after commit).
  """
  def changed(env_id, keys \\ [], dpl_id \\ nil, version \\ nil) do
    case Dispatch.reload(env_id) do
      {:ok, _} -> :ok
      {:error, e} -> Logger.error("scripts registry reload of #{env_id} failed: #{e.message}")
    end

    if Process.whereis(Ket.PubSub) do
      for k <- keys,
          do:
            Phoenix.PubSub.broadcast(
              Ket.PubSub,
              "deploy:" <> env_id,
              {:script_deployed, env_id, dpl_id, k}
            )

      if version,
        do:
          Phoenix.PubSub.broadcast(
            Ket.PubSub,
            "cfg:" <> env_id,
            {:cfg_changed, :scripts, version}
          )
    end

    if keys != [], do: each_scripts_node(:prewarm_local, [keys])
    :ok
  end

  defp each_scripts_node(fun, args) do
    Ket.Cluster.members(:scripts)
    |> Task.async_stream(
      fn
        n when n == node() -> apply(__MODULE__, fun, args)
        n -> :erpc.call(n, __MODULE__, fun, args, 6_000)
      end,
      timeout: 6_500,
      on_timeout: :kill_task
    )
    |> Stream.run()
  catch
    kind, reason -> Logger.warning("scripts node call #{fun} failed: #{inspect({kind, reason})}")
  end

  @doc false
  def prewarm_local(keys),
    do: if(Process.whereis(Runtime), do: Runtime.prewarm(keys, 5_000), else: %{})

  @doc false
  def release_local(key), do: if(Process.whereis(Runtime), do: Runtime.release(key), else: :ok)

  # --- canary verdicts (03 §9.5) -----------------------------------------------------------------------------

  @doc """
  Applies a `Ket.Scripts.Canary` verdict to canary `d` as actor `system` in one transaction, when it is still the
  active canary: `:rollback` (→ `rolled_back`), `{:step, bp}` (new share, step clock reset) or `:promote` (the
  canary becomes stable). Audited (`scripts.canary_rollback`, `scripts.canary_step`, `scripts.canary_promote`);
  after commit: telemetry `[:ket, :scripts, :canary]` (`outcome`), PubSub `deploy:<env_id>` `{:script_canary,
  outcome, env_id, dpl_id, reason}`, and a warning log on a rollback (the alert). `{:ok, outcome}`.
  """
  def canary_act(%Deployment{id: id}, action, reason, now) do
    Repo.transact_write(fn ->
      case Repo.get(Deployment, id) do
        %Deployment{track: :canary, branch: "", status: :active} = d ->
          act(d, action, reason, now)

        _ ->
          {:ok, :done}
      end
    end)
  end

  defp act(d, :rollback, reason, now) do
    finish!(d, :rolled_back, now, "auto-rollback: " <> reason)
    committed(d.env_id, [], d.id)

    verdict_done(d, :rolled_back, "scripts.canary_rollback", reason, %{
      "status" => ["active", "rolled_back"]
    })
  end

  defp act(d, {:step, bp}, reason, now) do
    {:ok, _} = Repo.update(Ecto.Changeset.change(d, rollout_bp: bp, rollout_at: now))
    committed(d.env_id, [], d.id)

    verdict_done(d, {:stepped, bp}, "scripts.canary_step", reason, %{
      "rollout_bp" => [d.rollout_bp, bp]
    })
  end

  defp act(d, :promote, reason, _now) do
    env = Ket.Tenancy.get_environment(d.env_id)

    with {:ok, _} <-
           promote(@system, %{env_id: d.env_id, project_id: env.project_id}, %{
             script_id: d.script_id,
             reason: "auto-promoted: " <> reason
           }) do
      verdict_done(d, :promoted, "scripts.canary_promote", reason, %{
        "track" => ["canary", "stable"]
      })
    end
  end

  defp verdict_done(d, outcome, op, reason, changes) do
    system_audit(d.env_id, d.id, op, Map.put(changes, "reason", [nil, reason]))
    tag = if is_tuple(outcome), do: elem(outcome, 0), else: outcome

    Repo.after_commit(fn ->
      meta = %{env_id: d.env_id, deployment_id: d.id, script_id: d.script_id, reason: reason}
      :telemetry.execute([:ket, :scripts, :canary], %{}, Map.put(meta, :outcome, tag))

      if tag == :rolled_back,
        do: Logger.warning("scripts canary #{d.id} in #{d.env_id} rolled back: #{reason}")

      if Process.whereis(Ket.PubSub),
        do:
          Phoenix.PubSub.broadcast(
            Ket.PubSub,
            "deploy:" <> d.env_id,
            {:script_canary, tag, d.env_id, d.id, reason}
          )
    end)

    {:ok, outcome}
  end

  defp system_audit(env_id, resource_id, op, changes) do
    env = Ket.Tenancy.get_environment(env_id)
    prj = env && Ket.Tenancy.get_project(env.project_id)

    {:ok, _} =
      Ket.Audit.record(%{
        org_id: prj.org_id,
        project_id: prj.id,
        env_id: env_id,
        actor_kind: "system",
        actor_id: "system",
        op: op,
        resource_type: "scripts",
        resource_id: resource_id,
        changes: changes
      })
  end

  # --- quarantine (03 §3.4) ----------------------------------------------------------------------------------

  @doc false
  # a child spec entry: attaches the watchdog's quarantine event once per node, then exits
  def attach do
    :telemetry.attach(
      {__MODULE__, :quarantine},
      [:ket, :scripts, :quarantine],
      &__MODULE__.on_quarantine/4,
      nil
    )

    :ignore
  end

  @doc false
  def on_quarantine(_event, _measurements, %{version_key: key}, _config) do
    with [scv, _sha, "env_" <> _ = env_id] <- String.split(key, ":"),
         {:ok, _} <- Ket.ID.decode(scv, "scv"),
         {:ok, _} <- Ket.ID.decode(env_id, "env") do
      Task.Supervisor.start_child(Ket.Scripts.Build.Tasks, fn -> quarantine(env_id, scv) end)
    end

    :ok
  end

  def on_quarantine(_, _, _, _), do: :ok

  @doc "Marks the active deployments of version `scv` in `env_id` `quarantined` (actor `system`, audited)."
  def quarantine(env_id, scv) do
    {:ok, ids} =
      Repo.transact_write(fn ->
        ds =
          Repo.all(
            from(d in Deployment,
              where: d.env_id == ^env_id and d.script_version_id == ^scv and d.status == :active
            )
          )

        for d <- ds do
          {:ok, _} =
            Repo.update(
              Ecto.Changeset.change(d,
                status: :quarantined,
                reason: "quarantined after repeated watchdog kills"
              )
            )

          system_audit(env_id, d.id, "scripts.quarantine", %{
            "status" => ["active", "quarantined"],
            "script_version_id" => [nil, scv]
          })
        end

        if ds != [], do: committed(env_id, [], nil)
        {:ok, Enum.map(ds, & &1.id)}
      end)

    for id <- ids,
        do:
          :telemetry.execute([:ket, :scripts, :deployment, :quarantined], %{}, %{
            env_id: env_id,
            deployment_id: id
          })

    {:ok, ids}
  end
end
