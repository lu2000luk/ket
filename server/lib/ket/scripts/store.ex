defmodule Ket.Scripts.Store do
  @moduledoc """
  Scripts and their versions (03 §9.1, §9.2): CRUD of `scripts`, `create_version/3` (stores the sources, inserts the
  `building` row and starts `Ket.Scripts.Build` after commit), reads with an optional long-poll on the build
  (`get_version/3` `wait_ms`, over PubSub `scv:<id>`), and `diff/3` between two versions.
  """
  import Ecto.Query

  alias Ket.{Error, Repo}
  alias Ket.Repo.Page

  alias Ket.Scripts.{
    Build,
    Bundles,
    Capabilities,
    Deployment,
    Deployments,
    Deps,
    External,
    GitDeploy,
    Hook,
    Script,
    Version
  }

  alias Ket.Scripts.ElixirHooks
  alias Ket.Scripts.ElixirHooks.Build, as: ElixirBuild
  alias Ket.Scripts.Runtime.Proc

  # a build whose node died never finishes: after this it is reported failed
  @stale_s 900

  # --- scripts -----------------------------------------------------------------------------------------------

  def list_scripts(project_id, opts) do
    q = from(s in Script, where: s.project_id == ^project_id and is_nil(s.deleted_at))
    q = if r = opts[:runtime], do: from(s in q, where: s.runtime == ^r), else: q
    q = if o = opts[:origin], do: from(s in q, where: s.origin == ^o), else: q

    q
    |> Page.search([:slug, :name, :description], opts[:q])
    |> Page.counted([asc: :slug, asc: :id], opts[:limit], opts[:after])
  end

  @doc "A live script of the project by `scr_` id or slug."
  def get_script(project_id, id_or_slug) when is_binary(id_or_slug) do
    q = from(s in Script, where: s.project_id == ^project_id and is_nil(s.deleted_at))

    found =
      case Ket.ID.decode(id_or_slug, "scr") do
        {:ok, _} -> Repo.one(from(s in q, where: s.id == ^id_or_slug))
        :error -> Repo.one(from(s in q, where: s.slug == ^id_or_slug))
      end

    if found, do: {:ok, found}, else: {:error, Error.new(:not_found, "script not found")}
  end

  def create_script(attrs), do: Repo.insert(Script.changeset(%Script{}, attrs))

  @doc """
  Updates name, slug or description (by member/actor id `actor_id`); a new slug is re-installed in the registry of
  every env that runs it and renamed on its env branches (`scripts/<old>/` → `scripts/<new>/`, 03 §21.1), so the
  next push does not re-create the old slug as a new script.
  """
  def update_script(%Script{} = s, attrs, actor_id \\ "system") do
    with {:ok, u} <-
           Repo.update(Script.changeset(s, Map.take(attrs, [:name, :description, :slug]))) do
      if u.slug != s.slug, do: renamed(s, u, actor_id)
      {:ok, u}
    end
  end

  defp renamed(s, u, actor_id) do
    for env <- live_envs(s.id, Deployment.live()),
        do: GitDeploy.record(actor_id, env, "rename scripts/#{s.slug} to scripts/#{u.slug}")

    reload_after_commit(live_envs(s.id, [:active]))
  end

  @doc "Soft-deletes the script and ends its live deployments (status `superseded`), reloading those envs."
  def delete_script(%Script{} = s, actor_id) do
    now = DateTime.utc_now()
    envs = live_envs(s.id, Deployment.live())

    from(d in Deployment, where: d.script_id == ^s.id and d.status in ^Deployment.live())
    |> Repo.update_all(
      set: [status: :superseded, ended_at: now, reason: "script deleted by #{actor_id}"]
    )

    with {:ok, s} <- Repo.update(Ecto.Changeset.change(s, deleted_at: now)) do
      for env <- envs do
        Ket.Tenancy.bump_config_version(env)
        GitDeploy.record(actor_id, env, "delete scripts/#{s.slug}")
      end

      reload_after_commit(envs)
      {:ok, s}
    end
  end

  @doc "Ids of the environments where the script has a live deployment."
  def live_env_ids(script_id), do: live_envs(script_id, Deployment.live())

  defp live_envs(script_id, statuses) do
    Repo.all(
      from(d in Deployment,
        where: d.script_id == ^script_id and d.status in ^statuses,
        select: d.env_id,
        distinct: true
      )
    )
  end

  defp reload_after_commit(envs),
    do: Repo.after_commit(fn -> Enum.each(envs, &Deployments.changed/1) end)

  # --- versions ----------------------------------------------------------------------------------------------

  @doc """
  Creates version `number + 1` of `script` from `input` (`files`, `entry`, `package_json`, `lock`, `update_deps`,
  `message`, `api_version`) as `building` and starts its build once the caller's transaction commits.
  """
  @spec create_version(Script.t(), map(), String.t()) :: {:ok, Version.t()} | {:error, Error.t()}
  # 03 §13: an Elixir script's version builds synchronously (`Ket.Scripts.ElixirHooks.build_script_version/2`)
  def create_version(%Script{runtime: :elixir} = s, input, created_by) do
    input = plugin_files(input)

    with :ok <- elixir_source(input),
         {:ok, src_sha} <- store_source(input),
         {:ok, tree} <- tree(s, input),
         {:ok, v} <-
           insert_version(
             s,
             hd(Build.api_versions()),
             src_sha,
             Map.put(input, :tree_sha, tree),
             created_by
           ) do
      ElixirHooks.build_script_version(v, input)
    end
  end

  # 12 §5.1: an external script's version is its checked `ket.external.json`; there is nothing to build
  def create_version(%Script{runtime: :external} = s, input, created_by) do
    with {:ok, manifest, hooks, warnings} <- External.check(input[:files]),
         input = Map.merge(input, %{package_json: nil, entry: nil}),
         {:ok, src_sha} <- store_source(input),
         {:ok, tree} <- tree(s, input),
         {:ok, v} <-
           insert_version(
             s,
             hd(Build.api_versions()),
             src_sha,
             Map.put(input, :tree_sha, tree),
             created_by
           ),
         {:ok, v} <-
           Repo.update(
             Ecto.Changeset.change(v,
               status: :ready,
               manifest: manifest,
               diagnostics: warnings,
               build_ms: 0
             )
           ) do
      Repo.insert_all(Hook, Enum.map(hooks, &Map.put(&1, :script_version_id, v.id)))
      {:ok, v}
    end
  end

  def create_version(%Script{} = s, input, created_by) do
    with {:ok, v, build} <- new_version(s, input, created_by) do
      Repo.after_commit(fn -> Build.start(v, build) end)
      {:ok, v}
    end
  end

  @doc """
  Validates `input` and inserts the `building` row of a new version, without starting its build: `{:ok, version,
  build_input}` for `Ket.Scripts.Build.run/2`. Every version is a git tree (03 §21.3): `input.tree_sha` (a pushed
  `scripts/<slug>/` directory) or the tree written from the files here; `input.git_sha` is the commit it came from.
  """
  @spec new_version(Script.t(), map(), String.t()) ::
          {:ok, Version.t(), map()} | {:error, Error.t()}
  def new_version(%Script{} = s, input, created_by) do
    entry = input[:entry] || "index.ts"
    api = input[:api_version] || hd(Build.api_versions())

    with :ok <- runtime(s),
         :ok <- Build.validate_files(input[:files], entry),
         :ok <- package_json(input[:package_json]),
         :ok <- api_version(api),
         {:ok, src_sha} <- store_source(input),
         {:ok, tree} <- tree(s, input),
         {:ok, v} <- insert_version(s, api, src_sha, Map.put(input, :tree_sha, tree), created_by) do
      build = %{
        files: input.files,
        entry: entry,
        package_json: input[:package_json],
        lock: input[:lock] || previous_lock(s.id),
        update_deps: input[:update_deps] == true,
        require_typecheck: require_typecheck?(s.project_id)
      }

      {:ok, v, build}
    end
  end

  @doc """
  Records a version of a pushed tree that cannot be built at all (`message`, e.g. an Elixir script or a missing
  entry) as `failed`, so the push gate (03 §21.4 step 3) reports it like a build failure.
  """
  def failed_version(%Script{} = s, input, message, created_by) do
    with {:ok, v} <- insert_version(s, hd(Build.api_versions()), nil, input, created_by) do
      diag = %{"source" => "git", "severity" => "error", "message" => message}
      Repo.update(Ecto.Changeset.change(v, status: :failed, diagnostics: [diag]))
    end
  end

  # a plugin version's source is the name of the plugin it deploys
  defp plugin_files(%{plugin: app} = input) when is_binary(app),
    do: Map.put(input, :files, %{"plugin.json" => Jason.encode!(%{"plugin" => app}) <> "\n"})

  defp plugin_files(input), do: input

  defp elixir_source(%{plugin: app}) when is_binary(app), do: :ok

  defp elixir_source(input) do
    case ElixirBuild.check_files(input[:files]) do
      :ok -> :ok
      {:failed, [d | _]} -> {:error, Error.new(:invalid_input, d["message"])}
    end
  end

  defp tree(_s, %{tree_sha: <<_::binary-20>> = sha}), do: {:ok, sha}

  defp tree(s, input) do
    # a git build reads a non-default entry from script.json (03 §21.3)
    files =
      case input[:entry] do
        e when e in [nil, "index.ts"] -> input.files
        e -> Map.put(input.files, "script.json", Jason.encode!(%{entry: e}, pretty: true) <> "\n")
      end

    case GitDeploy.write_dir(s.project_id, files, input[:package_json]) do
      {:ok, sha} ->
        {:ok, sha}

      {:error, r} ->
        {:error, Error.new(:unavailable, "storing the git tree failed: #{inspect(r)}")}
    end
  end

  defp store_source(input) do
    case Bundles.put(:source, Bundles.encode_source(input.files, input[:package_json])) do
      {:ok, sha} ->
        {:ok, sha}

      {:error, r} ->
        {:error, Error.new(:unavailable, "storing the sources failed: #{inspect(r)}")}
    end
  end

  defp insert_version(s, api, src_sha, input, created_by) do
    number =
      (Repo.one(from(v in Version, where: v.script_id == ^s.id, select: max(v.number))) || 0) + 1

    Repo.insert(
      Ecto.Changeset.change(%Version{}, %{
        script_id: s.id,
        project_id: s.project_id,
        number: number,
        status: :building,
        api_version: api,
        compat_date: Proc.compat_date(),
        source_sha256: src_sha,
        message: input[:message],
        tree_sha: input[:tree_sha],
        git_sha: input[:git_sha],
        created_by: created_by
      })
      # a concurrent create took the number: `conflict`, retryable
      |> Ecto.Changeset.unique_constraint(:number, name: :script_versions_script_id_number_index)
    )
  end

  defp runtime(%Script{runtime: :js}), do: :ok

  defp runtime(%Script{runtime: :external}),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "an external script has no code: its only file is #{External.file_name()}"
       )}

  defp runtime(_),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "an Elixir script's versions are created with script_versions.create, not built from a push"
       )}

  defp package_json(nil), do: :ok
  defp package_json(%{"dependencies" => nil}), do: :ok

  defp package_json(%{"dependencies" => %{} = d}),
    do: if(Enum.all?(d, &ranges?/1), do: :ok, else: bad_pkg())

  defp package_json(%{"dependencies" => _}), do: bad_pkg()
  defp package_json(%{}), do: :ok
  defp package_json(_), do: bad_pkg()

  defp ranges?({k, r}), do: is_binary(k) and is_binary(r)

  defp bad_pkg,
    do:
      {:error,
       Error.new(:invalid_input, "package_json.dependencies must map package names to ranges")}

  defp api_version(api) do
    if api in Build.api_versions(),
      do: :ok,
      else:
        {:error,
         Error.new(
           :invalid_input,
           "api_version must be one of #{Enum.join(Build.api_versions(), ", ")}"
         )}
  end

  # the newest ready version's lock: a rebuild keeps its pins (03 §9.2 step 2.2)
  defp previous_lock(script_id) do
    Repo.one(
      from(v in Version,
        where: v.script_id == ^script_id and v.status == :ready,
        order_by: [desc: v.number],
        limit: 1,
        select: v.deps
      )
    )
  end

  defp require_typecheck?(project_id) do
    case Ket.Tenancy.get_project(project_id) do
      %{settings: %{} = st} ->
        get_in(st, ["scripts", "require_typecheck"]) == true or
          st["scripts.require_typecheck"] == true

      _ ->
        false
    end
  end

  def list_versions(project_id, script_id, opts) do
    from(v in Version, where: v.project_id == ^project_id and v.script_id == ^script_id)
    |> then(&if(opts[:status], do: where(&1, [v], v.status == ^opts[:status]), else: &1))
    |> Page.query([desc: :number, desc: :id], opts[:limit], opts[:after])
    |> case do
      {:ok, {vs, next}} -> {:ok, {Enum.map(vs, &expire/1), next}}
      e -> e
    end
  end

  @doc "A version of the project; with `wait_ms` > 0 a `building` one is awaited up to that long."
  def get_version(project_id, id, wait_ms \\ 0) do
    case fetch_version(project_id, id) do
      {:ok, %Version{status: :building}} when wait_ms > 0 ->
        Phoenix.PubSub.subscribe(Ket.PubSub, Build.topic(id))

        try do
          # re-read after subscribing: the build may have finished in between
          with {:ok, %Version{status: :building}} <- fetch_version(project_id, id) do
            receive do
              {:script_version, ^id, s} when s in [:ready, :failed] -> :ok
            after
              wait_ms -> :ok
            end

            fetch_version(project_id, id)
          end
        after
          Phoenix.PubSub.unsubscribe(Ket.PubSub, Build.topic(id))
        end

      other ->
        other
    end
  end

  defp fetch_version(project_id, id) do
    case Ket.ID.decode(id, "scv") do
      {:ok, _} ->
        case Repo.one(from(v in Version, where: v.id == ^id and v.project_id == ^project_id)) do
          nil -> {:error, Error.new(:not_found, "script version not found")}
          v -> {:ok, expire(v)}
        end

      :error ->
        {:error, Error.new(:not_found, "script version not found")}
    end
  end

  @doc false
  # a `building` version whose build is not running on this node and is past the stale limit → `failed`
  def expire(%Version{status: :building, inserted_at: at} = v) do
    if DateTime.diff(DateTime.utc_now(), at) > @stale_s and
         Registry.lookup(Ket.Scripts.Build.Registry, v.id) == [] do
      diag = %{
        "source" => "build",
        "severity" => "error",
        "message" => "the build was interrupted"
      }

      {:ok, v} =
        Repo.update(
          Ecto.Changeset.change(v, status: :failed, diagnostics: v.diagnostics ++ [diag])
        )

      v
    else
      v
    end
  end

  def expire(v), do: v

  @doc "The hooks a version registers (`script_hooks` rows)."
  def hooks(version_id),
    do: Repo.all(from(h in Hook, where: h.script_version_id == ^version_id, order_by: h.hook_id))

  # --- diff --------------------------------------------------------------------------------------------------

  @doc """
  What changed from version `from` to `to` of the same script: per file `added`/`removed`/`changed` with a unified
  line diff (3 lines of context), hooks added/removed and the cached hooks of `to` with their deps (03 §6.4), the
  capability escalation (what a deploy of `to` over `from`
  would need `scripts:grant` for) and the removed capabilities, and dependency versions that changed.
  """
  def diff(project_id, from_id, to_id) do
    with {:ok, a} <- fetch_version(project_id, from_id),
         {:ok, b} <- fetch_version(project_id, to_id),
         :ok <- same_script(a, b),
         {:ok, sa} <- source(a),
         {:ok, sb} <- source(b) do
      paths = Enum.sort(Enum.uniq(Map.keys(sa.files) ++ Map.keys(sb.files)))

      files =
        for p <- paths, sa.files[p] != sb.files[p], do: file_diff(p, sa.files[p], sb.files[p])

      ha = hook_ids(a)
      hb = hook_ids(b)
      ca = a.manifest["capabilities"]
      cb = b.manifest["capabilities"]

      {:ok,
       %{
         from: a.id,
         to: b.id,
         files: files,
         package_json_changed: sa.package_json != sb.package_json,
         hooks: %{added: hb -- ha, removed: ha -- hb, cached: cached_hooks(b)},
         capabilities: %{
           escalation: Capabilities.escalation(ca, cb),
           removed: Capabilities.escalation(cb, ca)
         },
         deps: dep_changes(a.deps, b.deps)
       }}
    end
  end

  @doc """
  The sources of a version as built: `%{id, files: %{path => text}, package_json}` (the editor's side-by-side diff
  and "open this version"). A version whose sources are not in storage answers `unavailable`.
  """
  def version_files(project_id, id) do
    with {:ok, v} <- fetch_version(project_id, id),
         {:ok, s} <- source(v),
         do: {:ok, %{id: v.id, files: s.files, package_json: s.package_json}}
  end

  @doc """
  The `.d.ts` files of a version's pinned npm imports for the editor (`Ket.Scripts.Deps.types/2`, 08 §2.4):
  `%{id, files: %{"node_modules/<pkg>/..." => text}, packages, truncated}`.
  """
  def version_npm_types(project_id, id) do
    with {:ok, v} <- fetch_version(project_id, id),
         do: {:ok, Map.put(Deps.types(v.deps || %{}), :id, v.id)}
  end

  defp file_diff(p, nil, y), do: %{path: p, status: "added", patch: patch("", y)}
  defp file_diff(p, x, nil), do: %{path: p, status: "removed", patch: patch(x, "")}
  defp file_diff(p, x, y), do: %{path: p, status: "changed", patch: patch(x, y)}

  defp same_script(%{script_id: s}, %{script_id: s}), do: :ok

  defp same_script(_, _),
    do: {:error, Error.new(:invalid_input, "both versions must belong to the same script")}

  defp source(v) do
    case Bundles.source(v) do
      {:ok, s} ->
        {:ok, s}

      {:error, _} ->
        {:error, Error.new(:unavailable, "the sources of #{v.id} are not in storage")}
    end
  end

  defp hook_ids(v), do: Enum.map(v.manifest["hooks"] || [], & &1["id"])

  # 03 §6.4: the hooks of `v` whose results are cached, with their deps (they run with a read-only bridge)
  defp cached_hooks(v),
    do:
      for(
        %{"id" => id, "options" => %{"deps" => deps} = o} <- v.manifest["hooks"] || [],
        is_list(deps),
        do: %{hook: id, deps: deps, cache_ttl_ms: o["cacheTtlMs"]}
      )

  defp dep_changes(a, b) do
    for p <- Enum.sort(Enum.uniq(Map.keys(a || %{}) ++ Map.keys(b || %{}))),
        version(a, p) != version(b, p),
        do: %{package: p, from: version(a, p), to: version(b, p)}
  end

  defp version(lock, pkg) do
    case lock do
      %{^pkg => %{"version" => v}} -> v
      _ -> nil
    end
  end

  @context 3

  # Myers is O((N+M)·D): past this many lines in total the patch is only a note
  @max_diff_lines 5_000

  @doc false
  def patch(a, b) do
    {xs, ys} = {String.split(a, "\n"), String.split(b, "\n")}

    if length(xs) + length(ys) > @max_diff_lines,
      do: "(too large to diff: #{length(xs)} and #{length(ys)} lines)",
      else: hunks(List.myers_difference(xs, ys))
  end

  defp hunks(ops) do
    lines =
      Enum.flat_map(ops, fn
        {:eq, ls} -> Enum.map(ls, &{:eq, &1})
        {:del, ls} -> Enum.map(ls, &{:del, &1})
        {:ins, ls} -> Enum.map(ls, &{:ins, &1})
      end)

    changed = for {{k, _}, i} <- Enum.with_index(lines), k != :eq, do: i

    keep =
      MapSet.new(for i <- changed, j <- (i - @context)..(i + @context)//1, j >= 0, do: j)

    lines
    |> Enum.with_index()
    |> Enum.chunk_by(fn {_, i} -> i in keep end)
    |> Enum.filter(fn [{_, i} | _] -> i in keep end)
    |> Enum.map(fn hunk -> Enum.map(hunk, &elem(&1, 0)) end)
    |> Enum.map_join("\n...\n", fn hunk ->
      Enum.map_join(hunk, "\n", fn
        {:eq, l} -> " " <> l
        {:del, l} -> "-" <> l
        {:ins, l} -> "+" <> l
      end)
    end)
  end
end
