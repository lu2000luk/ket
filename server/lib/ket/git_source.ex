defmodule Ket.GitSource do
  @moduledoc """
  A project whose primary repository is on a forge (14 §7, R-32): GitHub, GitLab, Bitbucket, Gitea or Forgejo hold
  `scripts/`, Ket follows and writes through them.

    * `Ket.GitSource.Source`: the project's settings (`put/4`): mode `ket` or `forge`, the integration and repository,
      an optional path prefix, the branch map (`Ket.GitSource.BranchMap`), how to write and what a protected branch
      does. In `forge` mode `git_repos.forge_url` is set and `Ket.Git.Apply` refuses every write that did not come
      through here.
    * `Ket.GitSource.Follow`: forge → Ket, on the forge's push webhooks (`forge_events/3`, a listener of
      `Ket.Forges`), a poll and `git_source.sync`. A push to a mapped env branch deploys like a push to Ket.
    * `Ket.GitSource.Forward`: Ket → forge, before anything changes here: `git_commits.create`, `git_branches.*`,
      `scripts.deploy`. Stale heads and protected branches become a refusal or a pull request
      (`Ket.GitSource.PullRequest`).
    * `defer/4` and `write_back/2`: the commits of changes that cannot wait for a forge (a rollback, a canary's end, a
      deleted script): live at once, committed there right after (`config :ket, :forge_writer` of
      `Ket.Scripts.GitDeploy`).

    * `Ket.GitSource.PullRequests`: pull and merge requests beside their deploy requests: approvals on either side,
      merging, closing (14 §7.5). `Ket.GitSource.Checks` reports builds, `Ket.GitSource.Suite` test cases, approvals
      and deploys back to the forge as a check run or commit statuses.

  `Ket.GitSource.Migration` moves a project between the two modes with its whole history (14 §7.6).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Audit,
      Ket.Authz,
      Ket.Error,
      Ket.Forges,
      Ket.Git,
      Ket.ID,
      Ket.Integrations,
      Ket.Repo,
      Ket.Scripts,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Webhooks
    ],
    exports: [
      BranchMap,
      Checks,
      Follow,
      Forward,
      Jobs.Migrate,
      Jobs.Poll,
      Jobs.PullRequests,
      Jobs.Report,
      Jobs.Sync,
      Jobs.WriteBack,
      Migration,
      PullRequest,
      PullRequests,
      Push,
      Source,
      SourceRef,
      Write
    ]

  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Actor, Error, Forges, Git, Integrations, Repo, Tenancy}
  alias Ket.Git.{Client, Object, Remote, Remotes}
  alias Ket.Git.Store, as: GitStore
  alias Ket.GitSource.{BranchMap, Checks, Follow, Forward, PullRequest, PullRequests, Push}
  alias Ket.GitSource.Jobs.{Poll, Sync, WriteBack}
  alias Ket.GitSource.{Source, SourceRef, Write}
  alias Ket.Scripts.GitDeploy

  @fields ~w(path_prefix branch_map write_via protected branch_prefix poll_seconds write_timeout_s max_fetch_mib
             fetch_timeout_s alert_after write_log_days deploy_approval match_email checks delete_branches
             pr_poll_seconds test_timeout_s)a

  @doc "Queue `git_source` (its own: a deploy never waits behind an artifact import) and the every-minute poll."
  def jobs, do: [queues: [git_source: 3], crontab: [Poll.cron()]]

  # -- reads ---------------------------------------------------------------------------------------------------------

  @doc "The project's git source in any mode, or nil."
  @spec get(String.t()) :: Source.t() | nil
  def get(project_id), do: Repo.get_by(Source, project_id: project_id)

  @doc "The project's git source while the forge is primary, else nil."
  @spec active(String.t()) :: Source.t() | nil
  def active(project_id), do: Repo.get_by(Source, project_id: project_id, mode: :forge)

  @doc false
  # the git source of write `write_id`, or nil
  def source_of(write_id) do
    Repo.one(
      from s in Source, join: w in Write, on: w.source_id == s.id, where: w.id == ^write_id
    )
  end

  @doc "The branch map of `s` in force (`Ket.GitSource.BranchMap.entries/3`)."
  @spec branch_map(Source.t(), Git.Repository.t()) :: [map()]
  def branch_map(%Source{} = s, repo),
    do: BranchMap.entries(s.branch_map, s.default_branch, repo.default_branch)

  @doc "Sources whose `poll_seconds` have passed at `now` (0 polls never)."
  @spec due(DateTime.t()) :: [Source.t()]
  def due(now) do
    from(s in Source, where: s.mode == :forge and s.poll_seconds > 0)
    |> Repo.all()
    |> Enum.filter(
      &(is_nil(&1.last_sync_at) or DateTime.diff(now, &1.last_sync_at) >= &1.poll_seconds)
    )
  end

  @doc "Sources whose `pr_poll_seconds` have passed at `now` (0 polls never)."
  @spec due_pulls(DateTime.t()) :: [Source.t()]
  def due_pulls(now) do
    from(s in Source, where: s.mode == :forge and s.pr_poll_seconds > 0)
    |> Repo.all()
    |> Enum.filter(
      &(is_nil(&1.last_pulls_at) or DateTime.diff(now, &1.last_pulls_at) >= &1.pr_poll_seconds)
    )
  end

  @doc "What the forge's branches were last followed as, failed ones first, at most `limit`."
  @spec branches(Source.t(), pos_integer()) :: [SourceRef.t()]
  def branches(%Source{id: id}, limit) do
    Repo.all(
      from r in SourceRef,
        where: r.source_id == ^id and like(r.name, "refs/heads/%"),
        order_by: [asc: is_nil(r.error), asc: r.name],
        limit: ^limit
    )
  end

  @doc "The latest `limit` writes that are queued, on their way or failed, newest first."
  @spec open_writes(Source.t(), pos_integer()) :: [Write.t()]
  def open_writes(%Source{id: id}, limit) do
    Repo.all(
      from w in Write,
        where: w.source_id == ^id and w.status in [:queued, :pending, :failed],
        order_by: [desc: w.inserted_at, desc: w.id],
        limit: ^limit
    )
  end

  @doc "One page of the project's pull requests, newest first; `opts` `state`, `target_branch`, `deploy_request_id`, `limit`, `after`."
  def pull_requests(project_id, opts) do
    q = from p in PullRequest, where: p.project_id == ^project_id
    q = if s = opts[:state], do: where(q, [p], p.state == ^s), else: q
    q = if b = opts[:target_branch], do: where(q, [p], p.target_branch == ^b), else: q
    q = if d = opts[:deploy_request_id], do: of_request(q, d), else: q
    Repo.Page.query(q, [desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  # what is no id finds nothing
  defp of_request(q, d) do
    case Ecto.Type.cast(PullRequest.__schema__(:type, :deploy_request_id), d) do
      {:ok, d} when is_binary(d) -> where(q, [p], p.deploy_request_id == ^d)
      _ -> where(q, [p], false)
    end
  end

  @spec pull_request(String.t(), String.t()) :: {:ok, PullRequest.t()} | {:error, Error.t()}
  def pull_request(project_id, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(PullRequest.__schema__(:type, :id), id),
         %PullRequest{} = p <- Repo.get_by(PullRequest, id: id, project_id: project_id) do
      {:ok, p}
    else
      _ -> {:error, Error.new(:not_found, "pull request not found")}
    end
  end

  @doc "The page of commit `sha` (hex) on the forge, or nil."
  @spec commit_url(Source.t(), String.t() | nil, String.t()) :: String.t() | nil
  def commit_url(%Source{web_url: url}, sha, kind) when is_binary(url) and is_binary(sha) do
    path =
      case kind do
        "gitlab" -> "/-/commit/"
        "bitbucket" -> "/commits/"
        "bitbucket_dc" -> "/commits/"
        _ -> "/commit/"
      end

    String.replace_suffix(url, "/browse", "") <> path <> sha
  end

  def commit_url(_source, _sha, _kind), do: nil

  # -- settings ------------------------------------------------------------------------------------------------------

  @doc """
  Checks `attrs` for `put/4` with the forge: the integration and repository (looked up, its branches listed over git
  with the integration's credentials) and every setting. `{:ok, fields}`; network, so outside a transaction.
  """
  @spec prepare(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def prepare(target, attrs) do
    old = get(target.project_id)
    mode = mode(attrs[:mode], old)

    with {:ok, fields} <- settings(target, attrs) do
      fields = Map.put(fields, :mode, mode)

      # going back to Ket's own repository works without the forge, even when its integration is gone
      if mode == :ket and old != nil and attrs[:integration] == nil and attrs[:repository] == nil,
        do: {:ok, fields},
        else: pointed(target, attrs, fields, old)
    end
  end

  defp pointed(target, attrs, fields, old) do
    with {:ok, inst, mod} <- integration(target, attrs[:integration], old),
         {:ok, repository} <- repository(attrs[:repository], old),
         :ok <- transport(inst, fields[:write_via] || (old && old.write_via)) do
      fields = Map.merge(fields, %{integration_id: inst.id, repository: repository})
      if fields.mode == :forge, do: reach(target, inst, mod, fields, old), else: {:ok, fields}
    end
  end

  defp mode(nil, old), do: if(old, do: old.mode, else: :forge)
  defp mode(mode, _old), do: String.to_existing_atom(mode)

  defp settings(target, attrs) do
    fields = Map.take(attrs, @fields)
    slugs = for e <- Tenancy.list_environments(target.project_id), do: e.slug

    with {:ok, fields} <- prefix(fields),
         {:ok, fields} <- branch_prefix(fields),
         {:ok, map} <- BranchMap.validate(fields[:branch_map] || [], slugs) do
      fields = if fields[:branch_map], do: %{fields | branch_map: map}, else: fields

      {:ok,
       Map.new(fields, fn
         {k, v} when k in [:write_via, :protected, :deploy_approval, :match_email] ->
           {k, String.to_existing_atom(v)}

         kv ->
           kv
       end)}
    end
  end

  defp prefix(%{path_prefix: p} = fields) do
    segs = String.split(p, "/", trim: true)

    if Enum.any?(segs, &(&1 in [".", ".."])) or String.contains?(p, [<<0>>, "\\"]),
      do:
        {:error,
         Error.new(:invalid_input, "path_prefix is a folder of the repository, e.g. ket", %{
           reason: "path_prefix"
         })},
      else: {:ok, %{fields | path_prefix: Enum.join(segs, "/")}}
  end

  defp prefix(fields), do: {:ok, fields}

  defp branch_prefix(%{branch_prefix: p} = fields) do
    if Git.valid_ref_name?("refs/heads/" <> p <> "x") and byte_size(p) <= 40,
      do: {:ok, fields},
      else:
        {:error,
         Error.new(:invalid_input, "branch_prefix must start a branch name, e.g. ket/", %{
           reason: "branch_prefix"
         })}
  end

  defp branch_prefix(fields), do: {:ok, fields}

  defp integration(_target, nil, nil),
    do: {:error, Error.new(:invalid_input, "integration is required", %{reason: "integration"})}

  defp integration(target, ref, old),
    do: Forges.install(Map.take(target, [:org_id, :project_id]), ref || old.integration_id)

  defp repository(nil, nil),
    do: {:error, Error.new(:invalid_input, "repository is required", %{reason: "repository"})}

  defp repository(nil, old), do: {:ok, old.repository}

  defp repository(r, _old) do
    if r =~ ~r"\A[A-Za-z0-9._~-]+(/[A-Za-z0-9._~-]+)+\z",
      do: {:ok, r},
      else:
        {:error,
         Error.new(:invalid_input, "repository must look like owner/name", %{reason: "repository"})}
  end

  defp transport(%{kind: "bitbucket_dc"}, via) when via in [:api, "api"],
    do:
      {:error,
       Error.new(
         :invalid_input,
         "Bitbucket Data Center has no API for a commit of several files: use write_via push",
         %{reason: "write_via"}
       )}

  defp transport(_inst, _via), do: :ok

  defp reach(target, inst, mod, fields, old) do
    timeout = (fields[:write_timeout_s] || (old && old.write_timeout_s) || 60) * 1000

    with {:ok, %{clone_url: url} = remote} when is_binary(url) <-
           Forges.call(inst, fn -> mod.remote(inst, fields.repository) end),
         {:ok, auth} <- Forges.call(inst, fn -> mod.git_auth(inst) end),
         {:ok, refs} <- listed(url, auth, timeout, fields.repository),
         :ok <- free(target, fields, old) do
      {:ok,
       Map.merge(fields, %{
         clone_url: url,
         web_url: remote.web_url,
         default_branch: refs.default || remote.default_branch
       })}
    else
      {:ok, _} ->
        {:error,
         Error.new(:connector_error, "the forge gave no HTTPS clone URL for #{fields.repository}")}

      error ->
        error
    end
  end

  defp listed(url, auth, timeout, repository) do
    case Client.remote_refs(url, auth, timeout: timeout) do
      {:ok, refs} ->
        {:ok, refs}

      {:error, msg} ->
        {:error,
         Error.new(:connector_error, Follow.explain(%Source{repository: repository}, msg))}
    end
  end

  # two projects writing one tree of one repository would deploy each other's scripts
  defp free(target, fields, old) do
    prefix = Map.get(fields, :path_prefix, if(old, do: old.path_prefix, else: ""))
    where = String.trim_trailing("#{fields.repository}/#{prefix}", "/")

    q =
      from s in Source,
        where:
          s.integration_id == ^fields.integration_id and s.repository == ^fields.repository and
            s.path_prefix == ^prefix and s.mode == :forge and s.project_id != ^target.project_id

    if Repo.exists?(q),
      do:
        {:error,
         Error.new(
           :conflict,
           "another project already uses #{where} as its primary: give each project its own path_prefix or repository"
         )},
      else: :ok
  end

  @doc """
  Stores `fields` (`prepare/2`) as the project's git source, acting as `actor` from now on (its permissions count on
  every sync). In `forge` mode Ket's repository turns into a follower: linked remotes are switched off and the first
  sync is queued. `{:ok, source, changes}`.
  """
  @spec put(Actor.t(), map(), map()) :: {:ok, Source.t(), map()}
  def put(actor, target, fields) do
    old = get(target.project_id)
    repo = GitDeploy.repo(target.project_id)

    moved? =
      old != nil and
        Enum.any?([:integration_id, :repository, :path_prefix], &moved?(old, fields, &1))

    # another repository: what the old one's branches were says nothing about the new one's
    if moved?, do: Repo.delete_all(from r in SourceRef, where: r.source_id == ^old.id)

    fields =
      if moved?, do: Map.merge(fields, %{last_pulls_at: nil, pulls_error: nil}), else: fields

    {:ok, s} =
      (old || %Source{project_id: target.project_id})
      |> Ecto.Changeset.change(Map.merge(fields, %{created_by: actor.id, failures: 0}))
      |> Repo.insert_or_update()

    forge? = s.mode == :forge
    url = if forge?, do: s.web_url || s.clone_url
    {:ok, _} = GitStore.update_repo(repo, %{forge_url: url})

    if forge? do
      unlink(target.project_id, url)

      Repo.after_commit(fn ->
        enqueue(s.project_id, "updated")
        refresh_pulls(s.project_id, nil)
      end)
    end

    {:ok, s, changes(old, s)}
  end

  defp moved?(old, fields, key), do: Map.get(fields, key, Map.get(old, key)) != Map.get(old, key)

  defp changes(old, s) do
    for k <- [:mode, :integration_id, :repository | @fields],
        pair = [Map.get(old || %{}, k), Map.get(s, k)],
        hd(pair) != List.last(pair),
        into: %{},
        do: {k, pair}
  end

  # linked remotes write into the same branches: the forge does now
  defp unlink(project_id, url) do
    for %Remote{enabled: true} = r <-
          Repo.all(from r in Remote, where: r.project_id == ^project_id),
        do: {:ok, _} = Remotes.pause(r, "the project's primary repository is #{url}")
  end

  # -- triggers ------------------------------------------------------------------------------------------------------

  @doc false
  # `config :ket, :forge_listeners`: a webhook of integration `int_id` on `repository` (nil: the payload was too large)
  def forge_events(int_id, repository, events) do
    for s <- Repo.all(from s in Source, where: s.integration_id == ^int_id and s.mode == :forge),
        repository == nil or String.downcase(s.repository) == String.downcase(repository),
        e <- Enum.uniq(events),
        do: forge_event(s, e)

    :ok
  end

  defp forge_event(s, {:push, push}) do
    pushed(s, push)
    enqueue(s.project_id, "webhook")
  end

  defp forge_event(s, {:tags, _}), do: enqueue(s.project_id, "webhook")

  # what the payload would have said is unknown
  defp forge_event(s, :sync) do
    enqueue(s.project_id, "webhook")
    refresh_pulls(s.project_id, nil)
  end

  defp forge_event(s, {:pull_request, number}), do: refresh_pulls(s.project_id, number)
  defp forge_event(s, {:recheck, sha}), do: Checks.again(s, sha)
  defp forge_event(_s, _event), do: :ok

  defp pushed(s, %{branch: branch, sha: sha, user: %{id: id, login: login}})
       when is_binary(branch) and is_binary(sha) do
    row = %{
      source_id: s.id,
      branch: branch,
      sha: sha,
      pusher: %{"id" => id, "login" => login},
      at: DateTime.utc_now()
    }

    Repo.insert_all(Push, [row], on_conflict: :nothing)
  end

  defp pushed(_s, _push), do: :ok

  @doc "`active/1`, or the error to answer without one."
  @spec fetch_active(String.t()) :: {:ok, Source.t()} | {:error, Error.t()}
  def fetch_active(project_id) do
    case active(project_id) do
      nil ->
        {:error,
         Error.new(
           :conflict,
           "the project's primary repository is Ket's own: there is no forge to follow (git_source.update sets one)"
         )}

      s ->
        {:ok, s}
    end
  end

  @doc "Queues a sync of the project now."
  @spec sync_now(String.t()) :: {:ok, Source.t()} | {:error, Error.t()}
  def sync_now(project_id) do
    with {:ok, s} <- fetch_active(project_id) do
      enqueue(project_id, "manual")
      {:ok, s}
    end
  end

  # every node runs an Oban instance; only a bare test has none
  defp enqueue(project_id, trigger) do
    if Oban.whereis(Oban), do: {:ok, _} = Sync.enqueue(project_id, trigger)
    :ok
  end

  @doc "Queues a look at pull request `number` (nil: every open one) of a forge-primary project."
  @spec refresh_pulls(String.t(), pos_integer() | nil) :: :ok
  def refresh_pulls(project_id, number) do
    if Oban.whereis(Oban),
      do:
        {:ok, _} =
          Oban.insert(
            Ket.GitSource.Jobs.PullRequests.new(%{project_id: project_id, number: number})
          )

    :ok
  end

  @doc """
  After deploy request `d` of the project was approved or rejected in Ket: the forge hears of it, an approval also as a
  review (`Ket.GitSource.Checks`).
  """
  @spec decided(String.t(), Ket.Scripts.DeployRequest.t()) :: :ok
  def decided(project_id, %{source: :forge_pr} = d) do
    case PullRequests.of_request(d) do
      nil -> :ok
      row -> Checks.enqueue(project_id, %{pull: row.id, approve: d.approved_via == :ket})
    end
  end

  def decided(project_id, d), do: Checks.enqueue(project_id, %{env: d.env_id})

  @doc false
  # `config :ket, Ket.Scripts.GitDeploy, deploy_hooks:`: what `env` runs changed
  def deployed(env, _commit), do: Checks.enqueue(env.project_id, %{env: env.id})

  @doc false
  # an org event `type` of source `s`: the project, repository and `extra`
  def notify(%Source{} = s, type, actor, extra) do
    project = Tenancy.get_project(s.project_id)

    object =
      Map.merge(extra, %{
        project_id: s.project_id,
        integration_id: s.integration_id,
        repository: s.repository
      })

    Ket.Webhooks.enqueue_org(type, project.org_id, actor, object)
  end

  # -- writes --------------------------------------------------------------------------------------------------------

  @doc false
  # after every sync: drops finished writes older than the source's `write_log_days`
  def prune(%Source{id: id, write_log_days: days}) do
    before = DateTime.add(DateTime.utc_now(), -days, :day)

    Repo.delete_all(
      from w in Write,
        where:
          w.source_id == ^id and w.status in [:done, :pull_request, :failed] and
            w.updated_at < ^before
    )

    Repo.delete_all(from p in Push, where: p.source_id == ^id and p.at < ^before)
  end

  defdelegate write(actor, project, branch, opts, build), to: Forward
  defdelegate delete(actor, project, branch), to: Forward
  defdelegate land(actor, project, forward, opts), to: Forward
  defdelegate settle(forward), to: Forward

  @doc false
  # `config :ket, :forge_writer`: the live set of `env` changed and its env branch lacks `dirs`; in the caller's
  # transaction
  def defer(env, dirs, by, message) do
    case active(env.project_id) do
      nil ->
        :ok

      s ->
        name = "refs/heads/env/" <> env.slug

        w =
          Repo.insert!(%Write{
            source_id: s.id,
            name: name,
            local: name,
            status: :queued,
            actor_id: by,
            message: message,
            changes: %{
              "env" => env.id,
              "dirs" => Map.new(dirs, fn {slug, t} -> {slug, t && Object.hex(t)} end)
            }
          })

        if Oban.whereis(Oban), do: {:ok, _} = Oban.insert(WriteBack.new(%{write: w.id}))
        :ok
    end
  end

  @doc """
  Sends deferred write `id` (the job): its directories, as far as they are still what runs, committed onto the env
  branch as it is on the forge now. `last?` gives up on a failure that would be retried; a write the forge refused is
  given up at once. Either sends `git_source.write_failed`.
  """
  @spec write_back(String.t(), boolean()) :: :ok | {:error, String.t()} | {:cancel, String.t()}
  def write_back(id, last?) do
    with %Write{status: status, changes: %{"env" => env_id, "dirs" => dirs}} = w
         when status in [:queued, :pending] <- Repo.get(Write, id),
         %{} = env <- Tenancy.get_environment(env_id) do
      live = GitDeploy.live_dirs(env.id)

      dirs =
        dirs
        |> Map.new(fn {slug, hex} -> {slug, hex && Base.decode16!(hex, case: :lower)} end)
        |> Map.filter(fn {slug, tree} -> Map.get(live, slug) == tree end)

      env |> commit_back(w, dirs) |> written(w, last?)
    else
      _ -> :ok
    end
  end

  defp commit_back(env, w, dirs) do
    pid = env.project_id
    project = Tenancy.get_project(pid)
    build = &{:ok, GitDeploy.dirs_commit(pid, &1, dirs, w.actor_id, w.message)}
    opts = [message: w.message, check: false, row: w]

    case write(author(w.actor_id, project), project, "env/" <> env.slug, opts, build) do
      # Ket's repository is the primary again: the commit is made here
      {:ok, nil} ->
        head = GitStore.ref(GitDeploy.repo(pid), GitDeploy.env_ref(env.slug))
        {:ok, sha} = build.(head.sha)
        recorded(env, w, sha, fn -> finish(w) end)

      {:ok, %Forward{pull_request: nil} = f} ->
        recorded(env, w, f.sha, fn -> settle(f) end)

      {:ok, %Forward{}} ->
        :ok

      error ->
        error
    end
  end

  # whoever made the change, for the pull request's branch name; Ket itself checked and applied it already
  defp author("mem_" <> _ = id, project),
    do: %Actor{kind: :member, id: id, org_id: project.org_id}

  defp author(id, project), do: %Actor{kind: :system, id: id, org_id: project.org_id}

  defp recorded(env, w, sha, done) do
    {:ok, _} =
      Repo.transact_write(fn ->
        :ok = GitDeploy.record(w.actor_id, env.id, w.message, commit: sha, via: :remote)
        done.()
        {:ok, nil}
      end)

    :ok
  end

  defp finish(w), do: Repo.update!(Ecto.Changeset.change(w, status: :done, error: nil))

  defp written(:ok, _w, _last?), do: :ok

  defp written({:error, %Error{} = e}, w, last?) do
    refused? = e.details[:reason] in ["forge_rejected", "forge_protected", "unmapped_branch"]

    if refused? or last? do
      Repo.update_all(from(x in Write, where: x.id == ^w.id),
        set: [status: :failed, error: e.message, updated_at: DateTime.utc_now()]
      )

      s = Repo.get!(Source, w.source_id)

      notify(s, "git_source.write_failed", %Actor{kind: :system, id: "system"}, %{
        write_id: w.id,
        branch: String.replace_prefix(w.name, "refs/heads/", ""),
        message: w.message,
        error: e.message
      })

      {:cancel, e.message}
    else
      {:error, e.message}
    end
  end

  @doc "The kind of the source's integration, or nil when it is gone."
  @spec kind(Source.t()) :: String.t() | nil
  def kind(%Source{integration_id: id}) do
    case Repo.get(Integrations.Integration, id) do
      nil -> nil
      i -> i.kind
    end
  end
end
