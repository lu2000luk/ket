defmodule Ket.Scripts.GitDeploy do
  @moduledoc """
  Env branches, deploys through git and branch builds (03 §21.1, §21.4, R-18): the scripts side of the project
  repository, plugged into `Ket.Git.Apply.ref_update/4` as its `Ket.Git.Effects`.

  - `repo/1`: the repository with its env refs. On creation `env/<env>` and `refs/ket/deployed/<env>` are
    synthesized per environment from its live set and `main` from production's commit (when it runs anything); on every later use a new
    environment gets its refs the same way and a deleted one loses them.
  - `prebuild/3` (outside any transaction, before the ref update): every `scripts/<slug>/` directory of the pushed
    commits gets a version, deduped by `(script, tree_sha)` (ready or building ones are reused; a failed one is
    rebuilt), at most 4 builds in parallel; a new slug creates the script (`origin: git`, name and runtime from
    `script.json`). Other contexts' `prebuilds` plug-ins run after (the UI Kit compiles, 19 §6). Returns the
    `building scripts/<slug> ... ok` progress lines.
  - `check/3`, `commit/4` (`Ket.Git.Effects`): the build gate (any changed directory without a ready version → `ng
    build failed: scripts/<slug>: <first diagnostic>`), then for `env/<env>` the deploy diff against the live set:
    changed directories deploy (stable, or as a canary with `ket.canary`), removed ones end. When the env requires
    approval, the capability diff needs `scripts:grant` the pusher lacks, or the pusher lacks `scripts:deploy` on
    it, a deploy request is written instead (the push is still accepted).
  - `record/3` after a deploy outside git (dashboard, API, rollback, canary auto-rollback, script delete): a
    synthetic commit on `env/<env>` (that env's tree with the changed directories replaced).

  Invariant: the `scripts/` tree of `refs/ket/deployed/<env>` is the live set: per script its live canary's tree,
  else its live stable one's. It equals the env branch head unless a deploy request is pending or was rejected;
  when it cannot (a direct deploy while a request is pending), Ket writes a commit of the live set for it.
  """
  @behaviour Ket.Git.Effects

  import Ecto.Query

  alias Ket.{Authz, Error, Git, Repo, Tenancy}
  alias Ket.Git.{Object, Ref, Walk}
  alias Ket.Git.Store, as: GitStore

  alias Ket.Scripts.{
    BranchRouting,
    Build,
    Capabilities,
    Deployment,
    Deployments,
    DeployRequest,
    DeployRequests,
    External,
    Script,
    Version
  }

  alias Ket.Scripts.Bundles
  alias Ket.Scripts.Store

  @max_parallel 4
  @slug ~r/^[a-z0-9][a-z0-9_-]{0,62}$/
  @canary_steps [25, 50, 100]
  @ahead_limit 1000

  @doc "The env branch of environment slug `slug`."
  def env_ref(slug), do: "refs/heads/env/" <> slug

  @doc "The read-only ref of what is live in environment `slug`."
  def deployed_ref(slug), do: "refs/ket/deployed/" <> slug

  @doc "Whether `env` requires approval for deploys (01 §4.5): `settings.require_approval` contains `scripts:deploy`."
  def protected?(%{settings: %{} = st}), do: "scripts:deploy" in List.wrap(st["require_approval"])
  def protected?(_), do: false

  # --- the repository ----------------------------------------------------------------------------------------

  @doc "The project's repository, created and synthesized on first use; env refs follow the live environments."
  @spec repo(String.t()) :: Ket.Git.Repository.t()
  def repo(project_id) do
    {repo, created?} =
      case GitStore.get_repo(project_id) do
        nil -> {GitStore.repo(project_id), true}
        repo -> {repo, false}
      end

    reconcile(repo, project_id, created?)
    repo
  end

  defp reconcile(repo, project_id, created?) do
    envs = Tenancy.list_environments(project_id)
    refs = Map.new(GitStore.refs(repo), &{&1.name, &1})
    slugs = MapSet.new(envs, & &1.slug)

    for env <- envs, not Map.has_key?(refs, env_ref(env.slug)), do: synthesize(repo, env, refs)

    for {name, ref} <- refs, slug = Git.env_slug(name), not MapSet.member?(slugs, slug) do
      if GitStore.cas(repo, name, ref, nil, "system") == :ok,
        do: GitStore.log_ref(repo, name, ref.sha, nil, "system", :system)
    end

    if created?, do: synthesize_main(repo, envs)
    :ok
  end

  # a concurrent synthesis loses the compare-and-set and keeps the winner's refs
  defp synthesize(repo, env, refs) do
    sha =
      case refs[deployed_ref(env.slug)] do
        %Ref{sha: sha} ->
          sha

        nil ->
          pid = env.project_id
          tree = put_scripts(pid, nil, live_dirs(env.id))

          write_commit(
            pid,
            tree,
            [],
            "system",
            "env/#{env.slug}: synthesized from its deployments"
          )
      end

    for name <- [env_ref(env.slug), deployed_ref(env.slug)],
        not Map.has_key?(refs, name),
        GitStore.cas(repo, name, nil, sha, "system") == :ok,
        do: GitStore.log_ref(repo, name, nil, sha, "system", :system)
  end

  defp synthesize_main(repo, envs) do
    prod =
      Enum.find(envs, &(&1.kind == :production and &1.slug == "production")) ||
        Enum.find(envs, &(&1.kind == :production))

    name = "refs/heads/" <> repo.default_branch

    # an empty production gives no main: a new project's first push creates it
    with %{} <- prod,
         true <- live_dirs(prod.id) != %{},
         nil <- GitStore.ref(repo, name),
         %Ref{sha: sha} <- GitStore.ref(repo, env_ref(prod.slug)),
         :ok <- GitStore.cas(repo, name, nil, sha, "system") do
      GitStore.log_ref(repo, name, nil, sha, "system", :system)
    end
  end

  # --- trees -------------------------------------------------------------------------------------------------

  @doc """
  Writes a script directory (`files` path => text, plus `package.json` from `package_json`) as git objects of the
  project; `{:ok, tree_sha}`.
  """
  @spec write_dir(String.t(), map(), map() | nil) :: {:ok, Object.sha()} | {:error, term()}
  def write_dir(project_id, files, package_json) do
    files =
      if package_json,
        do: Map.put(files, "package.json", Jason.encode!(package_json, pretty: true) <> "\n"),
        else: files

    {sha, objects} = tree_of(files)
    with {:ok, _} <- GitStore.write(project_id, objects), do: {:ok, sha}
  end

  defp tree_of(files) do
    {direct, nested} = Enum.split_with(files, fn {p, _} -> not String.contains?(p, "/") end)

    subs =
      nested
      |> Enum.group_by(
        fn {p, _} -> hd(String.split(p, "/", parts: 2)) end,
        fn {p, t} -> {List.last(String.split(p, "/", parts: 2)), t} end
      )
      |> Enum.map(fn {dir, fs} -> {dir, tree_of(fs)} end)

    entries =
      for({name, text} <- direct, do: {"100644", name, Object.sha(:blob, text)}) ++
        for {name, {sha, _}} <- subs, do: {"40000", name, sha}

    body = Object.encode_tree(entries)

    {Object.sha(:tree, body),
     [{:tree, body} | for({_, text} <- direct, do: {:blob, text})] ++
       Enum.flat_map(subs, fn {_, {_, objs}} -> objs end)}
  end

  @doc "The `scripts/<slug>/` directories of a commit: `%{slug => tree_sha}` (none for nil or a non-commit)."
  @spec dirs(String.t(), Object.sha() | nil) :: %{String.t() => Object.sha()}
  def dirs(_pid, nil), do: %{}

  def dirs(pid, commit) do
    with {:ok, root} <- root_tree(pid, commit),
         {"40000", _, scripts} <- entry(pid, root, "scripts") do
      for {"40000", name, sha} <- entries(pid, scripts), into: %{}, do: {name, sha}
    else
      _ -> %{}
    end
  end

  defp root_tree(pid, commit) do
    with {:ok, :commit, body} <- GitStore.body(pid, commit),
         {:ok, c} <- Object.parse_commit(body),
         do: {:ok, c.tree}
  end

  defp entries(_pid, nil), do: []

  defp entries(pid, tree) do
    with {:ok, :tree, body} <- GitStore.body(pid, tree),
         {:ok, es} <- Object.parse_tree(body) do
      es
    else
      _ -> []
    end
  end

  defp entry(pid, tree, name), do: Enum.find(entries(pid, tree), fn {_, n, _} -> n == name end)

  # `root` (nil = empty) with `scripts/` holding exactly `dirs` (its non-directory entries and the other top-level
  # entries are kept)
  defp put_scripts(pid, root, dirs) do
    {scripts_entry, rest} =
      Enum.split_with(entries(pid, root), fn {_, n, _} -> n == "scripts" end)

    files =
      case scripts_entry do
        [{"40000", _, sha}] -> Enum.reject(entries(pid, sha), &match?({"40000", _, _}, &1))
        _ -> []
      end

    scripts = files ++ for({slug, t} <- dirs, do: {"40000", slug, t})
    sbody = Object.encode_tree(scripts)

    top =
      if scripts == [], do: rest, else: [{"40000", "scripts", Object.sha(:tree, sbody)} | rest]

    body = Object.encode_tree(top)
    {:ok, _} = GitStore.write(pid, [{:tree, body}, {:tree, sbody}])
    Object.sha(:tree, body)
  end

  @doc "Writes a commit of `tree` with `parents`, authored by member/actor id `by` (else `Ket`); returns its id."
  @spec write_commit(String.t(), Object.sha(), [Object.sha()], String.t(), String.t()) ::
          Object.sha()
  def write_commit(pid, tree, parents, by, message) do
    ident = ident(by)

    body =
      Object.encode_commit(%{
        tree: tree,
        parents: parents,
        author: ident,
        committer: ident,
        message: if(String.ends_with?(message, "\n"), do: message, else: message <> "\n")
      })

    {:ok, [sha]} = GitStore.write(pid, [{:commit, body}])
    sha
  end

  defp ident(by) do
    now = System.os_time(:second)

    case is_binary(by) and String.starts_with?(by, "mem_") and Tenancy.get_member(by) do
      %{email: email, name: name} when is_binary(email) ->
        Object.ident(if(name in [nil, ""], do: email, else: name), email, now)

      _ ->
        Object.ident("Ket", "ket@ket.invalid", now)
    end
  end

  # --- the live set ------------------------------------------------------------------------------------------

  # live (active, paused, quarantined) env-set rows: [{slug, script, deployment, version}]
  defp live_rows(env_id) do
    Repo.all(
      from(d in Deployment,
        join: v in Version,
        on: v.id == d.script_version_id,
        join: s in Script,
        on: s.id == d.script_id,
        where:
          d.env_id == ^env_id and d.branch == "" and d.status in ^Deployment.live() and
            is_nil(s.deleted_at),
        select: {s.slug, s, d, v}
      )
    )
  end

  @doc "The live set of an environment: `%{slug => tree_sha}`, per script its live canary's tree, else its stable one's."
  @spec live_dirs(String.t()) :: %{String.t() => Object.sha()}
  def live_dirs(env_id) do
    env_id
    |> live_rows()
    # canary last, so it wins
    |> Enum.sort_by(fn {_, _, d, _} -> d.track == :canary end)
    |> Map.new(fn {slug, _, _, v} -> {slug, tree_sha(v)} end)
  end

  @doc "A version's tree (03 §21.3), written from its stored sources the first time a version without one is read."
  @spec tree_sha(Version.t()) :: Object.sha()
  def tree_sha(%Version{tree_sha: <<_::binary-20>> = t}), do: t

  def tree_sha(%Version{} = v) do
    {files, pkg} =
      case Bundles.source(v) do
        {:ok, src} ->
          {src.files, src.package_json}

        # only a source that is really gone gets the placeholder: it is stored for good
        {:error, r} when r in [:no_source, :enoent] ->
          {%{"MISSING_SOURCE" => "the sources of #{v.id} are not in storage\n"}, nil}

        {:error, r} ->
          raise "reading the sources of #{v.id} failed: #{inspect(r)}"
      end

    {:ok, t} = write_dir(v.project_id, files, pkg)
    {1, _} = Repo.update_all(from(x in Version, where: x.id == ^v.id), set: [tree_sha: t])
    t
  end

  # --- record: deploys made outside git ----------------------------------------------------------------------

  @doc """
  After a change of `env_id`'s live set outside git (by member/actor id `by`): commits the directories that changed
  since `refs/ket/deployed/<env>` onto `env/<env>` (author `by`, `message`), then moves the deployed ref to the
  live set. Opts: `via` (ref log, default `:api`, `:system` for `"system"`), `deploy_request_id`, `commit` (the env
  branch moves to this commit, which its forge already accepted). Runs in the caller's transaction.

  In a repository whose primary is on a forge (14 §7.3) the env branch cannot move without the forge: the live set
  changes at once and `config :ket, :forge_writer` (`Ket.GitSource`) commits the directories there afterwards.
  """
  def record(by, env_id, message, opts \\ []) do
    env = Tenancy.get_environment(env_id)
    repo = repo(env.project_id)
    via = opts[:via] || if(by == "system", do: :system, else: :api)
    dpr_id = opts[:deploy_request_id]

    # the non-script trees (ui/, templates/) go live only with the request that carries them, never with an
    # unrelated deploy while a gated push waits (or after it was rejected)
    rest =
      case dpr_id && Repo.get!(DeployRequest, dpr_id) do
        %DeployRequest{branch: "env/" <> slug, commit_sha: sha} when slug == env.slug -> sha
        # no request, or a routing request (no commit of the env branch)
        _ -> :deployed
      end

    sync(repo, env, %{
      by: by,
      via: via,
      message: message,
      dpr_id: dpr_id,
      rest: rest,
      commit: opts[:commit]
    })
  end

  # `rest`: the commit whose non-script top-level entries the live set keeps (`:head`: a push that passed the gates)
  defp sync(repo, env, o) do
    %{by: by, via: via, dpr_id: dpr_id, rest: rest} = o
    pid = env.project_id
    live = live_dirs(env.id)
    head = GitStore.ref(repo, env_ref(env.slug))
    deployed = GitStore.ref(repo, deployed_ref(env.slug))
    hd = dirs(pid, head.sha)
    dd = dirs(pid, deployed.sha)

    # the directories whose live version is not on the env branch
    behind =
      (Map.keys(dd) ++ Map.keys(live))
      |> Enum.uniq()
      |> Enum.reject(
        &(Map.get(dd, &1) == Map.get(live, &1) or Map.get(hd, &1) == Map.get(live, &1))
      )
      |> Map.new(&{&1, Map.get(live, &1)})

    head_sha =
      cond do
        o.commit -> forward!(repo, head, o)
        behind == %{} -> head.sha
        repo.forge_url -> defer(env, head, behind, o)
        true -> commit_dirs(repo, head, behind, o)
      end

    live_sha = live_commit(env, live, head_sha, deployed.sha, rest, by)

    if live_sha != deployed.sha do
      move!(repo, deployed, live_sha, by, via, dpr_id)
      for mod <- plugins(:deploy_hooks), do: :ok = mod.deployed(env, live_sha)
    end

    # everything on the env branch is live: nothing is left for a pending request of it
    if live_sha == head_sha, do: DeployRequests.supersede(env.id, "env/" <> env.slug, nil, by)
    :ok
  end

  defp commit_dirs(repo, head, dirs, o) do
    c = dirs_commit(repo.project_id, head.sha, dirs, o.by, o.message)
    move!(repo, head, c, o.by, o.via, o.dpr_id)
    c
  end

  # the forge already has `commit`: the branch moves to it, unless its follower brought it further meanwhile
  defp forward!(repo, head, o) do
    if head.sha == o.commit or
         Walk.ancestor?(&GitStore.bodies(repo.project_id, &1), o.commit, head.sha) do
      head.sha
    else
      move!(repo, head, o.commit, o.by, o.via, o.dpr_id)
      o.commit
    end
  end

  defp defer(env, head, dirs, o) do
    :ok = Application.fetch_env!(:ket, :forge_writer).defer(env, dirs, o.by, o.message)
    head.sha
  end

  @doc """
  Writes the commit on `base` whose `scripts/<slug>/` are `base`'s with `dirs` (`%{slug => tree_sha | nil}`, nil
  removes one) put in, authored by `by`; `base` itself when that changes nothing.
  """
  @spec dirs_commit(String.t(), Object.sha(), map(), String.t(), String.t()) :: Object.sha()
  def dirs_commit(pid, base, dirs, by, message) do
    old = dirs(pid, base)
    target = Enum.reduce(dirs, old, fn {slug, tree}, acc -> put_dir(acc, slug, tree) end)

    if target == old do
      base
    else
      write_commit(pid, put_scripts(pid, root_or_nil(pid, base), target), [base], by, message)
    end
  end

  # the commit of the live set: `live` scripts plus the other top-level entries of `rest`'s commit
  defp live_commit(env, live, head_sha, deployed_sha, rest, by) do
    pid = env.project_id

    base =
      case rest do
        :head -> head_sha
        :deployed -> deployed_sha
        sha -> sha
      end

    tree = put_scripts(pid, root_or_nil(pid, base), live)

    cond do
      tree == root_or_nil(pid, head_sha) -> head_sha
      tree == root_or_nil(pid, deployed_sha) -> deployed_sha
      true -> write_commit(pid, tree, [deployed_sha], by, "Ket: the live set of #{env.slug}")
    end
  end

  defp root_or_nil(pid, commit) do
    case root_tree(pid, commit) do
      {:ok, t} -> t
      _ -> nil
    end
  end

  defp put_dir(dirs, slug, nil), do: Map.delete(dirs, slug)
  defp put_dir(dirs, slug, tree), do: Map.put(dirs, slug, tree)

  # shortcut: a lost race (two Postgres transactions deploying to one env at once) raises and rolls the Op back;
  # the caller retries
  defp move!(repo, %Ref{} = before, sha, by, via, dpr_id) do
    :ok = GitStore.cas(repo, before.name, before, sha, by)

    {:ok, _} =
      GitStore.log_ref(repo, before.name, before.sha, sha, by, via, %{deploy_request_id: dpr_id})

    :ok
  end

  @doc """
  A deploy to protected `env` outside git (dashboard, API): commits `change` (one `DeployRequest` change map) onto
  `env/<env>` and writes the pending deploy request, whose changes are the whole diff of that commit against the
  live set (so it never drops what an earlier pending request carried). Opts: `source`, `message`, `commit` (the
  commit of the change, already on the forge).
  """
  def propose(actor, env, change, cap_diff, opts) do
    pid = env.project_id
    repo = repo(pid)
    head = GitStore.ref(repo, env_ref(env.slug))
    hd = dirs(pid, head.sha)
    v = Repo.get!(Version, change["version"])
    o = %{by: actor.id, via: :dashboard, dpr_id: nil, message: request_message(change)}
    put = %{change["slug"] => tree_sha(v)}

    sha =
      cond do
        opts[:commit] -> forward!(repo, head, Map.put(o, :commit, opts[:commit]))
        Map.get(hd, change["slug"]) == tree_sha(v) -> head.sha
        true -> commit_dirs(repo, head, put, o)
      end

    target = dirs(pid, sha)

    case env_changes(pid, env, target, %{}) do
      {:ok, changes, diff} ->
        changes = Enum.reject(changes, &(&1["slug"] == change["slug"])) ++ [change]

        DeployRequests.create(actor, env, repo, %{
          branch: "env/" <> env.slug,
          commit_sha: sha,
          changes: changes,
          cap_diff: Map.merge(Map.drop(diff, [change["slug"]]), cap_diff),
          source: opts[:source] || :dashboard,
          message: opts[:message],
          reason: "#{env.slug} requires approval for deploys"
        })

      {:ng, reason} ->
        {:error, Error.new(:conflict, reason)}
    end
  end

  @doc "The commit message of a deploy that waits for approval."
  def request_message(change), do: "deploy request: " <> describe([change])

  # --- builds ------------------------------------------------------------------------------------------------

  @doc """
  Builds every script directory of the commits `shas` that has no ready or building version of its tree yet (see the
  moduledoc). Runs outside a transaction (builds write in their own); returns the progress lines.
  """
  @spec prebuild(Ket.Actor.t(), map(), [Object.sha()]) :: [String.t()]
  def prebuild(actor, project, shas) do
    pid = project.id

    shas
    |> Enum.uniq()
    |> Enum.flat_map(fn sha -> for {slug, tree} <- dirs(pid, sha), do: {slug, tree, sha} end)
    |> Enum.uniq_by(fn {slug, tree, _} -> {slug, tree} end)
    |> Enum.filter(fn {slug, tree, _} ->
      Regex.match?(@slug, slug) and needs_build?(pid, slug, tree)
    end)
    # one slug's trees build in turn (its script row and version numbers are created once), slugs in parallel
    |> Enum.group_by(&elem(&1, 0))
    |> Map.values()
    |> Task.async_stream(fn dirs -> Enum.map(dirs, &build_dir(actor, pid, &1)) end,
      max_concurrency: @max_parallel,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, lines} -> lines end)
    |> Enum.concat(Enum.flat_map(plugins(:prebuilds), & &1.prebuild(pid, Enum.uniq(shas))))
  end

  # a `building` row whose build was interrupted (no build process, past the stale limit) counts as failed
  defp needs_build?(pid, slug, tree) do
    pid
    |> dir_versions(slug, tree)
    |> where([v], v.status in ^[:ready, :building])
    |> Repo.all()
    |> Enum.all?(&(Store.expire(&1).status == :failed))
  end

  defp dir_versions(pid, slug, tree) do
    from(v in Version,
      join: s in Script,
      on: s.id == v.script_id,
      where:
        v.project_id == ^pid and s.slug == ^slug and is_nil(s.deleted_at) and
          v.tree_sha == ^tree
    )
  end

  defp build_dir(actor, pid, {slug, tree, commit}) do
    files = blobs(pid, tree, "")
    meta = json(files["script.json"]) || %{}

    result =
      case script(actor, pid, slug, meta, runtime(files, meta)) do
        {:ok, s} -> build_version(actor, s, version_input(pid, files, meta, tree, commit))
        {:error, m} -> {:error, m}
      end

    case result do
      :ok -> "building scripts/#{slug} ... ok"
      {:error, m} -> "building scripts/#{slug} ... failed: #{m}"
    end
  end

  defp version_input(pid, files, meta, tree, commit) do
    %{
      files:
        Map.filter(files, fn {p, _} ->
          p not in ~w(script.json package.json ket.lock) and Build.source_path?(p)
        end),
      entry: if(is_binary(meta["entry"]), do: meta["entry"], else: "index.ts"),
      package_json: json(files["package.json"]),
      lock: json(files["ket.lock"]),
      message: "git #{binary_part(Object.hex(commit), 0, 12)}: #{subject(pid, commit)}",
      tree_sha: tree,
      git_sha: Object.hex(commit)
    }
  end

  # 12 §5.1: nothing to build, the version is ready (or refused) at once
  defp build_version(actor, %Script{runtime: :external} = s, input) do
    case Repo.transact_write(fn -> Store.create_version(s, input, actor.id) end) do
      {:ok, _} -> :ok
      {:error, e} -> refused(actor, s, input, e)
    end
  end

  # the row commits first (builds write in their own transactions), then the build runs here
  defp build_version(actor, s, input) do
    created =
      Repo.transact_write(fn ->
        with {:ok, v, build} <- Store.new_version(s, input, actor.id), do: {:ok, {v, build}}
      end)

    with {:ok, {v, build}} <- created,
         {:ok, _} <- registered_run(v, build) do
      :ok
    else
      {:error, %Version{} = v} ->
        {:error, first_error(v)}

      {:error, e} ->
        refused(actor, s, input, e)
    end
  end

  defp refused(actor, s, input, e) do
    m = if is_struct(e, Error), do: e.message, else: "invalid version"
    # no row on failure: the gate then reports the dir as not built
    _ = Store.failed_version(s, input, m, actor.id)
    {:error, m}
  end

  # registered like `Build.start/2`, so `Store.expire/1` tells a running build from an interrupted one
  defp registered_run(v, build) do
    {:ok, _} = Registry.register(Build.Registry, v.id, nil)

    try do
      builder().run(v, build)
    after
      Registry.unregister(Build.Registry, v.id)
    end
  end

  defp builder, do: Application.get_env(:ket, __MODULE__, [])[:builder] || Build

  defp runtime(files, meta) do
    cond do
      is_map_key(files, External.file_name()) -> :external
      meta["runtime"] == "elixir" -> :elixir
      true -> :js
    end
  end

  defp script(actor, pid, slug, meta, runtime) do
    case Store.get_script(pid, slug) do
      {:ok, %Script{runtime: r}} when r == :external != (runtime == :external) ->
        {:error,
         "#{slug} is a script with runtime #{r}: #{External.file_name()} needs a script of its own"}

      {:ok, s} ->
        {:ok, s}

      {:error, _} ->
        attrs = %{
          project_id: pid,
          slug: slug,
          name: if(is_binary(meta["name"]), do: String.slice(meta["name"], 0, 200), else: slug),
          runtime: runtime,
          origin: :git,
          created_by: actor.id
        }

        case Store.create_script(attrs) do
          {:ok, s} -> {:ok, s}
          {:error, _} -> {:error, "could not create the script"}
        end
    end
  end

  # path => text of every blob below `tree`
  defp blobs(pid, tree, prefix) do
    Enum.reduce(entries(pid, tree), %{}, fn
      {"40000", name, sha}, acc ->
        Map.merge(acc, blobs(pid, sha, prefix <> name <> "/"))

      {mode, name, sha}, acc when mode in ["100644", "100755", "100664"] ->
        case GitStore.body(pid, sha) do
          {:ok, :blob, body} -> Map.put(acc, prefix <> name, body)
          _ -> acc
        end

      _, acc ->
        acc
    end)
  end

  defp json(nil), do: nil

  defp json(text) do
    case Jason.decode(text) do
      {:ok, %{} = m} -> m
      _ -> nil
    end
  end

  defp subject(pid, commit) do
    with {:ok, :commit, body} <- GitStore.body(pid, commit),
         {:ok, c} <- Object.parse_commit(body) do
      c.message |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 200)
    else
      _ -> ""
    end
  end

  defp first_error(%Version{diagnostics: diags}) do
    case Enum.find(diags || [], &(&1["severity"] == "error")) do
      %{"message" => m} = d -> location(d) <> String.slice(m, 0, 300)
      nil -> "build failed"
    end
  end

  defp location(%{"file" => f, "line" => l}), do: "#{f}:#{l}: "
  defp location(_), do: ""

  # --- Ket.Git.Effects ---------------------------------------------------------------------------------------

  @impl true
  # a free branch deleted: envs routing it fall back (03 §21.7), with a warning naming the flags
  def check(_ctx, %{name: "refs/heads/" <> b, new: nil}, _before) do
    if String.starts_with?(b, "env/"), do: {:ok, nil}, else: {:ok, %{free: b}}
  end

  def check(_ctx, %{new: nil}, _before), do: {:ok, nil}
  def check(ctx, %{name: "refs/heads/env/" <> slug} = u, _before), do: env_check(ctx, u, slug)

  def check(ctx, %{name: "refs/heads/" <> _} = u, before) do
    pid = ctx.project.id
    old = if before, do: dirs(pid, before.sha), else: %{}
    changed = for {slug, t} <- dirs(pid, u.new), Map.get(old, slug) != t, do: {slug, t}

    # envs whose branch flags route this branch get its changed dirs as branch deployments at commit (03 §21.7)
    # a branch of a forge-primary repository is where the forge has it (14 §7.2): a directory without a ready version
    # keeps its previous branch deployment
    with :ok <- if(ctx[:forge] == :follow, do: :ok, else: gate(pid, changed)),
         :ok <- if(ctx[:forge] == :follow, do: :ok, else: tree_checks(pid, nil, u.new)),
         do: {:ok, %{free: String.replace_prefix(u.name, "refs/heads/", "")}}
  end

  def check(_ctx, _u, _before), do: {:ok, nil}

  defp env_check(ctx, u, slug) do
    pid = ctx.project.id

    with {:ok, env} <- env_by_slug(pid, slug),
         :ok <- tree_checks(pid, env, u.new),
         {:ok, changes, cap_diff} <- env_changes(pid, env, dirs(pid, u.new), ctx.options) do
      gate = deploy_gate(ctx, env, u.new)

      {:ok,
       %{
         env: env,
         changes: changes,
         cap_diff: cap_diff,
         gated: gate != nil,
         approval: gate || approval(ctx.actor, ctx.project, env, cap_diff, ctx.options)
       }}
    end
  end

  # other contexts' gates on what an env branch move changes besides scripts (`config :ket, Ket.Scripts.GitDeploy,
  # deploy_gates: [mod]`, each `deploy_gate(ctx, env, deployed_sha, new_sha) :: nil | {:request, why}`; e.g. the UI
  # Kit items of `Ket.UiKit`): the first request turns the push into a deploy request
  defp deploy_gate(ctx, env, sha) do
    deployed = GitStore.ref(ctx.repo, deployed_ref(env.slug))

    Enum.find_value(
      plugins(:deploy_gates),
      &mod_gate(&1, ctx, env, deployed && deployed.sha, sha)
    )
  end

  defp mod_gate(mod, ctx, env, from, to), do: mod.deploy_gate(ctx, env, from, to)

  # modules other contexts plug in (`tree_checks`, `deploy_gates`, `deploy_hooks`: each `deployed(env, commit_sha)`
  # after `refs/ket/deployed/<env>` moved, in the same transaction; `prebuilds`: each `prebuild(project_id, shas)`
  # beside the script builds, outside the transaction, returning progress lines, e.g. the UI Kit compiles)
  defp plugins(key), do: :ket |> Application.get_env(__MODULE__, []) |> Keyword.get(key, [])

  # checks other contexts own on the commit a branch moves to (`config :ket, Ket.Scripts.GitDeploy,
  # tree_checks: [mod]`, each `check_tree(project_id, env | nil, commit_sha) :: :ok | {:ng, reason}`; env is nil
  # for a free branch; e.g. the repo templates of `Ket.Messaging`, which depends on scripts)
  defp tree_checks(pid, env, sha) do
    :tree_checks
    |> plugins()
    |> Enum.find_value(:ok, fn mod ->
      case mod.check_tree(pid, env, sha) do
        :ok -> nil
        ng -> ng
      end
    end)
  end

  @doc """
  What a pull request against `env/<env>` would deploy (14 §7.5): the script directories that differ between `base`
  (where it left the branch) and its head `head`, put into the live set. `{:ok, changes, cap_diff}`, `:nothing`, or
  `{:ng, reason}` when it could not deploy (a failed build). `options` as a push's.
  """
  @spec proposal(Ket.Actor.t(), map(), map(), Object.sha(), Object.sha(), map()) ::
          {:ok, [map()], map()} | :nothing | {:ng, String.t()}
  def proposal(actor, project, env, base, head, options) do
    pid = project.id
    {old, new} = {dirs(pid, base), dirs(pid, head)}
    slugs = changed_dirs(old, new)
    target = Enum.reduce(slugs, live_dirs(env.id), &put_dir(&2, &1, new[&1]))
    ctx = %{actor: actor, project: project, repo: repo(pid)}

    with :ok <- tree_checks(pid, env, head),
         {:ok, changes, cap_diff} <- env_changes(pid, env, target, options) do
      if changes == [] and
           (tops(pid, base) == tops(pid, head) or deploy_gate(ctx, env, head) == nil),
         do: :nothing,
         else: {:ok, changes, cap_diff}
    end
  end

  @doc """
  Whether request `b` of an env branch deploys nothing but what the approved requests `as` showed (14 §7.5): the same
  versions the same way, no other capability, and every other top-level entry of its commit as it is deployed or as
  one of them has it.
  """
  @spec covered?(DeployRequest.t(), [DeployRequest.t()]) :: boolean()
  def covered?(b, as) do
    key = &Map.take(&1, ~w(op slug track rollout_bp version branch))
    shown = for a <- as, c <- a.changes, into: MapSet.new(), do: key.(c)

    caps =
      Enum.reduce(as, %{}, fn a, acc -> Map.merge(acc, a.cap_diff, fn _, x, y -> x ++ y end) end)

    Enum.all?(b.changes, &MapSet.member?(shown, key.(&1))) and
      Enum.all?(b.cap_diff, fn {slug, list} -> list -- Map.get(caps, slug, []) == [] end) and
      tops_covered?(b, as)
  end

  defp tops_covered?(b, as) do
    env = Tenancy.get_environment(b.env_id)
    pid = env.project_id
    deployed = GitStore.ref(repo(pid), deployed_ref(env.slug))
    known = for sha <- [deployed.sha | Enum.map(as, & &1.commit_sha)], do: tops(pid, sha)
    ours = tops(pid, b.commit_sha)
    names = Enum.uniq(Enum.flat_map([ours | known], &Map.keys/1))
    Enum.all?(names, fn n -> Enum.any?(known, &(Map.get(&1, n) == Map.get(ours, n))) end)
  end

  # the top-level entries of a commit besides scripts/
  defp tops(pid, commit) do
    for {mode, name, sha} <- entries(pid, root_or_nil(pid, commit)),
        name != "scripts",
        into: %{},
        do: {name, {mode, sha}}
  end

  defp changed_dirs(old, new),
    do:
      (Map.keys(old) ++ Map.keys(new))
      |> Enum.uniq()
      |> Enum.filter(&(old[&1] != new[&1]))
      |> Enum.sort()

  @doc """
  The script directories of commit `sha` with their versions, sorted (14 §7.5 checks): `[%{slug, tree, version,
  changed}]`; `version` nil when none was built, `changed` against commit `from` (nil: all of them).
  """
  @spec versions(String.t(), Object.sha(), Object.sha() | nil) :: [map()]
  def versions(pid, sha, from) do
    old = dirs(pid, from)

    for {slug, tree} <- Enum.sort(dirs(pid, sha)),
        do: %{
          slug: slug,
          tree: tree,
          version: version_of(pid, slug, tree),
          changed: old[slug] != tree
        }
  end

  @doc "The text of file `name` directly in script directory `tree`, or nil."
  @spec dir_file(String.t(), Object.sha(), String.t()) :: String.t() | nil
  def dir_file(pid, tree, name) do
    with {_, _, sha} <- entry(pid, tree, name),
         {:ok, :blob, body} <- GitStore.body(pid, sha) do
      body
    else
      _ -> nil
    end
  end

  defp env_by_slug(pid, slug) do
    case Enum.find(Tenancy.list_environments(pid), &(&1.slug == slug)) do
      nil -> {:ng, "no environment #{slug}"}
      env -> {:ok, env}
    end
  end

  defp gate(pid, pairs), do: Enum.find_value(pairs, :ok, &gate_dir(pid, &1))

  # nil when the directory has a ready version
  defp gate_dir(pid, {slug, tree}) do
    if Regex.match?(@slug, slug),
      do: built(slug, version_of(pid, slug, tree)),
      else:
        {:ng,
         "scripts/#{slug}: a script directory is named like a slug (lowercase letters, digits, - and _)"}
  end

  defp built(_slug, %Version{status: :ready}), do: nil

  defp built(slug, %Version{status: :building}),
    do: {:ng, "build failed: scripts/#{slug}: still building, retry"}

  defp built(slug, %Version{status: :failed} = v),
    do: {:ng, "build failed: scripts/#{slug}: #{first_error(v)}"}

  defp built(slug, nil), do: {:ng, "build failed: scripts/#{slug}: not built"}

  @doc "The ready version of script `slug`'s directory tree `tree` in the project, or nil."
  def ready_version(pid, slug, tree),
    do:
      Repo.one(
        from(v in dir_versions(pid, slug, tree),
          where: v.status == :ready,
          order_by: [desc: v.number],
          limit: 1
        )
      )

  # the version of a script directory: a ready one, else the newest
  defp version_of(pid, slug, tree) do
    q = from(v in dir_versions(pid, slug, tree), order_by: [desc: v.number], limit: 1)

    case Repo.one(where(q, [v], v.status == :ready)) || Repo.one(q) do
      nil -> nil
      v -> Store.expire(v)
    end
  end

  # the deploy changes that make `env`'s live set equal `dirs` (03 §21.4 step 5)
  defp env_changes(pid, env, dirs, options) do
    live = live_dirs(env.id)

    by_slug =
      env.id
      |> live_rows()
      |> Enum.group_by(fn {slug, _, _, _} -> slug end, fn {_, _, d, v} -> {d.track, {d, v}} end)
      |> Map.new(fn {slug, ts} -> {slug, Map.new(ts)} end)

    deploys = for {slug, tree} <- dirs, Map.get(live, slug) != tree, do: {slug, tree}

    with :ok <- gate(pid, deploys) do
      deployed =
        Enum.flat_map(deploys, fn {slug, tree} ->
          v = version_of(pid, slug, tree)
          deploy_changes(slug, v, tree, Map.get(by_slug, slug, %{}), option(options, :canary))
        end)

      ended =
        for {slug, tracks} <- by_slug,
            not Map.has_key?(dirs, slug),
            {_, {d, _}} <- tracks,
            do: change("end", slug, d)

      cap_diff = for {%{"slug" => slug}, [_ | _] = caps} <- deployed, into: %{}, do: {slug, caps}
      {:ok, Enum.map(deployed, &elem(&1, 0)) ++ ended, cap_diff}
    end
  end

  # [{change, capability escalation}] for one changed directory of `slug`, now at version `v` (tree `tree`)
  defp deploy_changes(slug, v, tree, tracks, canary) do
    {stable, stable_v} = Map.get(tracks, :stable, {nil, nil})
    {live_canary, _} = Map.get(tracks, :canary, {nil, nil})
    caps = Capabilities.escalation(stable && stable.granted_caps, v.manifest["capabilities"])
    end_canary = if live_canary, do: [{change("end", slug, live_canary), []}], else: []

    cond do
      # the directory is back at the stable tree: only the canary ends
      stable_v && tree_sha(stable_v) == tree ->
        end_canary

      is_integer(canary) and stable != nil ->
        auto = %{"steps" => Enum.filter(@canary_steps, &(&1 > canary))}

        c =
          change("deploy", slug, live_canary, v)
          |> Map.merge(%{
            "track" => "canary",
            "rollout_bp" => canary * 100,
            "auto_rollback" => auto
          })

        [{c, caps}]

      true ->
        [{change("deploy", slug, stable, v), caps} | end_canary]
    end
  end

  # one change map (DeployRequest moduledoc): `d` is the live deployment it replaces or ends (its version = base);
  # a deploy brings version `v`
  defp change(op, slug, d, v \\ nil) do
    %{
      "op" => op,
      "script" => (v && v.script_id) || d.script_id,
      "slug" => slug,
      "version" => if(v, do: v.id, else: d.script_version_id),
      "track" => Atom.to_string((d && d.track) || :stable),
      "rollout_bp" => 10_000,
      "auto_rollback" => %{},
      "base" => d && d.script_version_id
    }
  end

  defp option(options, key), do: Map.get(options, key, Map.get(options, Atom.to_string(key)))

  @doc false
  # `:now`, or `{:request, why}`: the deploy waits for approval (protected env, auto-deploy off, no scripts:deploy,
  # new capabilities without scripts:grant); branch routing (`Ket.Scripts.BranchRouting`) shares it
  def approval(actor, project, env, cap_diff, options) do
    # R-19: a key whose grants match branch names deploys through the env branches they match
    res = Map.put(Git.resource(project, env.id), :key, {"branch", "env/" <> env.slug})

    cond do
      protected?(env) ->
        {:request, "#{env.slug} requires approval for deploys"}

      # who pushed to the forge may not deploy, and the follower acts for them (14 §7.5)
      is_binary(option(options, :hold)) ->
        {:request, option(options, :hold)}

      # a linked remote's sync with `auto_deploy: off` (03 §21.6)
      option(options, :auto_deploy) in [:off, "off"] ->
        {:request, "auto-deploy is off for the linked remote"}

      not Authz.can?(actor, "scripts:deploy", res) ->
        {:request, "the pusher lacks scripts:deploy on #{env.slug}"}

      cap_diff != %{} and
          (Ket.Actor.model?(actor) or not Authz.can?(actor, "scripts:grant", res)) ->
        {:request,
         "new capabilities need scripts:grant: " <>
           Enum.map_join(cap_diff, "; ", fn {s, caps} -> "#{s}: #{Enum.join(caps, ", ")}" end)}

      true ->
        :now
    end
  end

  @impl true
  def commit(_ctx, _u, _before, nil), do: {:ok, %{}}

  def commit(ctx, u, _before, %{free: b}) do
    with {:ok, lines} <-
           BranchRouting.branch_moved(ctx.actor, ctx.project, b, u.new == nil, source(ctx.via)),
         do: {:ok, %{messages: lines}}
  end

  # nothing to deploy and no gate: the env branch and the deployed commit move together
  def commit(ctx, _u, _before, %{env: env, changes: [], gated: false}) do
    pushed(ctx, env)
    {:ok, %{messages: []}}
  end

  def commit(ctx, u, _before, %{env: env, approval: {:request, why}} = p) do
    {:ok, dpr} =
      DeployRequests.create(ctx.actor, env, ctx.repo, %{
        branch: "env/" <> env.slug,
        commit_sha: u.new,
        changes: p.changes,
        cap_diff: p.cap_diff,
        source: source(ctx.via),
        message: option(ctx.options, :message),
        reason: why
      })

    {:ok,
     %{
       deploy_request_id: dpr.id,
       messages: [
         "#{why}",
         "deploy to #{env.slug} waits for approval: #{DeployRequests.url(dpr)}"
       ]
     }}
  end

  def commit(ctx, _u, _before, %{env: env, changes: changes}) do
    t = target(ctx.project, env)
    message = option(ctx.options, :message)

    case apply_changes(ctx.actor, t, changes, message: message) do
      {:ok, ds} ->
        pushed(ctx, env)
        lines = for c <- changes, do: "#{verb(c)} scripts/#{c["slug"]} in #{env.slug}#{track(c)}"
        {:ok, %{deployment_ids: Enum.map(ds, & &1.id), messages: lines}}

      {:error, %Error{message: m}} ->
        {:error, "deploy failed: #{m}"}
    end
  end

  # an env branch moved and what it changed is live
  defp pushed(ctx, env) do
    sync(ctx.repo, env, %{
      by: ctx.actor.id,
      via: ctx.via,
      message: "",
      dpr_id: nil,
      rest: :head,
      commit: nil
    })
  end

  defp verb(%{"op" => "end"}), do: "ended"
  defp verb(_), do: "deployed"

  defp track(%{"op" => "deploy", "track" => "canary", "rollout_bp" => bp}),
    do: " (canary #{div(bp, 100)} %)"

  defp track(_), do: ""

  defp source(via) when via in [:push, :dashboard, :api, :remote], do: via
  defp source(_), do: :api

  defp target(project, env),
    do: %{org_id: project.org_id, project_id: env.project_id, env_id: env.id, env: env}

  @doc """
  Applies deploy-request `changes` (DeployRequest moduledoc) to target `t` as `actor`, in the caller's transaction:
  `{:ok, deployments}`. Opts: `message` (the deploy reason), `created_by`, `approved_by`.
  """
  def apply_changes(actor, t, changes, opts \\ []) do
    Enum.reduce_while(changes, {:ok, []}, fn c, {:ok, acc} ->
      case apply_change(actor, t, c, opts) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, d} -> {:cont, {:ok, [d | acc]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, ds} -> {:ok, Enum.reverse(ds)}
      e -> e
    end
  end

  defp apply_change(actor, t, %{"op" => "deploy"} = c, opts) do
    Deployments.deploy_now(actor, t, %{
      branch: c["branch"] || "",
      script_id: c["script"],
      version_id: c["version"],
      track: track_atom(c["track"]),
      rollout_bp: c["rollout_bp"],
      auto_rollback: c["auto_rollback"],
      reason: opts[:message],
      created_by: opts[:created_by],
      approved_by: opts[:approved_by]
    })
  end

  defp apply_change(_actor, t, %{"op" => "end"} = c, opts),
    do:
      Deployments.end_live(
        t,
        c["script"],
        track_atom(c["track"]),
        opts[:message] || "removed from env/#{t.env.slug}",
        c["branch"] || ""
      )

  defp track_atom("canary"), do: :canary
  defp track_atom(_), do: :stable

  @doc "A one-line description of `changes`, for commit messages."
  def describe(changes),
    do:
      Enum.map_join(changes, ", ", fn c ->
        from = if c["branch"] in [nil, ""], do: "", else: " from #{c["branch"]}"
        "#{c["op"]} scripts/#{c["slug"]}#{from} (#{c["track"]})"
      end)

  @doc """
  Per live environment of the repo's project: its env branch and deployed commits, how many commits the branch is
  ahead of what is deployed (pending or rejected deploys), whether it requires approval, the pending request.
  """
  def env_status(repo) do
    for env <- Tenancy.list_environments(repo.project_id) do
      head = GitStore.ref(repo, env_ref(env.slug))
      deployed = GitStore.ref(repo, deployed_ref(env.slug))

      %{
        env_id: env.id,
        slug: env.slug,
        branch: "env/" <> env.slug,
        head: head && Object.hex(head.sha),
        deployed: deployed && Object.hex(deployed.sha),
        ahead: ahead(repo, env.slug),
        protected: protected?(env),
        pending_request_id: DeployRequests.pending_id(env.id, "env/" <> env.slug)
      }
    end
  end

  defp ahead(repo, slug) do
    with %Ref{sha: head} <- GitStore.ref(repo, env_ref(slug)),
         %Ref{sha: live} <- GitStore.ref(repo, deployed_ref(slug)) do
      load = &GitStore.bodies(repo.project_id, &1)
      history = Enum.map(Walk.history(load, head, @ahead_limit), &elem(&1, 0))

      # usually the deployed commit is on the branch's first-parent line; else stop at its first ancestor there
      case Enum.find_index(history, &(&1 == live)) do
        nil ->
          seen = Walk.commits(load, live, @ahead_limit)
          Enum.count(Enum.take_while(history, &(not MapSet.member?(seen, &1))))

        n ->
          n
      end
    else
      _ -> 0
    end
  end
end
