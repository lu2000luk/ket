defmodule Ket.Scripts.BranchRouting do
  @moduledoc """
  Branch routing (R-15, 03 §21.7): `branch` flags route the scripts and hooks in their `branch_scope` to branch
  deployments (`script_deployments.branch` = a free git branch, stable track only).

  - `compile/3` (the handler registry, `Ket.Scripts.Deployments.fetch/1`): per (hook, script) that has a handler in
    the env set or on a deployed branch, the enabled in-scope branch flags ordered by the specificity of their best
    matching selector (3: literal script and hook; 2: literal script; 1: script glob and literal hook; 0: globs),
    then `branch_priority`, and the script's branch handlers (`:none` where that branch's version lacks the hook).
  - `select/4` (dispatch step 1b, `Ket.Scripts.Dispatch`): evaluates those flags once for the invocation's user
    (`Ket.Flags.Snapshot.evaluate_all/3`, trusted, without the profile fill; no user → the default rule), logs their
    exposures (`$flag_exposure`, deduped 1 h per node with `/f/v1`'s key), then per routed script takes the first
    candidate whose variant (`scripts[slug] ?? base`) names a branch with a deployment of it; none → the env set's
    handler. A disabled or failed flag routes nothing.
  - `sync/4` (in the caller's transaction): makes the env's branch deployments what its enabled branch flags'
    served variants (off variant, default serve, rules, targets) reference, for the scripts in each flag's scope,
    from the ready versions of the branch head's directories (a directory without one keeps its deployment). The
    deploy gates are `Ket.Scripts.GitDeploy.approval/5`'s: applied now, or a deploy request (request branch
    `ket/branches`, `source` `flag` or the push's) that supersedes the pending one. A branch no longer referenced has
    its deployments in the env ended. The registry is reloaded after commit either way.
  - `flag_written/4`: `Ket.Flags.Store`'s `branch_routing` callback; a change of routing needs `scripts:deploy` on
    the env, then `sync/4`. `branch_moved/5`: a push to (or deletion of) a free branch syncs the envs routing it; a
    deletion warns with the flags still naming it.
  """
  import Ecto.Query

  alias Ket.{Actor, Authz, Error, Ingest, Repo, Tenancy}
  alias Ket.Flags.{Snapshot, Store}
  alias Ket.Git.Store, as: GitStore
  alias Ket.Ingest.Dedup
  alias Ket.Scripts.Bridge.Events
  alias Ket.Scripts.{Capabilities, Deployment, Deployments, DeployRequests, GitDeploy, Script}

  @request_branch "ket/branches"
  # 05 §7.1, as /f/v1: one exposure per (env, unit, flag, variant) per hour and node
  @dedupe_ms 3_600_000

  # --- registry ----------------------------------------------------------------------------------------------

  @doc """
  The registry's `routing` (see the moduledoc): `env_hooks` is the env set's `%{hook_id => [handler]}`, `branches`
  `[{branch, slug, [{hook_id, handler}]}]` (one per branch deployment), `flags` the env's `Ket.Flags.EnvFlag`s.
  Returns `%{hook_id => %{slug => %{flags: [key], branches: %{branch => handler | :none}}}}`, only for scripts some
  branch deploys and some enabled branch flag scopes.
  """
  @spec compile(map(), [{String.t(), String.t(), [{String.t(), map()}]}], [map()]) :: map()
  def compile(env_hooks, branches, flags) do
    flags =
      for f <- flags,
          to_string(f.value_type) == "branch",
          f.enabled,
          is_nil(f.archived_at),
          is_list(f.branch_scope),
          do: f

    by_slug =
      Enum.reduce(branches, %{}, fn {b, slug, pairs}, acc ->
        Map.update(acc, slug, %{b => Map.new(pairs)}, &Map.put(&1, b, Map.new(pairs)))
      end)

    env_pairs = for {id, hs} <- env_hooks, h <- hs, do: {id, h.script}
    branch_pairs = for {slug, bm} <- by_slug, {_, hm} <- bm, {id, _} <- hm, do: {id, slug}

    for {id, slug} <- Enum.uniq(env_pairs ++ branch_pairs),
        bm = by_slug[slug],
        [_ | _] = keys <- [candidates(flags, slug, id)],
        reduce: %{} do
      acc ->
        e = %{flags: keys, branches: Map.new(bm, fn {b, hm} -> {b, Map.get(hm, id, :none)} end)}
        Map.update(acc, id, %{slug => e}, &Map.put(&1, slug, e))
    end
  end

  @doc "The keys of `flags` whose scope matches `(slug, hook)`, by specificity (best first), then priority."
  @spec candidates([map()], String.t(), String.t()) :: [String.t()]
  def candidates(flags, slug, hook) do
    flags
    |> Enum.flat_map(fn f ->
      case specificity(f.branch_scope, slug, hook) do
        nil -> []
        sp -> [{-sp, f.branch_priority, f.key}]
      end
    end)
    |> Enum.sort()
    |> Enum.map(&elem(&1, 2))
  end

  @doc "The specificity (0..3, 03 §21.7) of the best selector of `scope` matching `(slug, hook)`, nil when none does."
  @spec specificity([String.t()], String.t(), String.t()) :: 0..3 | nil
  def specificity(scope, slug, hook) do
    scope
    |> Enum.map(&selector(&1, slug, hook))
    |> Enum.reject(&is_nil/1)
    |> Enum.max(fn -> nil end)
  end

  defp selector(sel, slug, hook) do
    {sp, hp} =
      case String.split(sel, "#", parts: 2) do
        [sp] -> {sp, nil}
        [sp, hp] -> {sp, hp}
      end

    if glob?(sp, slug) and hook_match?(hp, hook),
      do: exact(sp) * 2 + if(hp != nil and exact(hp) == 1, do: 1, else: 0)
  end

  # a hook and its .background twin are one hook for scoping
  defp hook_match?(nil, _hook), do: true
  defp hook_match?(hp, hook), do: glob?(hp, hook) or glob?(hp, Events.normalize(hook))

  defp exact(pattern), do: if(String.contains?(pattern, "*"), do: 0, else: 1)

  @doc "Whether `s` matches glob `pattern`: `*` matches any run of characters, nothing else is special."
  @spec glob?(String.t(), String.t()) :: boolean()
  def glob?(pattern, s) do
    case String.split(pattern, "*") do
      [literal] ->
        literal == s

      [first | rest] ->
        String.starts_with?(s, first) and
          tail(rest, binary_part(s, byte_size(first), byte_size(s) - byte_size(first)))
    end
  end

  defp tail([last], s), do: String.ends_with?(s, last)
  defp tail(["" | rest], s), do: tail(rest, s)

  defp tail([mid | rest], s) do
    case :binary.match(s, mid) do
      {at, len} -> tail(rest, binary_part(s, at + len, byte_size(s) - at - len))
      :nomatch -> false
    end
  end

  # --- dispatch ----------------------------------------------------------------------------------------------

  @doc """
  Dispatch step 1b: `handlers` (the env set's, of one hook) with every script of `per_slug` (the hook's routing)
  resolved for `user` (an app user id or nil), in registry order (priority, then slug).
  """
  @spec select(String.t(), [map()], map(), String.t() | nil) :: [map()]
  def select(env_id, handlers, per_slug, user) do
    keys = per_slug |> Enum.flat_map(fn {_, e} -> e.flags end) |> Enum.uniq()
    results = evaluate(env_id, keys, user)
    values = Map.new(results, fn {k, r} -> {k, r.value} end)
    consulted = Enum.flat_map(per_slug, fn {slug, e} -> consulted(e, slug, values) end)
    expose(env_id, user, Map.take(results, consulted))
    {routed, rest} = Enum.split_with(handlers, &Map.has_key?(per_slug, &1.script))
    env_set = Enum.group_by(routed, & &1.script)

    picked =
      Enum.flat_map(per_slug, fn {slug, e} ->
        case pick(e, slug, values) do
          nil -> Map.get(env_set, slug, [])
          :none -> []
          h -> [h]
        end
      end)

    Enum.sort_by(rest ++ picked, &{Map.get(&1, :priority, 0), &1.script})
  end

  @doc """
  The branch handler of `slug` that flag `values` (`%{key => variant value}`, a missing key routes nothing) pick in
  routing entry `e`: a handler, `:none` (the chosen branch's version lacks the hook) or nil (the env set's).
  """
  @spec pick(map(), String.t(), map()) :: map() | :none | nil
  def pick(%{flags: keys, branches: bs}, slug, values) do
    Enum.find_value(keys, fn k ->
      with b when is_binary(b) <- branch(Map.get(values, k), slug), do: Map.get(bs, b)
    end)
  end

  @doc """
  The flag keys of routing entry `e` that decided `slug`'s handler for `values`: 03 §21.7 stops at the first flag
  whose variant names a deployed branch, so it and the ones before it log an exposure; a shadowed flag's experiment
  never ran its variant for this user.
  """
  @spec consulted(map(), String.t(), map()) :: [String.t()]
  def consulted(%{flags: keys, branches: bs}, slug, values) do
    {passed, rest} =
      Enum.split_while(keys, &(not Map.has_key?(bs, branch(Map.get(values, &1), slug))))

    passed ++ Enum.take(rest, 1)
  end

  @doc "The branch a variant value routes `slug` to: `scripts[slug] ?? base` (a string is `{base}`), or nil."
  @spec branch(term(), String.t() | nil) :: String.t() | nil
  def branch(b, _slug) when is_binary(b), do: b

  def branch(%{} = v, slug) do
    case v["scripts"] do
      %{^slug => b} when is_binary(b) -> b
      _ -> if is_binary(v["base"]), do: v["base"]
    end
  end

  def branch(_v, _slug), do: nil

  # key => evaluation result; no snapshot (the app DB is down) routes nobody, so the env set serves
  defp evaluate(env_id, keys, user) do
    ctx = if is_binary(user), do: %{"user" => %{"appId" => user}}, else: %{}

    case Snapshot.evaluate_all(env_id, ctx, keys: keys, trusted: true, fill: false) do
      {:ok, _version, results} ->
        for {k, r} <- results, r.reason not in ~w(DISABLED ERROR), into: %{}, do: {k, r}

      {:error, _} ->
        %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  # 03 §21.7: branch A/B tests read their exposures like any flag's (05 §8)
  defp expose(_env_id, user, _results) when not is_binary(user), do: :ok

  defp expose(env_id, user, results) do
    fresh =
      for {k, r} <- results,
          r.track and r.reason not in ~w(ERROR UNVERIFIED),
          id = {:flag_exposure, r.unit || user, k, r.variant},
          not Dedup.seen?(env_id, id),
          do: {id, r}

    if fresh != [] do
      for {id, _} <- fresh, do: Dedup.put(env_id, id, @dedupe_ms)
      events = for {_, r} <- fresh, do: exposure(r, user)

      # never on the dispatch path: a failed append loses only analytics
      {:ok, _} =
        Task.start(fn ->
          Ingest.append_events(%{kind: :sk, env_id: env_id}, events, %{ip: nil})
        end)
    end

    :ok
  end

  defp exposure(r, user) do
    props =
      %{
        "$flag" => r.key,
        "$flag_id" => r.flag_id,
        "$variant" => r.variant,
        "$reason" => r.reason,
        "$reason_detail" => r.reason_detail,
        "$rule_id" => r.rule_id,
        "$flag_version" => r.flag_version,
        "$experiment_id" => r.experiment_id,
        "$unit" => r.unit,
        "$eval_source" => "dispatch"
      }
      |> Map.reject(&is_nil(elem(&1, 1)))
      |> Jason.encode!()

    {"$flag_exposure", System.os_time(:millisecond), nil, user, nil, nil, 0,
     Ecto.UUID.bingenerate(), props, nil, nil, [], [], true}
  end

  # --- branch deployments ------------------------------------------------------------------------------------

  @doc """
  `Ket.Flags.Store`'s callback after a branch flag `key` was written in `env_id` (its transaction): with
  `authorize: true` (the write changes what the env routes) the actor needs `scripts:deploy` on the env, then
  `sync/4`. `:ok` or the error that rolls the write back.
  """
  @spec flag_written(Ket.Actor.t(), String.t(), String.t(), keyword()) ::
          :ok | {:error, Error.t()}
  def flag_written(actor, env_id, key, opts) do
    with %{} = env <- Tenancy.get_environment(env_id),
         %{} = project <- Tenancy.get_project(env.project_id),
         :ok <- authorize(acting(actor), project, env, key, opts[:authorize] == true),
         {:ok, _lines} <- sync(actor, project, env, source: :flag, message: "branch flag #{key}") do
      :ok
    else
      nil -> :ok
      {:error, _} = e -> e
    end
  end

  # a scheduled change or rollout step runs as the system for its creator: routing needs the creator's permissions
  defp acting(%Actor{kind: :system, on_behalf_of: m} = a) when is_binary(m),
    do: %Actor{kind: :member, id: m, org_id: a.org_id}

  defp acting(actor), do: actor

  defp authorize(_actor, _project, _env, _key, false), do: :ok

  defp authorize(actor, project, env, key, true) do
    res = %{org_id: project.org_id, project_id: project.id, env_id: env.id}

    if Authz.can?(actor, "scripts:deploy", res),
      do: :ok,
      else:
        {:error,
         Error.new(
           :forbidden,
           "branch flag #{key} routes scripts: changing it in #{env.slug} is a deploy and needs scripts:deploy",
           %{permission: "scripts:deploy"}
         )}
  end

  @doc """
  After a push to (or the deletion of) free branch `b` of `project` by `actor`: syncs every env whose enabled
  branch flags serve a variant naming `b` (`source`: the deploy request source). `{:ok, lines}` for the push's
  report, or `{:error, reason}` (the ref update fails).
  """
  @spec branch_moved(Ket.Actor.t(), map(), String.t(), boolean(), atom()) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def branch_moved(actor, project, b, deleted?, source) do
    project.id
    |> Tenancy.list_environments()
    |> Enum.reduce_while({:ok, []}, fn env, {:ok, acc} ->
      flags = branch_flags(env.id)
      naming = for f <- flags, b in names(Enum.map(f.variants, & &1["value"])), do: f.key

      warn =
        if deleted? and naming != [],
          do: ["warning: #{env.slug} branch flags still name #{b}: #{Enum.join(naming, ", ")}"],
          else: []

      if Enum.any?(flags, &(&1.enabled and b in names(served(&1)))),
        do: resync(actor, project, env, b, source, acc ++ warn),
        else: {:cont, {:ok, acc ++ warn}}
    end)
  end

  defp resync(actor, project, env, b, source, acc) do
    case sync(actor, project, env, source: source, message: "#{b} moved") do
      {:ok, lines} -> {:cont, {:ok, acc ++ lines}}
      {:error, e} -> {:halt, {:error, "branch routing in #{env.slug} failed: #{e.message}"}}
    end
  end

  @doc """
  Makes `env`'s branch deployments match its branch flags (see the moduledoc), in the caller's transaction. Opts:
  `source` (deploy request source, default `:flag`), `message`. `{:ok, report lines}` or `{:error, %Ket.Error{}}`.
  """
  @spec sync(Ket.Actor.t(), map(), map(), keyword()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def sync(actor, project, env, opts \\ []) do
    # desired/current span every branch flag of the env: writers of different flags must not interleave here
    if Repo.dialect() == :postgres,
      do:
        Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
          "ket.branch_routing:" <> env.id
        ])

    pid = project.id
    repo = GitStore.get_repo(pid)
    flags = for f <- branch_flags(env.id), f.enabled, do: f
    heads = heads(pid, repo, names(Enum.flat_map(flags, &served/1)))

    desired =
      for f <- flags, value <- served(f), pair <- routes(f, value, heads), into: %{}, do: pair

    current = current(env.id)

    deploys =
      for {{b, slug}, tree} <- desired,
          v = GitDeploy.ready_version(pid, slug, tree),
          cur <- [current[{b, slug}]],
          cur == nil or cur.script_version_id != v.id,
          do: {change("deploy", b, slug, cur, v), v}

    ends =
      for {{b, slug}, d} <- current,
          not Map.has_key?(desired, {b, slug}),
          do: change("end", b, slug, d, nil)

    cap_diff =
      for {%{"slug" => slug}, v} <- deploys,
          stable <- [Deployments.live(env.id, v.script_id, :stable)],
          [_ | _] = caps <-
            [Capabilities.escalation(stable && stable.granted_caps, v.manifest["capabilities"])],
          into: %{},
          do: {slug, caps}

    # scope, priority and enabled are the registry's: reload it even when no deployment moves
    Repo.after_commit(fn -> Deployments.changed(env.id) end)
    put(actor, project, env, repo, Enum.map(deploys, &elem(&1, 0)) ++ ends, cap_diff, opts)
  end

  defp put(actor, _project, env, _repo, [], _cap_diff, _opts) do
    DeployRequests.supersede(env.id, @request_branch, nil, actor.id)
    {:ok, []}
  end

  defp put(actor, project, env, repo, changes, cap_diff, opts) do
    case GitDeploy.approval(acting(actor), project, env, cap_diff, %{}) do
      # no repository: only ends, nothing to review
      {:request, why} when repo != nil ->
        with {:ok, dpr} <-
               DeployRequests.create(actor, env, repo, %{
                 branch: @request_branch,
                 # a routing change is not a commit of one branch
                 commit_sha: <<0::160>>,
                 changes: changes,
                 cap_diff: cap_diff,
                 source: opts[:source] || :flag,
                 message: opts[:message],
                 reason: why
               }),
             do:
               {:ok,
                [
                  why,
                  "branch routing in #{env.slug} waits for approval: #{DeployRequests.url(dpr)}"
                ]}

      _ ->
        t = %{org_id: project.org_id, project_id: project.id, env_id: env.id, env: env}

        with {:ok, _} <-
               GitDeploy.apply_changes(actor, t, changes,
                 message: opts[:message] || "branch routing"
               ) do
          DeployRequests.supersede(env.id, @request_branch, nil, actor.id)

          {:ok,
           for c <- changes do
             verb = if c["op"] == "end", do: "ended", else: "deployed"
             "#{verb} scripts/#{c["slug"]} from #{c["branch"]} in #{env.slug}"
           end}
        end
    end
  end

  defp change(op, b, slug, cur, v) do
    %{
      "op" => op,
      "script" => (v && v.script_id) || cur.script_id,
      "slug" => slug,
      "version" => if(v, do: v.id, else: cur.script_version_id),
      "track" => "stable",
      "branch" => b,
      "rollout_bp" => 10_000,
      "auto_rollback" => %{},
      "base" => cur && cur.script_version_id
    }
  end

  defp branch_flags(env_id), do: for(f <- Store.list(env_id), f.value_type == :branch, do: f)

  # the variant values a flag can serve: its off variant and what the default, rules and targets name
  defp served(f) do
    keys =
      MapSet.new(
        [f.off_variant | serve_keys(f.default_serve)] ++
          Enum.flat_map(f.rules || [], &serve_keys/1) ++ Map.keys(f.targets || %{})
      )

    for v <- f.variants, MapSet.member?(keys, v["key"]), do: v["value"]
  end

  defp serve_keys(%{"variant" => k}), do: [k]
  defp serve_keys(%{"serve" => k}), do: [k]
  defp serve_keys(%{"split" => split}) when is_list(split), do: for([k, w] <- split, w > 0, do: k)
  defp serve_keys(_), do: []

  # every branch the variant values name
  defp names(values) do
    values
    |> Enum.flat_map(fn
      b when is_binary(b) -> [b]
      %{} = m -> [m["base"] | Map.values(m["scripts"] || %{})]
      _ -> []
    end)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  # branch => %{slug => tree} of the branches that exist
  defp heads(_pid, nil, _names), do: %{}

  defp heads(pid, repo, names) do
    for b <- names,
        %{sha: sha} <- [GitStore.ref(repo, "refs/heads/" <> b)],
        into: %{},
        do: {b, GitDeploy.dirs(pid, sha)}
  end

  # [{{branch, slug}, tree}] one served value of `f` routes (scripts in its scope that the branch has)
  defp routes(f, value, heads) do
    {base, over} =
      case value do
        b when is_binary(b) -> {b, %{}}
        %{} = m -> {m["base"], m["scripts"] || %{}}
        _ -> {nil, %{}}
      end

    slugs = Map.keys(Map.get(heads, base) || %{}) ++ Map.keys(over)

    for s <- Enum.uniq(slugs),
        Enum.any?(f.branch_scope || [], &glob?(hd(String.split(&1, "#", parts: 2)), s)),
        b = Map.get(over, s, base),
        is_binary(b),
        tree = heads[b][s],
        do: {{b, s}, tree}
  end

  # the env's live branch deployments by {branch, slug}
  defp current(env_id) do
    from(d in Deployment,
      join: s in Script,
      on: s.id == d.script_id,
      where: d.env_id == ^env_id and d.branch != "" and d.status in ^Deployment.live(),
      select: {d, s.slug}
    )
    |> Repo.all()
    |> Map.new(fn {d, slug} -> {{d.branch, slug}, d} end)
  end
end
