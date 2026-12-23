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
  hook. shortcut: hooks only the canary registers are installed at promotion. Branch deployments (`branch` set, stable
  track only, 03 §21.7, `Ket.Scripts.BranchRouting`) add `routing` (`BranchRouting.compile/3`): per hook and script
  the in-scope enabled branch flags and the branch handlers they may route to; a hook only a branch handles is in
  `routing` alone.

  Git (03 §21.4, #159): `deploy/3`, `rollback/3` and the canary's auto-rollback record the change as a commit on
  `env/<env>` (`Ket.Scripts.GitDeploy.record/3`); in an environment that requires approval, `deploy/3` (and a
  rollback to an explicit version) writes a deploy request instead of going live.
  """
  import Ecto.Query

  require Logger

  alias Ket.{Actor, Error, Repo}
  alias Ket.Repo.Page

  alias Ket.Scripts.{
    BranchRouting,
    Capabilities,
    Deployment,
    Dispatch,
    External,
    GitDeploy,
    Hook,
    HookCatalog,
    JourneyNode,
    Runtime,
    Schedules,
    Script,
    Store,
    Version
  }

  alias Ket.Scripts.Jobs.CanaryMonitor
  alias Ket.Scripts.Schedules.Schedule

  @system %Actor{kind: :system, id: "system"}

  # --- deploy ------------------------------------------------------------------------------------------------

  @doc """
  Deploys `input.version_id` of `input.script_id` to the target env (see the moduledoc) and records it as a commit
  on `env/<env>` (03 §21.4). In an environment that requires approval for `scripts:deploy` (01 §4.5) nothing goes
  live: the commit is written and a pending deploy request is returned instead (`{:ok, %DeployRequest{}}`).
  """
  # `input.commit`: the env branch commit of this deploy, already on the project's forge (14 §7.3)
  def deploy(%Actor{} = actor, t, input) do
    if GitDeploy.protected?(env(t)),
      do: request(actor, t, input, input[:track] || :stable),
      else: deploy_recorded(actor, t, input)
  end

  defp deploy_recorded(actor, t, input) do
    with {:ok, d} <- deploy_now(actor, t, input) do
      s = Repo.get!(Script, d.script_id)
      v = Repo.get!(Version, d.script_version_id)

      GitDeploy.record(actor.id, t.env_id, message(s, v, d.track, input[:reason]),
        commit: input[:commit]
      )

      {:ok, d}
    end
  end

  @doc """
  What `deploy/3` (or, with `to_version_id`, a rollback to an explicit version) would commit to `env/<env>`, after
  every check it makes: `{:ok, %{slug, tree, message}}`. For a write that has to reach the project's forge before it
  takes effect here (14 §7.3).
  """
  @spec preview(Actor.t(), map(), map()) ::
          {:ok, %{slug: String.t(), tree: binary(), message: String.t()}} | {:error, Error.t()}
  def preview(%Actor{} = actor, t, input) do
    track = input[:track] || :stable

    checked =
      if GitDeploy.protected?(env(t)),
        do: request_plan(t, input, track),
        else: deploy_plan(actor, t, input, track)

    with {:ok, %{script: s, version: v} = p} <- checked do
      message =
        case p do
          %{change: c} -> GitDeploy.request_message(c)
          _ -> message(s, v, track, input[:reason])
        end

      {:ok, %{slug: s.slug, tree: GitDeploy.tree_sha(v), message: message}}
    end
  end

  # the deploy request of a dashboard/API deploy to a protected env: same checks as a deploy, then the request
  defp request(actor, t, input, track) do
    with {:ok, p} <- request_plan(t, input, track) do
      GitDeploy.propose(actor, env(t), p.change, p.cap_diff,
        source: :dashboard,
        message: input[:reason],
        commit: input[:commit]
      )
    end
  end

  defp request_plan(t, input, track) do
    with {:ok, s} <- Store.get_script(t.project_id, input[:script_id]),
         {:ok, v} <- ready_version(s, input[:version_id] || input[:to_version_id]),
         :ok <- plugin_track(v, track),
         :ok <- deploy_checks(t, s, v),
         stable = live(t.env_id, s.id, :stable),
         :ok <- canary_base(track, stable),
         {:ok, auto} <- auto_rollback(input[:auto_rollback]) do
      change = %{
        "op" => "deploy",
        "script" => s.id,
        "slug" => s.slug,
        "version" => v.id,
        "track" => Atom.to_string(track),
        "rollout_bp" => input[:rollout_bp] || if(track == :canary, do: 1_000, else: 10_000),
        "auto_rollback" => auto,
        "base" => live_version(t.env_id, s.id, track)
      }

      diff = Capabilities.escalation(stable && stable.granted_caps, v.manifest["capabilities"])
      cap_diff = if diff == [], do: %{}, else: %{s.slug => diff}
      {:ok, %{script: s, version: v, change: change, cap_diff: cap_diff}}
    end
  end

  defp env(%{env: %{} = env}), do: env
  defp env(t), do: Ket.Tenancy.get_environment(t.env_id)

  defp live_version(env_id, script_id, track) do
    case live(env_id, script_id, track) do
      nil -> nil
      d -> d.script_version_id
    end
  end

  defp message(s, v, track, reason) do
    head = "deploy scripts/#{s.slug} v#{v.number} (#{track})"
    if reason, do: head <> "\n\n" <> reason, else: head
  end

  @doc """
  The deploy itself, without the approval gate or the git record (the pipeline of `Ket.Scripts.GitDeploy` and
  approved deploy requests call it). Internal input keys: `created_by`, `approved_by` (override the actor's).
  """
  def deploy_now(%Actor{} = actor, t, input) do
    track = input[:track] || :stable
    branch = input[:branch] || ""

    with {:ok, %{script: s, version: v} = p} <- deploy_plan(actor, t, input, track) do
      put(actor, t, s, v, %{
        track: track,
        rollout_bp: input[:rollout_bp] || if(track == :canary, do: 1_000, else: 10_000),
        auto_rollback: p.auto,
        reason: input[:reason],
        approved_by: input[:approved_by] || p.approved_by,
        created_by: input[:created_by],
        branch: branch,
        replaces: live(t.env_id, s.id, track, branch),
        replaced_status: :superseded
      })
    end
  end

  defp deploy_plan(actor, t, input, track) do
    with {:ok, s} <- Store.get_script(t.project_id, input.script_id),
         {:ok, v} <- ready_version(s, input[:version_id] || input[:to_version_id]),
         :ok <- plugin_track(v, track),
         :ok <- deploy_checks(t, s, v),
         stable = live(t.env_id, s.id, :stable),
         :ok <- canary_base(track, stable),
         {:ok, approved_by} <-
           gate(actor, t, stable && stable.granted_caps, v.manifest["capabilities"]),
         {:ok, auto} <- auto_rollback(input[:auto_rollback]) do
      {:ok, %{script: s, version: v, approved_by: approved_by, auto: auto}}
    end
  end

  # checks other contexts own (`config :ket, Ket.Scripts.Deployments, deploy_checks: [mod]`, each
  # `mod.check_deploy(target, script_id, hook_ids) :: :ok | {:error, %Ket.Error{}}`): the custom AI provider's
  # conversion hooks (04 §4.4, `Ket.AI.Adapter.Custom`)
  defp deploy_checks(t, s, v) do
    ids = for %{"id" => id} <- List.wrap((v.manifest || %{})["hooks"]), do: id

    # 12 §5.1: an external version's integration must work in the target env
    with :ok <- External.check_deploy(t, v), do: plugged_checks(t, s, ids)
  end

  defp plugged_checks(t, s, ids) do
    :ket
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:deploy_checks, [])
    |> Enum.reduce_while(:ok, fn mod, :ok ->
      case mod.check_deploy(t, s.id, ids) do
        :ok -> {:cont, :ok}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  @doc """
  Ends the live deployment of `(script, track)` (of `branch`, default the env set) in the target env (`superseded`),
  e.g. its dir was removed.
  """
  def end_live(t, script_id, track, reason, branch \\ "") do
    case live(t.env_id, script_id, track, branch) do
      nil ->
        {:ok, nil}

      d ->
        finish!(d, :superseded, DateTime.utc_now(), reason)
        committed(t.env_id, [], d.id)
        {:ok, Repo.reload(d)}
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

  # 03 §13: a plugin runs one version at a time, so it deploys on the stable track only
  defp plugin_track(%Version{elixir_module: "plugin:" <> _}, :canary),
    do: {:error, Error.new(:invalid_input, "a plugin version deploys on the stable track only")}

  defp plugin_track(_v, _track), do: :ok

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
          Ket.Actor.model?(actor) ->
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
      branch: o[:branch] || "",
      rollout_bp: o.rollout_bp,
      status: :active,
      granted_caps: v.manifest["capabilities"] || %{},
      auto_rollback: o.auto_rollback,
      previous_id: o.replaces && o.replaces.id,
      reason: o.reason,
      created_by: o[:created_by] || actor.id,
      approved_by: o.approved_by
    }

    # a concurrent deploy took the slot: `conflict`, retryable
    cs =
      %Deployment{}
      |> Ecto.Changeset.change(attrs)
      |> Ecto.Changeset.unique_constraint(:track, name: :script_deployments_one_active)

    with {:ok, d} <- Repo.insert(cs) do
      # shortcut: a branch deployment's cron hooks are not scheduled (no user to route by); env-set ones are
      if o.track == :stable and attrs.branch == "", do: sync_schedules(t.env_id, s, v)
      if o.track == :canary, do: Repo.after_commit(fn -> CanaryMonitor.start(d.id) end)
      committed(t.env_id, [Version.version_key(v, t.env_id)], d.id)
      Repo.after_commit(fn -> annotate(t, s, v, o) end)

      # 22 §19: every version going live is an automatic `script_deploy` annotation
      :ok =
        webhook("script.deployed", d, %{
          slug: s.slug,
          version: v.number,
          track: o.track,
          branch: attrs.branch,
          rollout_bp: o.rollout_bp,
          rollback: o.replaced_status == :rolled_back,
          reason: o.reason
        })

      {:ok, d}
    end
  end

  # 12 §7.4: deploys and rollbacks as Grafana annotations (never blocks the deploy)
  defp annotate(t, s, v, o) do
    verb = if o.replaced_status == :rolled_back, do: "Rolled back", else: "Deployed"
    track = if o.track == :stable, do: "", else: " (#{o.track})"

    Ket.Integrations.annotate(
      Map.take(t, [:org_id, :project_id, :env_id]),
      "deploys",
      %{text: "#{verb} #{s.slug} v#{v.number}#{track}", tags: ["script:" <> s.slug]}
    )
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

  @doc """
  The live (active, paused or quarantined) deployment of `(env, script, track)` of `branch` (default `""`: the env
  set), or nil.
  """
  def live(env_id, script_id, track, branch \\ "") do
    Repo.one(
      from(d in Deployment,
        where:
          d.env_id == ^env_id and d.script_id == ^script_id and d.track == ^track and
            d.branch == ^branch and
            d.status in ^Deployment.live()
      )
    )
  end

  # --- rollback, promote, pause, resume ----------------------------------------------------------------------

  @doc "Rolls the stable track back to `to_version_id` (default: the previous deployment's version), or ends the canary."
  # an explicit `to_version_id` on a protected env is a deploy of an arbitrary version: it waits for approval
  def rollback(%Actor{} = actor, t, input) do
    track = input[:track] || :stable

    if track == :stable and is_binary(input[:to_version_id]) and GitDeploy.protected?(env(t)),
      do: request(actor, t, input, :stable),
      else: rollback_recorded(actor, t, input, track)
  end

  defp rollback_recorded(actor, t, input, track) do
    with {:ok, s} <- Store.get_script(t.project_id, input.script_id),
         {:ok, cur} <- live!(t.env_id, s.id, track),
         {:ok, d} <-
           if(track == :canary,
             do: end_canary(t, cur, input),
             else: rollback_stable(actor, t, s, cur, input)
           ) do
      GitDeploy.record(actor.id, t.env_id, "rollback scripts/#{s.slug} (#{track})")
      {:ok, d}
    end
  end

  defp end_canary(t, cur, input) do
    finish!(cur, :rolled_back, DateTime.utc_now(), input[:reason] || "canary rolled back")
    committed(t.env_id, [], cur.id)
    {:ok, Repo.reload(cur)}
  end

  defp rollback_stable(actor, t, s, cur, input) do
    with {:ok, v} <- rollback_version(s, cur, input[:to_version_id]),
         # the version going live must pass the same checks as a deploy (04 §4.4 custom providers)
         :ok <- deploy_checks(t, s, v),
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

  @doc "Whether version `scv_id` was ever deployed to a non-production environment (the agent's prod guard, 07 §5.9)."
  @spec deployed_outside_production?(String.t()) :: boolean()
  def deployed_outside_production?(scv_id) do
    match?({:ok, _}, Ket.ID.decode(scv_id, "scv")) and
      from(d in Deployment,
        where: d.script_version_id == ^scv_id,
        distinct: true,
        select: d.env_id
      )
      |> Repo.all()
      |> Enum.any?(fn env_id ->
        match?(%{kind: kind} when kind != :production, Ket.Tenancy.get_environment(env_id))
      end)
  end

  # --- schedules ---------------------------------------------------------------------------------------------

  # rows of `Ket.Scripts.Schedules`, keyed as its per-tick registry sync keys them (script id, slug), so the two agree
  defp sync_schedules(env_id, %Script{id: script_id, slug: slug}, %Version{} = v) do
    # a schedule the registry would leave out (an invalid one from an older build) gets no row either
    scheds = Enum.filter(v.manifest["schedules"] || [], &valid_schedule?/1)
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

    have =
      Map.new(
        Repo.all(from(s in Schedule, where: s.env_id == ^env_id and s.script_id == ^script_id)),
        &{&1.name, &1}
      )

    # like Schedules.sync: next_run_at moves only when the cron or zone changed, so a due or catch-up run survives
    for %{"name" => n, "cron" => c, "tz" => tz} <- scheds do
      fields = %{script: slug, cron: c, timezone: tz, catch_up: n in catch_up}
      put_schedule(have[n], fields, %{env_id: env_id, script_id: script_id, name: n})
    end

    :ok
  end

  defp put_schedule(nil, f, key) do
    Repo.insert!(
      struct(
        Schedule,
        f |> Map.merge(key) |> Map.put(:next_run_at, next_run(f.cron, f.timezone))
      ),
      on_conflict: :nothing,
      conflict_target: [:env_id, :script_id, :name]
    )
  end

  defp put_schedule(%{cron: c, timezone: tz} = row, %{cron: c, timezone: tz} = f, _key),
    do: Repo.update!(Ecto.Changeset.change(row, f))

  defp put_schedule(row, f, _key),
    do:
      Repo.update!(
        Ecto.Changeset.change(row, Map.put(f, :next_run_at, next_run(f.cron, f.timezone)))
      )

  defp valid_schedule?(%{"cron" => c} = s), do: match?({:ok, _, _}, Schedules.check(c, s["tz"]))
  defp valid_schedule?(_s), do: false

  @doc false
  # the next occurrence after `now` (`Ket.Scripts.Schedules.next_after/3`: DST gaps and repeated hours resolved)
  def next_run(cron, tz, now \\ DateTime.utc_now()) do
    {:ok, expr, tz} = Schedules.check(cron, tz)
    Schedules.next_after(expr, tz, now)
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
         {rows, branch_rows} <-
           Enum.split_with(active(env_id), fn {d, _, _} -> d.branch == "" end),
         true <- rows != [] or branch_rows != [] do
      hooks =
        (rows ++ branch_rows)
        |> Enum.map(fn {_, v, _} -> v.id end)
        |> Enum.uniq()
        |> hooks_by_version()

      handlers =
        rows
        |> Enum.group_by(fn {_, _, s} -> s.id end)
        |> Enum.flat_map(fn {_, rs} -> script_handlers(env_id, rs, hooks) end)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      # branch deployments are stable-only: one row per (branch, script)
      branches =
        for {d, _, s} = row <- branch_rows,
            do: {d.branch, s.slug, script_handlers(env_id, [row], hooks)}

      # without branch deployments every route falls back to the env set: nothing to route
      routing =
        if branch_rows == [],
          do: %{},
          else: BranchRouting.compile(handlers, branches, Ket.Flags.Store.list(env_id))

      {:ok,
       %{
         version: env.config_version,
         project_id: env.project_id,
         org_id: prj.org_id,
         hooks: handlers,
         routing: routing
       }}
    else
      _ -> :none
    end
  end

  @doc "The envs with a live deployment (the registry's boot load, `Ket.Scripts.Dispatch.Registry`)."
  @spec live_envs() :: [String.t()]
  def live_envs do
    Repo.all(
      from(d in Deployment,
        where: d.status == :active,
        distinct: true,
        select: d.env_id
      )
    )
  end

  @doc """
  The hook ids registered by the project's live deployments (active, not branch deployments): one row per
  (environment, deployment, hook id) with the script's slug, name, id, version number and track, ordered by hook id.
  """
  @spec project_hooks(String.t()) :: [map()]
  def project_hooks(project_id) do
    Repo.all(
      from(d in Deployment,
        join: s in Script,
        on: s.id == d.script_id,
        join: v in Version,
        on: v.id == d.script_version_id,
        join: h in Hook,
        on: h.script_version_id == v.id,
        where:
          s.project_id == ^project_id and d.status == :active and d.branch == "" and
            is_nil(s.deleted_at),
        order_by: [h.hook_id, s.slug, d.env_id, d.track],
        select: %{
          hook: h.hook_id,
          env_id: d.env_id,
          script: s.slug,
          script_name: s.name,
          script_id: s.id,
          version: v.number,
          track: d.track
        }
      )
    )
  end

  @doc "The env's active deployments with their versions and scripts: `[{deployment, version, script}]`."
  @spec active(String.t()) :: [{Deployment.t(), Version.t(), Script.t()}]
  def active(env_id) do
    Repo.all(
      from(d in Deployment,
        join: v in Version,
        on: v.id == d.script_version_id,
        join: s in Script,
        on: s.id == d.script_id,
        where: d.env_id == ^env_id and d.status == :active and is_nil(s.deleted_at),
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
      if can, do: Map.new(Map.get(hooks, elem(can, 1).id, []), &{&1.hook_id, &1}), else: %{}

    for h <- Map.get(hooks, v.id, []),
        # a cron handler without a schedule never runs (the manifest warns) and would fail Dispatch.install
        (schedule = schedule(v, h)) != :missing do
      canary_target = canary_target(env_id, can, can_hooks[h.hook_id])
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
         decide: Capabilities.decide?(d.granted_caps),
         durable: h.durable,
         schedule: schedule,
         # 03 §6.4: part of the hook output cache key
         reg_index: reg_index(v, h.hook_id)
       }
       |> Map.merge(handler_options(o))}
    end
  end

  defp canary_target(_env_id, _can, nil), do: nil

  # 03 §6.4: the canary version's own deps, TTL and registration index (Ket.Scripts.Dispatch merges them in)
  defp canary_target(env_id, {_d, v, _s} = can, h) do
    o = handler_options(h.options)

    env_id
    |> target(can)
    |> Map.put(:cache, %{
      deps: o.deps,
      cache_ttl_ms: o.cache_ttl_ms,
      reg_index: reg_index(v, h.hook_id)
    })
  end

  @doc false
  # the registry shapes of a hook's (JS-named) options; Elixir handlers reuse them (Ket.Scripts.ElixirHooks)
  def handler_options(o) do
    node = node_def(o["node"])

    %{
      sample: o["sample"],
      # a custom journey node's own timeout bounds its invocation (05 §11.1.1)
      timeout_ms: o["timeoutMs"] || (node && node["timeoutMs"]),
      fail_mode: if(o["onError"] == "closed", do: :closed),
      ttl_ms: o["ttlMs"],
      auth: auth(o["auth"]),
      cors: cors(o["cors"]),
      rate_limit: rate(o["rateLimit"]),
      # ai.* hooks: full request messages in the ctx (04 §7.3)
      needs: if("messages" in List.wrap(o["needs"]), do: ["messages"]),
      # 03 §6.4 (R-27): the hook output cache; a list (even empty) turns it on
      deps: if(is_list(o["deps"]), do: o["deps"]),
      cache_ttl_ms: o["cacheTtlMs"],
      # messaging.provider.send:<slug>: the script email provider's definition (05 §11.4.1)
      provider: o["provider"],
      # journeys.node:<slug> (05 §11.1.1): the node definition, normalized
      node: node
    }
  end

  defp node_def(nil), do: nil

  defp node_def(d) do
    case JourneyNode.normalize(d) do
      {:ok, n} -> n
      {:error, _} -> nil
    end
  end

  # the hook's position in the version's manifest (registration order)
  defp reg_index(v, hook_id),
    do: Enum.find_index(v.manifest["hooks"] || [], &(&1["id"] == hook_id)) || 0

  # the `schedule` `Ket.Scripts.Schedules` reads off a `schedules.cron:<name>` handler, from the version's manifest
  defp schedule(v, %{hook_id: id, options: o}) do
    case HookCatalog.parse_id(id) do
      {:ok, %{family: "schedules.cron", key: name}} ->
        # an invalid schedule (an older build) is left out like a missing one, not a failed install
        s = Enum.find(v.manifest["schedules"] || [], &(&1["name"] == name))

        if s && valid_schedule?(s),
          do: %{cron: s["cron"], timezone: s["tz"], catch_up: o["catchUp"] == true},
          else: :missing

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

    Map.merge(
      %{
        deployment_id: d.id,
        version_key: Version.version_key(v, env_id),
        scv_id: v.id,
        capabilities: Capabilities.grants(d.granted_caps),
        # the approved manifest: the bridge's fine-grained checks (03 §9.4) narrow `capabilities` with it
        grants: d.granted_caps,
        on_behalf_of: member
      },
      runtime(v)
    )
  end

  # 03 §13: an Elixir version runs in the dispatching BEAM, loading its stored archive there on first use
  # 12 §5: an external version is sent to its integration
  defp runtime(%Version{manifest: %{"external" => _}} = v), do: External.target(v)
  defp runtime(%Version{elixir_module: nil}), do: %{}
  defp runtime(%Version{elixir_module: "plugin:" <> _}), do: %{runtime: :elixir}

  defp runtime(%Version{bundle_sha256: sha}),
    do: %{runtime: :elixir, archive: %{sha256: Base.encode16(sha, case: :lower)}}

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
  Loads the registry of every env with a live deployment that this node does not hold: after a full restart no
  peer has rows to sync, so without this nothing would dispatch (or fire on a schedule) until the next deploy.
  The scheduler calls it every tick; an installed registry broadcasts to the other nodes.
  """
  @spec reload_unloaded() :: [String.t()]
  def reload_unloaded do
    held = MapSet.new(Dispatch.Registry.envs())

    for env_id <-
          Repo.all(
            from(d in Deployment, where: d.status == :active, distinct: true, select: d.env_id)
          ),
        not MapSet.member?(held, env_id) do
      case Dispatch.reload(env_id) do
        {:ok, _} -> :ok
        {:error, e} -> Logger.error("scripts registry reload of #{env_id} failed: #{e.message}")
      end

      env_id
    end
  end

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

    # an Elixir key (`scv_<id>` or `plugin:<app>`) has no workerd bundle to prewarm
    js = Enum.filter(keys, &match?([_, _, _], String.split(&1, ":")))
    if js != [], do: each_scripts_node(:prewarm_local, [js])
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
    GitDeploy.record("system", d.env_id, "auto-rollback of canary #{d.id}: #{reason}")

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

    bp =
      case outcome do
        {:stepped, bp} -> bp
        :promoted -> 10_000
        _ -> d.rollout_bp
      end

    # in the verdict's transaction: the alert commits with the verdict or not at all
    webhook("script.canary_#{tag}", d, %{rollout_bp: bp, outcome: to_string(tag), reason: reason})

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

  # the alert as a webhook event of the env (03 §9.5), enqueued inside the caller's transaction; shortcut: without
  # a running Oban (an Op or a check in a test) the event is skipped
  defp webhook(type, d, object) do
    object =
      Map.merge(
        %{deployment_id: d.id, script_id: d.script_id, script_version_id: d.script_version_id},
        object
      )

    if Oban.whereis(Oban), do: Ket.Webhooks.enqueue(type, d.env_id, @system, object), else: :ok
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
    ids = take_down(env_id, scv, :quarantined, "quarantined after repeated watchdog kills")

    for id <- ids do
      :telemetry.execute([:ket, :scripts, :deployment, :quarantined], %{}, %{
        env_id: env_id,
        deployment_id: id
      })
    end

    {:ok, ids}
  end

  @doc """
  Pauses the active deployments of version `scv` in `env_id` for `reason` (actor `system`, audited): the external
  tool answered 410 for its route (12 §5.3). `scripts.resume` turns them on again.
  """
  @spec pause_version(String.t(), String.t(), String.t()) :: {:ok, [String.t()]}
  def pause_version(env_id, scv, reason), do: {:ok, take_down(env_id, scv, :paused, reason)}

  defp take_down(env_id, scv, status, reason) do
    op = if status == :paused, do: "scripts.pause", else: "scripts.quarantine"

    {:ok, ds} =
      Repo.transact_write(fn ->
        ds =
          Repo.all(
            from(d in Deployment,
              where: d.env_id == ^env_id and d.script_version_id == ^scv and d.status == :active
            )
          )

        # conditional on `active`: a concurrent call from another node changes the row once, so one
        # audit row and one alert
        ds =
          Enum.filter(ds, fn d ->
            {n, _} =
              Repo.update_all(
                from(x in Deployment, where: x.id == ^d.id and x.status == :active),
                set: [status: status, reason: reason]
              )

            n == 1
          end)

        for d <- ds do
          system_audit(env_id, d.id, op, %{
            "status" => ["active", to_string(status)],
            "reason" => [d.reason, reason],
            "script_version_id" => [nil, scv]
          })

          announce(status, d, reason)
        end

        if ds != [], do: committed(env_id, [], nil)
        {:ok, ds}
      end)

    Enum.map(ds, & &1.id)
  end

  defp announce(:quarantined, d, reason),
    do:
      webhook("script.quarantined", d, %{
        track: to_string(d.track),
        outcome: "quarantined",
        reason: reason
      })

  # a paused route is announced by its integration's `integration.failing`
  defp announce(:paused, _d, _reason), do: :ok
end
