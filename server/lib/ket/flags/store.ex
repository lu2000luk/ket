defmodule Ket.Flags.Store do
  @moduledoc """
  Flag storage (05 §2.1): project-level definitions (`flags`), per-environment state (`flag_env_states`) and the
  revision log (`flag_revisions`). Flags are addressed by `key` within their project.

  Every write is one transaction (the caller's, or a new IMMEDIATE one) that validates with `Ket.Flags.Check`
  (rules compiled to KIR), writes the row(s), inserts a revision, bumps `version` of every state it touches and
  `environments.config_version` of every environment it touches. A definition change (create, update_definition,
  archive, restore) touches every live environment of the project: each state is re-validated against the new
  definition and gets a new version. After the outermost commit each touched environment gets
  `{:cfg_changed, :flags, config_version}` on `Ket.PubSub` topic `"cfg:<env_id>"` (05 §2.1, 01 §5.5).

  An environment without a state row (created after the flag's last change) reads the default state at `version` 1;
  the first write there stores version 2, so a version never names two different states. Reads report the
  effective `locality`: `server` when the flag's own rules and settings need it or any prerequisite (transitively) is
  `server` (the same rule `Ket.Flags.Payload` applies).

  Also here: copying a state between environments (`copy_state/4`, target sets duplicated), the revision log
  (`revisions/3`, `revision/4`, `restore_revision/4`, `diff/2`), previews (`preview/2`: a write applied in a
  transaction that is rolled back) and large target lists (`stage_targets/5` + `commit_targets/5`): ids are staged
  under a new `set_id` in `flag_target_sets` by as many calls as needed (at most 10,000 per call, inserted 1000 rows
  per statement, 1,000,000 per set), then one call swaps `targets[variant]` to `{"set": set_id, "count": n}`. A
  state may name only committed sets of its own flag and env. Replaced sets are kept, so older revisions stay
  restorable. shortcut: abandoned staged uploads and replaced sets are never deleted; add a sweep to the lifecycle
  job when sets get big.

  A toggle broadcasts `{:flag_toggled, env_id, key, enabled, state_version, config_version}` on the same topic just
  before its `:cfg_changed`, so `Ket.Flags.Snapshot` can patch one flag instead of rebuilding the env (05 §6.1).

  Every state write of an existing flag tells `Ket.Flags.Rollouts` (`state_written/6`), which pauses an active
  rollout plan whose rule a write by someone else moved, removed or killed (05 §5.1).

  Experiments (05 §8.1, `Ket.Experiments`): the payload rows of a flag with a running experiment carry
  `experiment` and the bound rule's condition gets the experiment's `gate` prepended; a write that changes that
  rule's `expr`, `rollout`, `split` or `salt` (or drops it) is a `conflict`. `refresh/1` rebuilds an env's payload.

  A rule under a guarded rollout plan (05 §5.2, `Ket.Flags.Rollouts.guarded_rules/1`) is listed in the payload
  row's `guard`. `patch/4` writes `enabled` and the state fields in one version (scheduled changes,
  `Ket.Flags.Schedules`).

  Behavior policies (05 §8.6.4, `Ket.Policies`): a `policy` rule must name a live policy of the env (`pol_` id or
  key, stored as the id) that lists the flag as a candidate with variants the flag has; the payload rows carry each
  named policy's serving state (`policies`, read schemaless here: Ket.Policies depends on Ket.Flags), and
  `Ket.Policies` calls `refresh/1` when that state changes.

  Branch flags (R-15, 03 §21.7): `branch_priority` is unique among the project's (non-deleted) branch flags. Routing
  is a deploy: every state write of a branch flag (and a definition change of one that is enabled) calls the
  `config :ket, Ket.Flags.Store, branch_routing: mod` module's `flag_written/4` in the same transaction
  (`Ket.Scripts.BranchRouting`: `scripts:deploy` on the env, then the env's branch deployments or a deploy request);
  its error rolls the write back.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Actor, Error, Repo, Tenancy}

  alias Ket.Flags.{
    Check,
    EnvFlag,
    EnvState,
    Expr,
    Flag,
    Revision,
    Rollouts,
    RulesWebhook,
    TargetSet,
    TargetUpload
  }

  # 05 §9: json flag values per project (every env sees all of them)
  @max_json_bytes 524_288
  @alphabet ~c"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
  @max_upload 10_000
  @max_set 1_000_000
  @chunk 1000
  @max_revisions 200
  @restorable [:enabled | Check.state_fields()]

  @doc "The PubSub topic of an environment's config changes (01 §8)."
  @spec topic(String.t()) :: String.t()
  def topic(env_id), do: "cfg:" <> env_id

  # --- reads --------------------------------------------------------------------------------------------------

  @doc "The definition of `key` in the project, archived or not."
  @spec get_definition(String.t(), String.t()) :: {:ok, Flag.t()} | {:error, Error.t()}
  def get_definition(project_id, key) do
    case Repo.one(
           from f in Flag,
             where: f.project_id == ^project_id and f.key == ^key and is_nil(f.deleted_at)
         ) do
      nil -> not_found(key)
      flag -> {:ok, flag}
    end
  end

  @doc """
  The flags `keys` (at most 100) of environment `env_id`'s project with their versions there at `at` (crash
  "flags at crash time", 06 §2.8): `%{key => %{flag_id, name, version_at, version}}`. `version_at` is the env
  revision in force at `at` (1 for a flag created by then that had no env revision yet, nil for a flag created
  later), `version` the current one. Unknown and deleted keys are absent.
  """
  @spec versions_at(String.t(), [String.t()], DateTime.t()) :: map()
  def versions_at(env_id, keys, %DateTime{} = at) do
    keys = Enum.take(keys, 100)

    with [_ | _] <- keys, {:ok, env} <- env(env_id) do
      flags =
        Repo.all(
          from f in Flag,
            where: f.project_id == ^env.project_id and f.key in ^keys and is_nil(f.deleted_at)
        )

      ids = Enum.map(flags, & &1.id)

      current =
        Map.new(
          Repo.all(
            from s in EnvState,
              where: s.env_id == ^env_id and s.flag_id in ^ids,
              select: {s.flag_id, s.version}
          )
        )

      in_force =
        Map.new(
          Repo.all(
            from r in Revision,
              where: r.env_id == ^env_id and r.flag_id in ^ids and r.inserted_at <= ^at,
              group_by: r.flag_id,
              select: {r.flag_id, max(r.version)}
          )
        )

      Map.new(flags, fn f ->
        created? = DateTime.compare(f.inserted_at, at) != :gt

        {f.key,
         %{
           flag_id: f.id,
           name: f.name,
           version_at: Map.get(in_force, f.id) || if(created?, do: 1),
           version: Map.get(current, f.id, 1)
         }}
      end)
    else
      _ -> %{}
    end
  end

  @doc "Flag `key` as environment `env_id` sees it, archived or not."
  @spec get(String.t(), String.t()) :: {:ok, EnvFlag.t()} | {:error, Error.t()}
  def get(env_id, key) do
    with {:ok, _env} <- env(env_id) do
      case Enum.find(list(env_id, archived: true), &(&1.key == key)) do
        nil -> not_found(key)
        flag -> {:ok, flag}
      end
    end
  end

  @doc "The environment's flags by key; `archived: true` includes archived ones."
  @spec list(String.t(), keyword()) :: [EnvFlag.t()]
  def list(env_id, opts \\ []) do
    case env(env_id) do
      {:ok, env} ->
        env
        |> env_query(opts[:archived] == true)
        |> Repo.all()
        |> Enum.map(&env_flag(env.id, &1))
        |> effective_locality()

      _ ->
        []
    end
  end

  # a flag with a server-locality prerequisite is server locality (fixpoint; prerequisites are a DAG <= 5 deep)
  defp effective_locality(flags) do
    server = for f <- flags, f.locality == :server, into: MapSet.new(), do: f.key
    server = propagate(flags, server)
    for f <- flags, do: if(f.key in server, do: %{f | locality: :server}, else: f)
  end

  defp propagate(flags, set) do
    more =
      for f <- flags,
          not MapSet.member?(set, f.key),
          Enum.any?(f.prerequisites || [], &MapSet.member?(set, &1["flag"])),
          do: f.key

    if more == [], do: set, else: propagate(flags, MapSet.union(set, MapSet.new(more)))
  end

  @doc """
  Every flag of the environment with its state, archived ones included (`Ket.Flags.Payload` keeps serving an
  archived flag for 30 days with reason `STATIC`, 05 §7.2, OD-49), for the snapshot / payload build (05 §4.3, §6.1),
  sorted by key: plain maps (`Ket.Flags.Payload` reads them with `f[:field]`) with the `Ket.Flags.EnvFlag` fields
  (= 05 §2.1 column names); `value_type` and `locality` are strings as in the payload.
  """
  @spec list_for_payload(String.t()) :: [map()]
  def list_for_payload(env_id) do
    exps = running_experiments(env_id, nil, ["running", "stopped"])
    guards = Rollouts.guarded_rules(env_id)
    flags = list(env_id, archived: true)
    pols = serving_policies(env_id, flags)

    for e <- flags,
        do:
          %{
            Map.from_struct(e)
            | value_type: to_string(e.value_type),
              locality: to_string(e.locality),
              targets: expand(e.targets || %{})
          }
          |> Map.put(:guard, Map.get(guards, e.id, []))
          |> bind(exps[e.id])
          |> with_policies(pols)
  end

  # ---- behavior policies (05 §8.6.4) ----

  defp policy_ids(rules), do: for(%{"policy" => %{"id" => id}} <- rules || [], uniq: true, do: id)

  # the serving state of every policy a flag's rule names, per flag (its variants)
  defp with_policies(f, pols) do
    case policy_ids(f.rules) do
      [] ->
        f

      ids ->
        Map.put(
          f,
          :policies,
          Map.new(ids, &{&1, serving(Map.get(pols, &1), f.key)})
        )
    end
  end

  defp serving(nil, _flag), do: %{"status" => "missing"}

  defp serving(p, flag) do
    d = p.definition || %{}
    cand = Enum.find(d["candidates"] || [], &(&1["flag"] == flag))

    %{
      "key" => p.key,
      "salt" => p.salt,
      "status" => to_string(p.status),
      "holdoutBp" => d["holdout_bp"] || 0,
      "exploreBp" => d["explore_bp"] || 0,
      "variants" => (cand && cand["variants"]) || [],
      "exclude" => exclude(d["exclude"]),
      "model" => p.assigned_model,
      "modelAt" => p.model_at && DateTime.to_unix(p.model_at, :millisecond),
      "maxAgeMs" => (d["max_model_age_days"] || 14) * 86_400_000
    }
  end

  # an exclude that no longer compiles excludes everyone (KIR that never loads)
  defp exclude(nil), do: nil

  defp exclude(src) do
    case Expr.compile(src) do
      {:ok, c} -> %{"kir" => c.kir, "regex" => c.regex}
      {:error, _} -> %{"kir" => ["invalid"], "regex" => %{}}
    end
  end

  # schemaless: Ket.Policies depends on Ket.Flags; with the fitted_at of the model the last assignment run used
  defp serving_policies(env_id, flags) do
    ids =
      for f <- flags,
          id <- policy_ids(f.rules),
          {:ok, bin} <- [Ket.ID.decode(id, "pol")],
          uniq: true,
          do: bin

    if ids == [] do
      %{}
    else
      {:ok, env} = Ket.ID.decode(env_id, "env")

      from(p in "policies",
        left_join: m in "policy_models",
        on: m.policy_id == p.id and m.version == p.assigned_model,
        where: p.env_id == ^Repo.blob(env) and is_nil(p.deleted_at),
        select: %{
          id: p.id,
          key: p.key,
          salt: p.salt,
          status: p.status,
          definition: type(p.definition, Ket.Types.JSON),
          assigned_model: p.assigned_model,
          model_at: type(m.fitted_at, :utc_datetime_usec)
        }
      )
      |> Repo.all()
      |> Enum.filter(&(&1.id in ids))
      |> Map.new(&{Ket.ID.encode("pol", &1.id), &1})
    end
  end

  # a policy rule names a live policy of the env (id or key) that lists this flag with variants it has; stored as
  # the pol_ id
  defp policies_ok(%{rules: rules} = changes, flag, env_id) when is_list(rules) do
    rules = json(rules)
    refs = for %{"policy" => %{"id" => ref}} when is_binary(ref) <- rules, uniq: true, do: ref

    if refs == [] do
      {:ok, changes}
    else
      found = live_policies(env_id, refs)
      keys = Enum.map(flag.variants, & &1["key"])

      with {:ok, rules} <- policy_rules(rules, found, flag.key, keys),
           do: {:ok, %{changes | rules: rules}}
    end
  end

  defp policies_ok(changes, _flag, _env_id), do: {:ok, changes}

  defp policy_rules(rules, found, flag, keys) do
    rules
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {r, i}, {:ok, acc} ->
      case policy_rule(r, "rules[#{i}].policy.id", found, flag, keys) do
        {:ok, r} -> {:cont, {:ok, acc ++ [r]}}
        error -> {:halt, error}
      end
    end)
  end

  defp policy_rule(%{"policy" => %{"id" => ref} = pol} = r, path, found, flag, keys)
       when is_binary(ref) do
    with %{} = p <- found[ref] || Check.err(path, "no policy #{inspect(ref)} in this environment"),
         %{} = c <-
           Enum.find(p.definition["candidates"] || [], &(&1["flag"] == flag)) ||
             Check.err(path, "policy #{p.key} does not list flag #{flag} as a candidate"),
         [] <- (c["variants"] || []) -- keys do
      {:ok, %{r | "policy" => %{pol | "id" => Ket.ID.encode("pol", p.id)}}}
    else
      {:error, _} = e ->
        e

      [v | _] ->
        Check.err(
          path,
          "policy #{inspect(ref)} lists variant #{inspect(v)}, which flag #{flag} lacks"
        )
    end
  end

  defp policy_rule(r, _path, _found, _flag, _keys), do: {:ok, r}

  defp live_policies(env_id, refs) do
    {:ok, env} = Ket.ID.decode(env_id, "env")

    # the env's live policies, few: matched by key or id here (a list of {:blob, _} params reads as a keyword list)
    from(p in "policies",
      where: p.env_id == ^Repo.blob(env) and is_nil(p.deleted_at),
      select: %{id: p.id, key: p.key, definition: type(p.definition, Ket.Types.JSON)}
    )
    |> Repo.all()
    |> Enum.filter(&(&1.key in refs or Ket.ID.encode("pol", &1.id) in refs))
    |> Enum.flat_map(&[{&1.key, &1}, {Ket.ID.encode("pol", &1.id), &1}])
    |> Map.new()
  end

  # a running experiment (05 §8.1) tags its rule's exposures (`experiment`) and prepends its gate (layer range,
  # holdouts) to that rule's condition; a stopped one keeps only its gate (stopping must not widen the split's
  # reach) until it is concluded or archived
  defp bind(f, nil), do: f

  defp bind(f, x) do
    rules =
      Enum.map(f.rules || [], fn
        %{"id" => id, "kir" => kir} = r when id == x.rule_id and x.gate != nil ->
          %{r | "kir" => ["and", x.gate, kir]}

        r ->
          r
      end)

    if x.status == "running",
      do: Map.merge(f, %{rules: rules, experiment: %{"id" => x.id, "rule_id" => x.rule_id}}),
      else: %{f | rules: rules}
  end

  # schemaless: Ket.Experiments depends on Ket.Flags, not the other way round; per flag a running experiment wins
  # over stopped ones (Map.new keeps the last row), the latest stopped over older ones
  defp running_experiments(env_id, flag_id, statuses \\ ["running"]) do
    {:ok, env} = Ket.ID.decode(env_id, "env")

    q =
      from(e in "experiments",
        # a policy's experiment (05 §8.6.5) binds no rule: it neither tags exposures nor freezes the rule
        where: e.env_id == ^Repo.blob(env) and e.status in ^statuses and is_nil(e.policy_id),
        order_by: [desc: e.status, asc: e.stopped_at],
        select: %{
          id: e.id,
          status: e.status,
          flag_id: e.flag_id,
          rule_id: e.rule_id,
          gate: type(e.gate, Ket.Types.JSON),
          frozen: type(e.frozen, Ket.Types.JSON)
        }
      )

    q =
      if flag_id,
        do: where(q, [e], e.flag_id == ^Repo.blob(elem(Ket.ID.decode(flag_id, "flg"), 1))),
        else: q

    q
    |> Repo.all()
    |> Map.new(fn x ->
      {Ket.ID.encode("flg", x.flag_id), %{x | id: Ket.ID.encode("exp", x.id)}}
    end)
  end

  @doc """
  Bumps the environment's config version so its payload is rebuilt (an experiment started, stopped or was
  re-gated); in the caller's transaction, broadcast after commit.
  """
  @spec refresh(String.t()) :: :ok
  def refresh(env_id) do
    changed(env_id, nil)
    :ok
  end

  # target set references become their id lists
  defp expand(targets) do
    Map.new(targets, fn
      {v, %{"set" => id}} -> {v, set_values(id)}
      kv -> kv
    end)
  end

  defp set_values(set_id),
    do: Repo.all(from t in TargetSet, where: t.set_id == ^set_id, select: t.value)

  # --- definition writes --------------------------------------------------------------------------------------

  @doc "Creates a flag in the project (`attrs`: `Ket.Flags.Check.def_fields/0`, atom keys); state rows for every env."
  @spec create(String.t(), map(), Actor.t()) :: {:ok, Flag.t()} | {:error, Error.t()}
  def create(project_id, attrs, actor) do
    tx(fn ->
      with {:ok, d} <- Check.definition(attrs, nil),
           :ok <- json_budget(d, project_id, nil),
           :ok <- priority_ok(d, project_id, nil),
           do: save_definition(%Flag{project_id: project_id, salt: salt()}, d, actor, true)
    end)
  end

  @doc """
  Changes definition fields (not `value_type`). Refused while another flag's prerequisite needs the old key or a
  removed variant; every env state must stay valid (a removed variant may not be served anywhere), and a removed
  variant may not be held by a live per-user override (R-14: `conflict` listing up to 20 `usr_` ids in
  `details.users`; clear them with `flags.clear_flag_overrides`).
  """
  @spec update_definition(String.t(), String.t(), map(), Actor.t()) ::
          {:ok, Flag.t()} | {:error, Error.t()}
  def update_definition(project_id, key, attrs, actor) do
    tx(fn ->
      with {:ok, flag} <- live_definition(project_id, key),
           {:ok, d} <- Check.definition(attrs, flag),
           :ok <- dependents_ok(flag, d),
           :ok <- overrides_ok(flag, d),
           :ok <- json_budget(d, project_id, flag.id),
           :ok <- priority_ok(d, project_id, flag.id),
           do: save_definition(flag, d, actor)
    end)
  end

  @doc "Archives a flag: it leaves payloads (05 §7.2). Refused while it is another live flag's prerequisite."
  @spec archive(String.t(), String.t(), Actor.t()) :: {:ok, Flag.t()} | {:error, Error.t()}
  def archive(project_id, key, actor) do
    tx(fn ->
      with {:ok, flag} <- live_definition(project_id, key),
           :ok <- dependents_ok(flag, nil),
           do: save_definition(flag, %{archived_at: DateTime.utc_now()}, actor)
    end)
  end

  @doc """
  Sets (or clears, nil) a flag's icon (`Ket.Types.Icon`, owner item 3n). Display only: no revision, no new
  environment version and no snapshot change; archived flags take it too.
  """
  @spec set_icon(String.t(), String.t(), map() | nil) :: {:ok, Flag.t()} | {:error, Error.t()}
  def set_icon(project_id, key, icon) do
    with {:ok, flag} <- get_definition(project_id, key) do
      flag |> Ecto.Changeset.cast(%{icon: icon}, [:icon]) |> Repo.update() |> result()
    end
  end

  @doc "Restores an archived flag."
  @spec restore(String.t(), String.t(), Actor.t()) :: {:ok, Flag.t()} | {:error, Error.t()}
  def restore(project_id, key, actor) do
    tx(fn ->
      with {:ok, flag} <- get_definition(project_id, key),
           :ok <- check(flag.archived_at != nil, :conflict, "flag #{key} is not archived"),
           :ok <- json_budget(flag, project_id, flag.id),
           do: save_definition(flag, %{archived_at: nil}, actor)
    end)
  end

  # --- state writes -------------------------------------------------------------------------------------------

  @doc """
  Changes the env state of a live flag (`attrs`: `Ket.Flags.Check.state_fields/0` but `enabled`). Opts: `plan` =
  the id of the rollout plan making the write (`Ket.Flags.Rollouts`), which that plan does not count as a manual
  override.
  """
  @spec update(String.t(), String.t(), map(), Actor.t(), keyword()) ::
          {:ok, EnvFlag.t()} | {:error, Error.t()}
  def update(env_id, key, attrs, actor, opts \\ []),
    do:
      write_state(
        env_id,
        key,
        Map.take(attrs, Check.state_fields() -- [:enabled]),
        actor,
        opts[:plan]
      )

  @doc """
  Like `update/5` but `attrs` may also set `enabled`: every field of the patch lands in one new version (scheduled
  changes, 05 §5.3). A patch of `enabled` alone is the kill-switch fast path.
  """
  @spec patch(String.t(), String.t(), map(), Actor.t()) ::
          {:ok, EnvFlag.t()} | {:error, Error.t()}
  def patch(env_id, key, attrs, actor),
    do: write_state(env_id, key, Map.take(attrs, Check.state_fields()), actor)

  @doc "Kill switch (05 §4.4): sets only `enabled`; stored rules are not recompiled."
  @spec toggle(String.t(), String.t(), boolean(), Actor.t()) ::
          {:ok, EnvFlag.t()} | {:error, Error.t()}
  def toggle(env_id, key, enabled, actor),
    do: write_state(env_id, key, %{enabled: enabled}, actor)

  defp write_state(env_id, key, changes, actor, plan \\ nil) do
    tx(fn ->
      with :ok <- serialize(env_id, key),
           {:ok, env} <- env(env_id),
           {:ok, flag} <- live_definition(env.project_id, key),
           {:ok, _row} <- put_state(flag, env.id, changes, actor, false, plan: plan),
           do: get(env.id, key)
    end)
  end

  @doc """
  The script toggle (03 §7 `setState`, Op `flags.set_state`): `patch` sets `enabled` and/or `rollout`
  (`%{percent: 0..100, rule_id: id | "$default" | nil}`) in one new version whose revision carries `comment`.
  Without `rule_id` the rollout goes to the only rule that splits traffic, else to a splitting default serve; a
  `serve` rule (or default) named by id becomes a rollout of its variant. A patch that changes nothing writes nothing
  and returns the current state.
  """
  @spec set_state(String.t(), String.t(), map(), String.t() | nil, Actor.t()) ::
          {:ok, EnvFlag.t()} | {:error, Error.t()}
  def set_state(env_id, key, patch, comment, actor) do
    tx(fn ->
      with :ok <- serialize(env_id, key),
           {:ok, env} <- env(env_id),
           {:ok, flag} <- live_definition(env.project_id, key),
           {:ok, cur} <- get(env.id, key),
           {:ok, changes} <- state_patch(cur, patch),
           do: apply_patch(flag, cur, changes, actor, comment)
    end)
  end

  defp apply_patch(flag, cur, changes, actor, comment) do
    if Enum.all?(changes, fn {k, v} -> Map.get(cur, k) == v end) do
      {:ok, cur}
    else
      with {:ok, _} <- put_state(flag, cur.env_id, changes, actor, false, comment: comment),
           do: get(cur.env_id, cur.key)
    end
  end

  defp state_patch(cur, patch) do
    with {:ok, changes} <- rollout_patch(cur, patch[:rollout]) do
      case patch[:enabled] do
        e when is_boolean(e) -> {:ok, Map.put(changes, :enabled, e)}
        _ -> {:ok, changes}
      end
    end
  end

  defp rollout_patch(_cur, nil), do: {:ok, %{}}

  defp rollout_patch(cur, %{percent: p} = r) when is_number(p) and p >= 0 and p <= 100 do
    weight = round(p * 1000)

    case rollout_target(cur, r[:rule_id]) do
      {:ok, "$default"} -> {:ok, %{default_serve: with_rollout(cur.default_serve, weight)}}
      {:ok, id} -> rule_rollout(cur.rules, id, weight)
      error -> error
    end
  end

  defp rollout_patch(_cur, _),
    do: {:error, Error.new(:invalid_input, "rollout.percent must be a number 0..100")}

  # without an id: the only rule that splits traffic, else a splitting default serve
  defp rollout_target(cur, nil) do
    case for %{"split" => _, "id" => id} <- cur.rules, do: id do
      [id] ->
        {:ok, id}

      [] ->
        if is_map_key(cur.default_serve, "split"),
          do: {:ok, "$default"},
          else: invalid("no rule of flag #{cur.key} splits traffic; pass rollout.rule_id")

      ids ->
        invalid("several rules split traffic (#{Enum.join(ids, ", ")}); pass rollout.rule_id")
    end
  end

  defp rollout_target(_cur, id), do: {:ok, id}

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}

  defp rule_rollout(rules, id, weight) do
    if Enum.any?(rules, &(&1["id"] == id)),
      do:
        {:ok,
         %{rules: Enum.map(rules, &if(&1["id"] == id, do: with_rollout(&1, weight), else: &1))}},
      else: {:error, Error.new(:not_found, "no rule #{inspect(id)} in this flag")}
  end

  # a fixed serve becomes a rollout of the same variant; a split keeps its weights
  defp with_rollout(%{"split" => _} = m, weight), do: Map.put(m, "rollout", weight)

  defp with_rollout(m, weight) do
    field = if Map.has_key?(m, "serve"), do: "serve", else: "variant"

    m
    |> Map.delete(field)
    |> Map.merge(%{"rollout" => weight, "split" => [[m[field], 100_000]]})
  end

  # --- copy, revisions, previews ------------------------------------------------------------------------------

  @doc """
  Copies the state of `key` (enabled, rules, targets, prerequisites and the switches) from environment `from_env`
  to `to_env` of the same project; target sets are duplicated into `to_env`. Returns the new state of `to_env`.
  """
  @spec copy_state(String.t(), String.t(), String.t(), Actor.t()) ::
          {:ok, EnvFlag.t()} | {:error, Error.t()}
  def copy_state(from_env, to_env, key, actor) do
    tx(fn ->
      with {:ok, src} <- env(from_env),
           {:ok, dst} <- env(to_env),
           :ok <- check(src.project_id == dst.project_id, :not_found, "environment not found"),
           :ok <- check(src.id != dst.id, :invalid_input, "source and target are the same"),
           {:ok, flag} <- live_definition(dst.project_id, key),
           {:ok, from} <- get(src.id, key),
           {:ok, targets} <- copy_sets(from.targets || %{}, flag, dst.id),
           changes = from |> Map.take(@restorable) |> Map.put(:targets, targets),
           {:ok, _row} <- put_state(flag, dst.id, changes, actor, false),
           do: get(dst.id, key)
    end)
  end

  defp copy_sets(targets, flag, env_id) do
    Enum.reduce_while(targets, {:ok, %{}}, fn
      {v, %{"set" => id}}, {:ok, acc} ->
        set = new_set_id()
        values = set_values(id)
        insert_set(set, env_id, values)

        case upload_row(set, env_id, flag, v, length(values), DateTime.utc_now()) do
          {:ok, _} ->
            {:cont, {:ok, Map.put(acc, v, %{"set" => set, "count" => length(values)})}}

          error ->
            {:halt, error}
        end

      {v, ids}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, v, ids)}}
    end)
  end

  @doc """
  Revisions of `key`, newest first: env state revisions of `env_id`, or with `definition: true` the project-level
  definition revisions. Opts: `limit` (default 50, at most #{@max_revisions}), `before` (versions below it).
  """
  @spec revisions(String.t(), String.t(), keyword()) ::
          {:ok, [Revision.t()]} | {:error, Error.t()}
  def revisions(env_id, key, opts \\ []) do
    with {:ok, env} <- env(env_id),
         {:ok, flag} <- get_definition(env.project_id, key) do
      limit = min(opts[:limit] || 50, @max_revisions)

      q =
        from(r in Revision,
          where: r.flag_id == ^flag.id,
          order_by: [desc: r.version],
          limit: ^limit
        )
        |> revision_scope(env.id, opts[:definition])

      q = if opts[:before], do: where(q, [r], r.version < ^opts[:before]), else: q
      {:ok, Repo.all(q)}
    end
  end

  @doc "One revision of `key` by version: of `env_id`'s state, or with `definition: true` of the definition."
  @spec revision(String.t(), String.t(), integer(), keyword()) ::
          {:ok, Revision.t()} | {:error, Error.t()}
  def revision(env_id, key, version, opts \\ []) do
    with {:ok, env} <- env(env_id),
         {:ok, flag} <- get_definition(env.project_id, key) do
      from(r in Revision, where: r.flag_id == ^flag.id and r.version == ^version)
      |> revision_scope(env.id, opts[:definition])
      |> Repo.one()
      |> case do
        nil -> {:error, Error.new(:not_found, "revision #{version} of #{key} not found")}
        r -> {:ok, r}
      end
    end
  end

  defp revision_scope(q, _env_id, true), do: where(q, [r], is_nil(r.env_id))
  defp revision_scope(q, env_id, _), do: where(q, [r], r.env_id == ^env_id)

  @doc """
  Puts the env state of revision `version` back as a new version (the revision log is never rewritten). An
  environment's version 1 that was never stored is the default state.
  """
  @spec restore_revision(String.t(), String.t(), integer(), Actor.t()) ::
          {:ok, EnvFlag.t()} | {:error, Error.t()}
  def restore_revision(env_id, key, version, actor) do
    tx(fn ->
      with {:ok, env} <- env(env_id),
           {:ok, flag} <- live_definition(env.project_id, key),
           {:ok, state} <- state_at(env.id, key, version),
           {:ok, _row} <- put_state(flag, env.id, state, actor, false),
           do: get(env.id, key)
    end)
  end

  @doc """
  The env state of `key` at `version` (`enabled` and the state fields, atom keys): its revision, or the default
  state for a version 1 that was never stored.
  """
  @spec state_at(String.t(), String.t(), integer()) :: {:ok, map()} | {:error, Error.t()}
  def state_at(env_id, key, version) do
    case revision(env_id, key, version) do
      {:ok, r} ->
        {:ok,
         for(
           f <- @restorable,
           Map.has_key?(r.state, Atom.to_string(f)),
           into: %{},
           do: {f, r.state[Atom.to_string(f)]}
         )}

      {:error, _} when version == 1 ->
        with {:ok, env} <- env(env_id),
             {:ok, flag} <- get_definition(env.project_id, key),
             do: {:ok, flag |> default_state(env_id) |> Map.take(@restorable)}

      error ->
        error
    end
  end

  @doc """
  The fields that differ between two states (`EnvFlag`s, revision `state` maps or plain maps, atom or string
  keys): `%{field => [a, b]}` over `enabled` and the state fields; rules compare without their compiled parts.
  """
  @spec diff(map(), map()) :: %{atom() => [term()]}
  def diff(a, b) do
    Enum.reduce(@restorable, %{}, fn f, acc ->
      {x, y} = {field(a, f), field(b, f)}
      if x == y, do: acc, else: Map.put(acc, f, [x, y])
    end)
  end

  defp field(m, f) do
    v = m |> Map.get(f, Map.get(m, Atom.to_string(f))) |> Jason.encode!() |> Jason.decode!()

    if f == :rules and is_list(v),
      do: Enum.map(v, &Map.drop(&1, ~w(kir locality regex cohorts))),
      else: v
  end

  @doc """
  Runs `write` (store writes, returning `{:ok, w}`) and then `read` in one transaction and rolls it back:
  `{:ok, w, read_result}` shows what the change would do (a dry run); nothing is stored or broadcast.
  """
  @spec preview((-> {:ok, term()} | {:error, Error.t()}), (-> term())) ::
          {:ok, term(), term()} | {:error, Error.t()}
  def preview(write, read) do
    run = fn ->
      with {:ok, w} <- write.(), do: {:error, {:ket_preview, w, read.()}}
    end

    result = if Repo.in_transaction?(), do: Repo.savepoint(run), else: Repo.transact_write(run)

    case result do
      {:error, {:ket_preview, w, r}} -> {:ok, w, r}
      {:error, %Error{}} = error -> error
    end
  end

  # --- large target lists (05 §2.1) ---------------------------------------------------------------------------

  @doc """
  Stages ids for `targets[variant]` of `key` (at most #{@max_upload} per call; duplicates count once). `upload_id`
  nil starts a new upload; else it must be an open upload of the same flag, env and variant. Returns the upload
  (`set_id` is the upload id, `count` the ids staged so far).
  """
  @spec stage_targets(String.t(), String.t(), String.t(), String.t() | nil, [String.t()]) ::
          {:ok, TargetUpload.t()} | {:error, Error.t()}
  def stage_targets(env_id, key, variant, upload_id, ids) do
    tx(fn ->
      with {:ok, env} <- env(env_id),
           {:ok, flag} <- live_definition(env.project_id, key),
           :ok <-
             check(
               variant in Enum.map(flag.variants, & &1["key"]),
               :invalid_input,
               "variant: must be a variant key of #{key}"
             ),
           :ok <-
             check(
               is_list(ids) and length(ids) <= @max_upload and
                 Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..256)),
               :invalid_input,
               "ids: at most #{@max_upload} ids of 1 to 256 bytes per call"
             ),
           {:ok, up} <- open_upload(upload_id, env.id, flag, variant),
           :ok <- insert_set(up.set_id, env.id, Enum.uniq(ids)),
           {:ok, count} <- set_count(up.set_id),
           do: up |> Ecto.Changeset.change(count: count) |> Repo.update() |> result()
    end)
  end

  @doc """
  Swaps an open upload into the state: `targets[variant]` becomes the set (`mode` `:replace`), or the set plus the
  ids the variant targeted before (`:add`). Returns the new env state.
  """
  @spec commit_targets(String.t(), String.t(), String.t(), :replace | :add, Actor.t()) ::
          {:ok, EnvFlag.t()} | {:error, Error.t()}
  def commit_targets(env_id, key, upload_id, mode, actor) do
    tx(fn ->
      with {:ok, env} <- env(env_id),
           {:ok, flag} <- live_definition(env.project_id, key),
           {:ok, up} <- open_upload(upload_id, env.id, flag, nil),
           {:ok, current} <- get(env.id, key),
           targets = current.targets || %{},
           :ok <- add_old(mode, Map.get(targets, up.variant), up.set_id, env.id),
           {:ok, count} <- set_count(up.set_id),
           {:ok, _} <-
             up
             |> Ecto.Changeset.change(count: count, committed_at: DateTime.utc_now())
             |> Repo.update()
             |> result(),
           ref = %{"set" => up.set_id, "count" => count},
           {:ok, _row} <-
             put_state(flag, env.id, %{targets: Map.put(targets, up.variant, ref)}, actor, false),
           do: get(env.id, key)
    end)
  end

  defp add_old(:add, old, set_id, env_id) when old != nil,
    do: insert_set(set_id, env_id, ids_of(old))

  defp add_old(_mode, _old, _set_id, _env_id), do: :ok

  defp set_count(set_id) do
    count = Repo.aggregate(from(t in TargetSet, where: t.set_id == ^set_id), :count)

    if count <= @max_set,
      do: {:ok, count},
      else: check(false, :invalid_input, "a set holds at most #{@max_set} ids")
  end

  defp ids_of(%{"set" => id}), do: set_values(id)
  defp ids_of(ids) when is_list(ids), do: ids

  defp open_upload(nil, env_id, flag, variant) when is_binary(variant),
    do: upload_row(new_set_id(), env_id, flag, variant, 0, nil)

  defp open_upload(id, env_id, flag, variant) do
    with {:ok, uuid} <- uuid(id),
         %TargetUpload{committed_at: nil} = up <- Repo.get(TargetUpload, uuid),
         true <- up.env_id == env_id and up.flag_id == flag.id and variant in [nil, up.variant] do
      {:ok, up}
    else
      _ ->
        {:error, Error.new(:not_found, "no open upload #{inspect(id)} for this flag and variant")}
    end
  end

  defp uuid(id) when is_binary(id), do: Ecto.UUID.cast(id)
  defp uuid(_), do: :error

  defp upload_row(set_id, env_id, flag, variant, count, committed_at),
    do:
      %TargetUpload{
        set_id: set_id,
        env_id: env_id,
        flag_id: flag.id,
        variant: variant,
        count: count,
        committed_at: committed_at
      }
      |> Ecto.Changeset.change()
      |> Repo.insert()
      |> result()

  defp insert_set(set_id, env_id, values) do
    values
    |> Enum.chunk_every(@chunk)
    |> Enum.each(fn chunk ->
      rows = for v <- chunk, do: %{set_id: set_id, env_id: env_id, value: v}
      Repo.insert_all(TargetSet, rows, on_conflict: :nothing, conflict_target: [:set_id, :value])
    end)

    :ok
  end

  defp new_set_id, do: Ecto.UUID.load!(Ket.ID.uuid7())

  # every set a change names must be a committed upload of this flag and env
  defp sets_ok(%{targets: %{} = t}, flag, env_id) do
    t = t |> Jason.encode!() |> Jason.decode!()
    refs = for {_, %{"set" => id}} <- t, do: {id, uuid(id)}
    known = committed_sets(for({_, {:ok, u}} <- refs, do: u), flag, env_id)

    case Enum.find(refs, fn {_, u} -> not (match?({:ok, _}, u) and elem(u, 1) in known) end) do
      nil ->
        :ok

      {id, _} ->
        Check.err("targets", "#{inspect(id)} is not an uploaded target set of this flag and env")
    end
  end

  defp sets_ok(_changes, _flag, _env_id), do: :ok

  # a running experiment's rule keeps the condition and split it started with (05 §8.1): stop the experiment and
  # use experiments.restart to change it; bucket_by too (it picks the unit the split and the gate hash, so a change
  # re-randomizes every unit mid-experiment)
  defp frozen_ok(changes, base, flag, env_id) do
    with :ok <- frozen_rule(changes, flag, env_id), do: frozen_unit(changes, base, flag, env_id)
  end

  defp frozen_unit(%{bucket_by: b}, %{bucket_by: old}, flag, env_id) when b != old do
    case Map.values(running_experiments(env_id, flag.id)) do
      [x | _] ->
        {:error,
         Error.new(
           :conflict,
           "bucket_by is frozen by running experiment #{x.id}; stop it, edit, then experiments.restart",
           %{experiment_id: x.id}
         )}

      [] ->
        :ok
    end
  end

  defp frozen_unit(_changes, _base, _flag, _env_id), do: :ok

  defp frozen_rule(%{rules: rules}, flag, env_id) when is_list(rules) do
    case Map.values(running_experiments(env_id, flag.id)) do
      [x | _] ->
        rule = rules |> json() |> Enum.find(&(is_map(&1) and &1["id"] == x.rule_id))

        if rule && frozen(rule) == frozen(x.frozen || %{}),
          do: :ok,
          else:
            {:error,
             Error.new(
               :conflict,
               "rule #{x.rule_id} is frozen by running experiment #{x.id}; stop it, edit, then experiments.restart",
               %{experiment_id: x.id, rule_id: x.rule_id}
             )}

      [] ->
        :ok
    end
  end

  defp frozen_rule(_changes, _flag, _env_id), do: :ok

  defp frozen(r),
    do: {r["expr"] || "true", r["rollout"] || 100_000, r["split"], r["salt"]}

  defp committed_sets([], _flag, _env_id), do: []

  defp committed_sets(uuids, flag, env_id),
    do:
      Repo.all(
        from u in TargetUpload,
          where:
            u.set_id in ^uuids and u.env_id == ^env_id and u.flag_id == ^flag.id and
              not is_nil(u.committed_at),
          select: u.set_id
      )

  # --- internals ----------------------------------------------------------------------------------------------

  defp save_definition(flag, d, actor, new? \\ false) do
    cs =
      flag
      |> Ecto.Changeset.cast(d, [:archived_at | Check.def_fields()])
      |> Ecto.Changeset.unique_constraint(:key, name: :flags_project_id_key_index)
      |> Ecto.Changeset.foreign_key_constraint(:owner_member_id)
      |> Ecto.Changeset.foreign_key_constraint(:project_id)

    with {:ok, flag} <- result(Repo.insert_or_update(cs)),
         {:ok, _} <- revision(flag.id, nil, def_version(flag.id), definition_json(flag), actor),
         :ok <- touch_envs(flag, actor, new?),
         do: {:ok, flag}
  end

  defp touch_envs(flag, actor, new?) do
    flag.project_id
    |> Tenancy.list_environments()
    |> Enum.reduce_while(:ok, fn env, :ok ->
      case put_state(flag, env.id, %{}, actor, new?) do
        {:ok, _} -> {:cont, :ok}
        {:error, e} -> {:halt, {:error, %{e | message: "environment #{env.slug}: #{e.message}"}}}
      end
    end)
  end

  # `new?`: the flag is being created, so a missing row is its first state (version 1), not the virtual default;
  # `opts[:plan]`: the rollout plan making the write (every other active plan of this rule may pause, 05 §5.1);
  # `opts[:comment]`: the revision comment
  defp put_state(flag, env_id, changes, actor, new?, opts \\ []) do
    existing = Repo.get_by(EnvState, flag_id: flag.id, env_id: env_id)
    base = Map.take(existing || default_state(flag, env_id), Check.state_fields())
    prereqs? = Map.get(changes, :prerequisites, base.prerequisites) not in [nil, []]
    graph = if prereqs?, do: graph(flag, env_id), else: %{}

    with :ok <- sets_ok(changes, flag, env_id),
         :ok <- frozen_ok(changes, base, flag, env_id),
         {:ok, changes} <- policies_ok(changes, flag, env_id),
         {:ok, s} <- Check.state(changes, base, flag, graph),
         {:ok, row} <- write_row(existing, if(new?, do: 1, else: 2), flag, env_id, s, actor),
         {:ok, _} <-
           revision(flag.id, env_id, row.version, state_json(row), actor, opts[:comment]),
         :ok <- routed(flag, env_id, actor, not new? and (changes != %{} or row.enabled)) do
      if not new?, do: Rollouts.state_written(flag, env_id, base, row, actor, opts[:plan])
      if not new?, do: flag_changed(flag, env_id, base, row, actor)

      hint = if Map.keys(changes) == [:enabled], do: {flag.key, row.enabled, row.version}
      changed(env_id, hint)
      {:ok, row}
    end
  end

  # R-15: routing is a deploy (see the moduledoc); `authorize?`: the write changes what the env routes
  defp routed(%{value_type: :branch} = flag, env_id, actor, authorize?) do
    case Application.get_env(:ket, __MODULE__, [])[:branch_routing] do
      nil -> :ok
      mod -> mod.flag_written(actor, env_id, flag.key, authorize: authorize?)
    end
  end

  defp routed(_flag, _env_id, _actor, _authorize?), do: :ok

  # the env event `flag.changed` (automatic `flag` annotations, 22 §19), in the caller's transaction
  defp flag_changed(flag, env_id, base, row, actor) do
    fields = for f <- Check.state_fields(), Map.get(base, f) != Map.get(row, f), do: f

    change =
      case fields do
        [:enabled] -> if row.enabled, do: "enabled", else: "disabled"
        _ -> Enum.join(fields, ", ")
      end

    if fields != [],
      do:
        :ok =
          Ket.Webhooks.enqueue("flag.changed", env_id, actor, %{
            flag_id: flag.id,
            flag_key: flag.key,
            version: row.version,
            enabled: row.enabled,
            change: change,
            changes: fields
          })
  end

  # R-15: branch priorities break routing ties, so no two branch flags of a project share one
  defp priority_ok(%{value_type: :branch, branch_priority: p}, project_id, flag_id) do
    # check-then-insert: concurrent creates must not both pass
    if Repo.dialect() == :postgres,
      do:
        Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
          "ket.branch_priority:" <> project_id
        ])

    q =
      from f in Flag,
        where:
          f.project_id == ^project_id and f.value_type == :branch and f.branch_priority == ^p and
            is_nil(f.deleted_at)

    if Repo.exists?(if(flag_id, do: where(q, [f], f.id != ^flag_id), else: q)),
      do: Check.err("branch_priority", "another branch flag of the project has priority #{p}"),
      else: :ok
  end

  defp priority_ok(_d, _project_id, _flag_id), do: :ok

  defp write_row(nil, version, flag, env_id, s, actor),
    do:
      %EnvState{flag_id: flag.id, env_id: env_id}
      |> Ecto.Changeset.change(Map.merge(s, %{version: version, updated_by: actor_id(actor)}))
      |> Repo.insert()
      |> result()

  defp write_row(existing, _version, _flag, _env_id, s, actor),
    do:
      existing
      |> Ecto.Changeset.change(
        Map.merge(s, %{version: existing.version + 1, updated_by: actor_id(actor)})
      )
      |> Repo.update()
      |> result()

  @doc """
  Bumps the config version of every live env of the project and broadcasts the change (in the caller's
  transaction), so snapshots and streams rebuild from the stored rows: `Ket.Flags.Lifecycle` calls it when an
  archived flag's 30 days end (OD-49).
  """
  @spec republish(String.t()) :: :ok
  def republish(project_id) do
    for e <- Tenancy.list_environments(project_id), do: changed(e.id, nil)
    :ok
  end

  defp changed(env_id, toggle) do
    version = Tenancy.bump_config_version(env_id)
    # 05 §6.5: push the new rules to subscribed edge endpoints
    :ok = RulesWebhook.enqueue(env_id)

    Repo.after_commit(fn ->
      with {key, enabled, fv} <- toggle,
           do:
             Phoenix.PubSub.broadcast(
               Ket.PubSub,
               topic(env_id),
               {:flag_toggled, env_id, key, enabled, fv, version}
             )

      Phoenix.PubSub.broadcast(Ket.PubSub, topic(env_id), {:cfg_changed, :flags, version})
    end)
  end

  defp default_state(flag, env_id) do
    [%{"key" => off} | _] = flag.variants

    %EnvState{
      flag_id: flag.id,
      env_id: env_id,
      version: 1,
      enabled: false,
      off_variant: off,
      default_serve: %{"variant" => off},
      rules: [],
      targets: %{},
      prerequisites: [],
      bucket_by: "user",
      # 05 §9: exposures are off by default for remote config
      track_exposures: flag.value_type != :json,
      hook_enabled: false,
      allow_user_overrides: false,
      allow_script_control: false,
      locality: :local
    }
  end

  defp revision(flag_id, env_id, version, state, actor, comment \\ nil) do
    %Revision{
      id: Revision.new_id(),
      flag_id: flag_id,
      env_id: env_id,
      version: version,
      state: state,
      actor_kind: Atom.to_string(actor.kind),
      actor_id: actor_id(actor),
      comment: comment
    }
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint(:version,
      name: :flag_revisions_flag_id_env_id_version_index
    )
    |> Repo.insert()
    |> result()
  end

  defp def_version(flag_id) do
    max =
      Repo.one(
        from r in Revision,
          where: r.flag_id == ^flag_id and is_nil(r.env_id),
          select: max(r.version)
      )

    (max || 0) + 1
  end

  defp definition_json(flag),
    do: json(Map.take(flag, [:salt, :archived_at, :value_type | Check.def_fields()]))

  defp state_json(row), do: json(Map.take(row, EnvFlag.state_fields()))
  defp json(map), do: map |> Jason.encode!() |> Jason.decode!()

  # the env's other live flags, for prerequisite checks
  defp graph(flag, env_id) do
    from(f in Flag,
      left_join: s in EnvState,
      on: s.flag_id == f.id and s.env_id == ^env_id,
      where:
        f.project_id == ^flag.project_id and f.id != ^flag.id and is_nil(f.archived_at) and
          is_nil(f.deleted_at),
      select: {f.key, f.variants, s.prerequisites}
    )
    |> Repo.all()
    |> Map.new(fn {k, vs, ps} ->
      {k, %{variants: Enum.map(vs, & &1["key"]), prerequisites: ps || []}}
    end)
  end

  # other live flags whose prerequisites name this flag: `d` nil = archive, else the new definition
  defp dependents_ok(flag, d) do
    uses =
      from(s in EnvState,
        join: f in Flag,
        on: f.id == s.flag_id,
        where:
          f.project_id == ^flag.project_id and f.id != ^flag.id and is_nil(f.archived_at) and
            is_nil(f.deleted_at),
        select: {f.key, s.prerequisites}
      )
      |> Repo.all()
      |> Enum.flat_map(fn {k, ps} ->
        for %{"flag" => f, "variants" => vs} <- ps, f == flag.key, do: {k, vs}
      end)

    case Enum.find(uses, &breaks?(&1, flag.key, d)) do
      nil -> :ok
      {k, _} -> {:error, Error.new(:conflict, "flag #{k} uses #{flag.key} as a prerequisite")}
    end
  end

  defp breaks?(_use, _key, nil), do: true

  defp breaks?({_, vs}, key, d),
    do: d.key != key or vs -- Enum.map(d.variants, & &1["key"]) != []

  # shortcut: reads flushed overrides only (UserKV.holders), so one set within the owner's flush interval slips
  # through and shows as variant_missing; upgrade if that window matters
  defp overrides_ok(flag, d) do
    removed = Enum.map(flag.variants, & &1["key"]) -- Enum.map(d.variants, & &1["key"])
    envs = Repo.all(from s in EnvState, where: s.flag_id == ^flag.id, select: s.env_id)

    case removed != [] && override_users(envs, "$flags." <> flag.key, removed, nil, []) do
      users when is_list(users) and users != [] ->
        {:error,
         Error.new(
           :conflict,
           "per-user overrides of #{flag.key} use a removed variant: clear them first",
           %{users: users}
         )}

      _ ->
        :ok
    end
  end

  @max_listed 20

  defp override_users([], _key, _removed, _after, acc), do: acc
  defp override_users(_envs, _key, _removed, _after, acc) when length(acc) >= @max_listed, do: acc

  defp override_users([env | rest] = envs, key, removed, after_, acc) do
    {:ok, {rows, next}} = Ket.UserKV.holders(env, key, limit: 200, after: after_)
    acc = acc ++ for(%{value: %{"variant" => v}} = r <- rows, v in removed, do: r.user_id)
    acc = Enum.take(acc, @max_listed)

    if next,
      do: override_users(envs, key, removed, next, acc),
      else: override_users(rest, key, removed, nil, acc)
  end

  defp json_budget(%{value_type: :json, variants: variants}, project_id, flag_id) do
    others =
      Repo.all(
        from f in Flag,
          where:
            f.project_id == ^project_id and f.value_type == ^:json and is_nil(f.archived_at) and
              is_nil(f.deleted_at),
          select: {f.id, f.variants}
      )

    total =
      Enum.sum(
        for {id, vs} <- [{nil, variants} | others],
            id == nil or id != flag_id,
            v <- vs,
            do: byte_size(Jason.encode!(v["value"]))
      )

    check(
      total <= @max_json_bytes,
      :invalid_input,
      "json flag values of a project are at most 512 KB in total"
    )
  end

  defp json_budget(_d, _project_id, _flag_id), do: :ok

  defp env_query(env, archived?) do
    q =
      from f in Flag,
        left_join: s in EnvState,
        on: s.flag_id == f.id and s.env_id == ^env.id,
        where: f.project_id == ^env.project_id and is_nil(f.deleted_at),
        order_by: f.key,
        select: {f, s}

    if archived?, do: q, else: where(q, [f], is_nil(f.archived_at))
  end

  defp env_flag(env_id, {flag, state}),
    do: EnvFlag.new(flag, state || default_state(flag, env_id))

  defp env(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "environment not found")}
      env -> {:ok, env}
    end
  end

  defp live_definition(project_id, key) do
    case get_definition(project_id, key) do
      {:ok, %Flag{archived_at: nil} = flag} -> {:ok, flag}
      {:ok, _} -> {:error, Error.new(:conflict, "flag #{key} is archived")}
      error -> error
    end
  end

  defp not_found(key), do: {:error, Error.new(:not_found, "flag #{inspect(key)} not found")}

  @doc """
  Serializes state writes of one flag in one environment until the transaction ends, so a read-modify-write
  (set_state's rules, put_state's version bump) cannot lose a concurrent one. On SQLite `Repo.transact_write/2`
  (IMMEDIATE) already serializes writers. Call it inside a transaction, before the read the write depends on.
  """
  @spec serialize(String.t(), String.t()) :: :ok
  def serialize(env_id, key) do
    if Repo.dialect() == :postgres,
      do:
        Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
          "ket.flag_state:#{env_id}:#{key}"
        ])

    :ok
  end

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))

  defp result({:ok, _} = ok), do: ok
  defp result({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}

  defp check(true, _code, _msg), do: :ok
  defp check(false, code, msg), do: {:error, Error.new(code, msg)}

  defp actor_id(%Actor{id: id, kind: kind}), do: id || Atom.to_string(kind)

  # not a secret: it only decorrelates the buckets of different flags (05 §4.1)
  defp salt, do: for(_ <- 1..8, into: "", do: <<Enum.random(@alphabet)>>)
end
