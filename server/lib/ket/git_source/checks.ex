defmodule Ket.GitSource.Checks do
  @moduledoc """
  What Ket reports to the forge about commits (14 §7.5), with a link to its dashboard:

    * `ket/build`: every script directory of the commit builds, type-check findings included;
    * `ket/test`: the test cases of the directories it changes (`Ket.GitSource.Suite`);
    * `ket/approval` (a pull request into an environment's branch): whether its deploy request has the approval it needs,
      and why one on the forge does not count;
    * `ket/deploy/<env>` (the head of an environment's branch): deployed, waiting for approval, or rejected.

  With a GitHub App build and tests are one check run, `Ket`, with annotations; everything else is a commit status.
  Reports go out for open pull requests and for branches that moved, only what changed since the last one, from
  `Ket.GitSource.Jobs.Report`. A forge that refuses one is on the source as `checks_error` and stops nothing. `checks:
  false` turns them off.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Forges, GitSource, Repo, Tenancy}
  alias Ket.Git.{Object, Walk}
  alias Ket.Git.Store, as: GitStore
  alias Ket.GitSource.{Changes, Follow, PullRequest, PullRequests, Source, SourceRef, Suite}
  alias Ket.GitSource.Jobs.Report
  alias Ket.Scripts.{DeployRequest, DeployRequests, GitDeploy}

  @retry_s 10

  # -- asking for reports ----------------------------------------------------------------------------------------------

  @doc """
  Queues a report for a forge-primary project: `%{pull: id}` (`approve: true`: also as a review, `force: true`: even if
  nothing changed), `%{env: id}` or `%{ref: ...}`.
  """
  @spec enqueue(String.t(), map()) :: :ok
  def enqueue(project_id, args) do
    s = GitSource.active(project_id)

    if s != nil and (s.checks or args[:approve] == true), do: insert(project_id, args)
    :ok
  end

  defp insert(project_id, args) do
    Repo.after_commit(fn ->
      if Oban.whereis(Oban),
        do:
          {:ok, _} =
            args
            |> Map.put(:project_id, project_id)
            |> Report.new()
            |> Oban.insert()
    end)
  end

  @doc "Queues the report for branch `m` (as `Ket.GitSource.Follow` has it) that moved from commit `from`."
  @spec enqueue_ref(Source.t(), map(), Object.sha() | nil) :: :ok
  def enqueue_ref(s, m, from) do
    enqueue(s.project_id, %{
      ref: m.name,
      sha: Object.hex(m.sha),
      commit: Object.hex(m.commit),
      from: from && Object.hex(from)
    })
  end

  @doc "Someone asked the forge to run Ket's check of `sha` again."
  @spec again(Source.t(), String.t()) :: :ok
  def again(s, sha) do
    pull = open_pull(s, sha)
    ref = Repo.one(from r in SourceRef, where: r.source_id == ^s.id and r.sha == ^sha, limit: 1)

    cond do
      pull ->
        enqueue(s.project_id, %{pull: pull.id, force: true})

      ref != nil and ref.commit != nil ->
        enqueue(s.project_id, %{ref: ref.name, sha: sha, commit: ref.commit, from: nil})

      true ->
        :ok
    end
  end

  defp open_pull(s, sha),
    do:
      Repo.one(
        from p in PullRequest,
          where:
            p.project_id == ^s.project_id and p.integration_id == ^s.integration_id and
              p.repository == ^s.repository and p.head_sha == ^sha and p.state == :open and
              not is_nil(p.commit),
          limit: 1
      )

  # -- the reports -----------------------------------------------------------------------------------------------------

  @doc "Runs one queued report: `:ok`, `{:snooze, s}` while something of it still builds, `{:error, why}`."
  @spec report(map()) :: :ok | {:snooze, pos_integer()} | {:error, String.t()}
  def report(%{"project_id" => id} = args) do
    with %Source{} = s <- GitSource.active(id),
         {:ok, c} <- Follow.connect(s, "checks") do
      case send_report(c, args) do
        {:snooze, _} = later -> later
        res -> record(s, res)
      end
    else
      nil -> :ok
      {:error, %Error{message: why}} -> record(GitSource.active(id), {:error, why})
    end
  end

  defp record(nil, _res), do: :ok

  defp record(s, res) do
    error =
      with {:error, why} <- res, do: why |> String.replace_invalid() |> String.slice(0, 2000)

    error = if is_binary(error), do: error

    if error != s.checks_error,
      do: Repo.update_all(from(x in Source, where: x.id == ^s.id), set: [checks_error: error])

    res
  end

  defp send_report(c, %{"pull" => id} = args) do
    case Repo.get(PullRequest, id) do
      %PullRequest{state: :open, commit: commit} = row when commit != nil ->
        # once per head: the job may run again
        if args["approve"] && row.checks["reviewed_sha"] != row.head_sha, do: review(c, row)
        if c.source.checks, do: pull(c, row, args["force"] == true), else: :ok

      _ ->
        :ok
    end
  end

  defp send_report(c, %{"env" => id}) do
    with %{} = env <- Tenancy.get_environment(id),
         %SourceRef{commit: commit, sha: sha, error: nil} when commit != nil <- env_ref(c, env),
         {state, text, d} <- deployed(c, env, commit) do
      url = d_url(d) || commit_url(c, env, commit)
      status(c, sha, "ket/deploy/#{env.slug}", state, text, url)
    else
      _ -> :ok
    end
  end

  defp send_report(c, %{"ref" => ref, "sha" => sha} = args) do
    env = ref_env(c, ref)

    # a pull request's own report covers its head
    if env == nil and open_pull(c.source, sha) != nil,
      do: :ok,
      else: branch(c, env, args)
  end

  defp branch(c, env, %{"sha" => sha, "commit" => commit} = args) do
    url = commit_url(c, env, commit)

    with %{} = build <- build(c, commit, ancestor(c, args["from"], commit), false),
         {:ok, _} <- pending_tests(c, sha, build, url),
         {:ok, _} <- results(c, sha, build, test(c, env, build), [], url, %{}) |> done(),
         do: if(env, do: send_report(c, %{"env" => env.id}), else: :ok)
  end

  defp done({:ok, posted}), do: {:ok, posted}
  defp done({{:error, _} = e, _posted}), do: e

  defp env_ref(c, env),
    do:
      Repo.one(
        from r in SourceRef,
          where: r.source_id == ^c.source.id and r.local == ^("refs/heads/env/" <> env.slug),
          limit: 1
      )

  defp ref_env(c, name) do
    case Repo.get_by(SourceRef, source_id: c.source.id, name: name) do
      %{local: "refs/heads/env/" <> slug} ->
        Enum.find(Tenancy.list_environments(c.project.id), &(&1.slug == slug))

      _ ->
        nil
    end
  end

  # -- pull requests ---------------------------------------------------------------------------------------------------

  defp pull(c, row, force?) do
    before = if row.checks["sha"] == row.head_sha and not force?, do: row.checks, else: %{}
    d = row.deploy_request_id && Repo.get(DeployRequest, row.deploy_request_id)
    env = PullRequests.target_env(c, c.project, row)
    url = d_url(d) || commit_url(c, env, row.commit) || row.url
    posted = before["posted"] || %{}

    with {:ok, build, test} <- built_and_tested(c, row, env, before, url, force?) do
      notes = caps(d) ++ approval_notes(row)
      {sent, posted} = results(c, row.head_sha, build, test, notes, url, posted)

      {approval, posted} =
        case approval(env, d, row) do
          {state, text} -> post(c, row.head_sha, "ket/approval", state, text, url, posted)
          nil -> {:ok, posted}
        end

      keep(row, %{
        "sha" => row.head_sha,
        "build" => Map.delete(build, "dirs"),
        "test" => test,
        "posted" => posted
      })

      with :ok <- sent, do: approval
    end
  end

  defp built_and_tested(_c, _row, _env, %{"build" => b, "test" => t}, _url, _force?),
    do: {:ok, b, t}

  defp built_and_tested(c, row, env, _before, url, force?) do
    with %{} = build <- build(c, row.commit, row.base_commit, force?),
         {:ok, _} <- pending_tests(c, row.head_sha, build, url),
         do: {:ok, build, test(c, env, build)}
  end

  # the sync of the pull request writes the row at the same time, but never this column
  defp keep(row, fields) do
    now = Repo.one!(from p in PullRequest, where: p.id == ^row.id, select: p.checks)

    Repo.update_all(from(p in PullRequest, where: p.id == ^row.id),
      set: [checks: Map.merge(now || %{}, fields)]
    )
  end

  defp caps(%{cap_diff: diff}) when diff != %{},
    do:
      for(
        {slug, list} <- Enum.sort(diff),
        do: "New capabilities of #{slug}: #{Enum.join(list, ", ")}"
      )

  defp caps(_d), do: []

  defp approval_notes(row), do: for(a <- row.approvals, a["why"], do: discounted(a))

  defp discounted(a), do: "The review by #{a["user"]} does not count: #{a["why"]}."

  # `{state, text}` of ket/approval, nil when the target is no environment
  defp approval(nil, _d, _row), do: nil

  defp approval(_env, nil, row),
    do: if(row.error, do: {:failure, row.error}, else: {:success, "nothing to deploy"})

  defp approval(_env, _d, %{error: why}) when why != nil, do: {:failure, why}

  defp approval(_env, %{status: :rejected} = d, _row),
    do: {:failure, "rejected in Ket: #{d.reason}"}

  defp approval(_env, %{status: s}, _row) when s != :pending, do: {:success, "#{s}"}

  defp approval(_env, %{approved_by: by}, _row) when by != nil,
    do: {:success, "approved by #{member(by)}"}

  defp approval(env, d, row) do
    veto = Enum.find(row.approvals, &(&1["counts"] and &1["state"] != "approved"))
    void = Enum.find(row.approvals, &(not &1["counts"] and &1["state"] == "approved"))

    cond do
      not PullRequests.waits?(env, d) -> {:success, "#{env.slug} deploys without an approval"}
      veto -> {:failure, "#{veto["user"]} asked for changes"}
      void -> {:pending, "waits for an approval. " <> discounted(void)}
      d.cap_diff != %{} -> {:pending, "waits for an approval. #{hd(caps(d))}"}
      true -> {:pending, "waits for an approval by a member who may deploy to #{env.slug}"}
    end
  end

  defp member(id) do
    m = Tenancy.get_member(id)
    (m && m.name) || "a member"
  end

  # an approval in Ket as a review of the integration's own account, for branch rules that ask for one. The accounts it
  # shows up under are kept, so that the review does not count as somebody's own approval later
  defp review(c, row) do
    repo = c.source.repository

    with {:ok, p} <-
           call(c, fn -> c.mod.pull(c.inst, repo, row.number, known: [row.head_sha]) end),
         true <- (p.state == :open and p.sha == row.head_sha) || :ok,
         {:ok, before} <- call(c, fn -> c.mod.reviews(c.inst, repo, p) end),
         {:ok, _} <- call(c, fn -> c.mod.approve(c.inst, repo, p) end),
         {:ok, now} <- call(c, fn -> c.mod.reviews(c.inst, repo, p) end) do
      keep(row, %{
        "reviewed_sha" => p.sha,
        "reviewed_as" => for(r <- now -- before, do: r.user.id),
        "review_error" => nil
      })
    else
      :ok ->
        :ok

      # its own pull request, a plan without approvals: Ket's own approval stands
      {:error, %Error{message: why}} ->
        keep(row, %{"review_error" => String.slice(why, 0, 500)})
    end
  end

  # -- build and tests -------------------------------------------------------------------------------------------------

  # `%{"state", "text", "lines", "annotations", "dirs"}`; `dirs` (the changed ones) is not kept
  defp build(c, commit, from, force?) do
    {:ok, sha} = Object.from_hex(commit)
    from = with h when is_binary(h) <- from, {:ok, f} <- Object.from_hex(h), do: f
    list = fn -> GitDeploy.versions(c.project.id, sha, from) end
    dirs = list.()

    dirs =
      if (force? or Enum.any?(dirs, &(&1.version == nil))) and creator(c) != nil do
        GitDeploy.prebuild(creator(c), c.project, [sha])
        list.()
      else
        dirs
      end

    if Enum.any?(dirs, &(&1.version && &1.version.status == :building)),
      do: {:snooze, @retry_s},
      else: summary(c, dirs)
  end

  # only its own ancestor says what a branch's commits changed
  defp ancestor(_c, nil, _commit), do: nil

  defp ancestor(c, from, commit) do
    {:ok, old} = Object.from_hex(from)
    {:ok, new} = Object.from_hex(commit)
    if Walk.ancestor?(&GitStore.bodies(c.project.id, &1), old, new), do: from
  end

  defp creator(c) do
    case Follow.creator(c) do
      {:ok, actor} -> actor
      _ -> nil
    end
  end

  defp summary(c, dirs) do
    found = for d <- dirs, d.version, g <- problems(d.version), do: {d.slug, g}
    failed = for d <- dirs, d.version == nil or d.version.status == :failed, do: d.slug

    %{
      "state" => if(failed == [], do: "success", else: "failure"),
      "text" => built_text(dirs, failed, found),
      "lines" =>
        for({slug, g} <- Enum.take(found, 50), do: "#{slug}: #{where(g)}#{g["message"]}"),
      "annotations" =>
        for({slug, %{"file" => _} = g} <- Enum.take(found, 50), do: annotation(c, slug, g)),
      "dirs" => Enum.filter(dirs, & &1.changed)
    }
  end

  defp problems(v),
    do: Enum.filter(v.diagnostics || [], &(&1["severity"] in ["error", "warning"]))

  defp built_text([], _failed, _found), do: "no scripts"

  defp built_text(_dirs, [_ | _] = failed, found),
    do: "#{first_problem(hd(failed), found)}#{more(failed)}"

  defp built_text(dirs, [], []), do: "#{count(dirs, "script")} built"

  defp built_text(dirs, [], found),
    do: "#{count(dirs, "script")} built, #{count(found, "warning")}"

  defp annotation(c, slug, g),
    do: %{
      "path" => path(c, slug, g["file"]),
      "line" => max(g["line"] || 1, 1),
      "level" => if(g["severity"] == "error", do: "failure", else: "warning"),
      "message" => g["message"]
    }

  defp first_problem(slug, found) do
    case Enum.find(found, fn {s, g} -> s == slug and g["severity"] == "error" end) do
      {_, g} -> "#{slug}: #{where(g)}#{g["message"]}"
      nil -> "#{slug} did not build"
    end
  end

  defp more([_]), do: ""
  defp more(list), do: " (and #{length(list) - 1} more)"

  defp count(list, what), do: "#{length(list)} #{what}#{if length(list) != 1, do: "s"}"

  defp where(%{"file" => f, "line" => l}), do: "#{f}:#{l}: "
  defp where(_), do: ""

  defp path(c, slug, file),
    do: Enum.join(Enum.reject([c.source.path_prefix, "scripts", slug, file], &(&1 == "")), "/")

  defp test(c, env, %{"dirs" => dirs}) do
    suites = Suite.cases(c.project.id, dirs)
    r = Suite.run(c.project, env, suites, c.source.test_timeout_s * 1000)
    total = r.passed + length(r.failed)
    lines = for f <- r.failed, do: "#{f.slug}: #{f.name}: #{f.why}"

    skipped =
      for slug <- r.skipped, do: "#{slug}: skipped, only TypeScript scripts run test cases"

    text =
      cond do
        r.failed != [] -> "#{length(r.failed)} of #{total} failed: #{hd(lines)}"
        total == 0 -> "no test cases (#{Suite.file_name()}) in what changed"
        true -> "#{total} passed"
      end

    %{
      "state" => if(r.failed == [], do: "success", else: "failure"),
      "text" => text,
      "lines" => Enum.take(lines ++ skipped, 50)
    }
  end

  # -- where a commit runs ---------------------------------------------------------------------------------------------

  # `{state, text, request or nil}` for the head `commit` of `env`'s branch; nil when there is nothing to say
  defp deployed(c, env, commit) do
    {:ok, sha} = Object.from_hex(commit)

    case last_request(env) do
      %{commit_sha: ^sha, status: :pending} = d ->
        {:pending, "waits for approval: #{d.reason}", d}

      %{commit_sha: ^sha, status: s} = d when s in [:rejected, :failed] ->
        {:failure, "#{s}: #{d.reason}", d}

      _ ->
        runs = GitStore.ref(GitDeploy.repo(c.project.id), GitDeploy.deployed_ref(env.slug))

        if runs != nil and same_tree?(c.project.id, runs.sha, sha),
          do: {:success, "deployed to #{env.slug}", nil}
    end
  end

  defp last_request(env) do
    Repo.one(
      from d in DeployRequest,
        where: d.env_id == ^env.id and d.branch == ^("env/" <> env.slug),
        order_by: [desc: d.inserted_at, desc: d.id],
        limit: 1
    )
  end

  defp same_tree?(_pid, sha, sha), do: true

  defp same_tree?(pid, a, b),
    do: Changes.tree(pid, a) == Changes.tree(pid, b)

  # -- links -----------------------------------------------------------------------------------------------------------

  defp d_url(nil), do: nil
  defp d_url(d), do: d |> DeployRequests.url() |> absolute()

  # forges take only http(s) links, and Bitbucket insists on one
  defp absolute(url), do: if(String.starts_with?(url, "http"), do: url)

  defp commit_url(c, env, commit) do
    base = Keyword.get(Application.get_env(:ket, :boot, []), :public_url) || ""
    env = env || List.first(Tenancy.list_environments(c.project.id))
    org = Tenancy.get_org(c.project.org_id)

    (env &&
       absolute("#{base}/#{org.slug}/#{c.project.slug}/#{env.slug}/git?view=commit&sha=#{commit}")) ||
      c.source.web_url || c.source.clone_url
  end

  # -- sending ---------------------------------------------------------------------------------------------------------

  # test cases can take a while, and a rule that waits for ket/test should see that they run
  defp pending_tests(c, sha, build, url) do
    if app?(c) or Suite.cases(c.project.id, build["dirs"]) == [],
      do: {:ok, nil},
      else:
        with(
          :ok <- status(c, sha, "ket/test", :pending, "running the test cases", url),
          do: {:ok, nil}
        )
  end

  defp app?(c), do: c.inst.kind == "github" and c.inst.config["auth"] != "token"

  # `{:ok | {:error, why}, posted}`, `posted` what the forge has now
  defp results(c, sha, build, test, notes, url, posted) do
    if app?(c) do
      check_run(c, sha, build, test, notes, url, posted)
    else
      {b, posted} = post(c, sha, "ket/build", atom(build), build["text"], url, posted)
      {t, posted} = post(c, sha, "ket/test", atom(test), test["text"], url, posted)
      {with(:ok <- b, do: t), posted}
    end
  end

  defp atom(%{"state" => "success"}), do: :success
  defp atom(_), do: :failure

  defp check_run(c, sha, build, test, notes, url, posted) do
    ok? = build["state"] == "success" and test["state"] == "success"

    summary =
      Enum.join(
        ["**Build:** #{build["text"]}" | bullets(build["lines"])] ++
          ["", "**Tests:** #{test["text"]}" | bullets(test["lines"])] ++ ["" | notes],
        "\n"
      )

    run = %{
      name: "Ket",
      sha: sha,
      conclusion: if(ok?, do: "success", else: "failure"),
      url: url,
      title:
        if(build["state"] == "success",
          do: "#{build["text"]}, #{test["text"]}",
          else: build["text"]
        ),
      summary: summary,
      annotations:
        for(
          a <- build["annotations"],
          do: %{path: a["path"], line: a["line"], level: a["level"], message: a["message"]}
        )
    }

    seen = "#{run.conclusion}|#{:erlang.phash2(summary)}"

    if posted["Ket"] == seen, do: {:ok, posted}, else: send_run(c, run, seen, posted)
  end

  defp send_run(c, run, seen, posted) do
    case call(c, fn -> c.mod.check_run(c.inst, c.source.repository, run) end) do
      {:ok, _} -> {:ok, Map.put(posted, "Ket", seen)}
      {:error, %Error{message: why}} -> {{:error, refused(c, "the check run", why)}, posted}
    end
  end

  defp bullets(lines), do: for(l <- lines, do: "- " <> String.replace(l, "\n", " "))

  defp post(c, sha, context, state, text, url, posted) do
    seen = "#{state}|#{text}"

    if posted[context] == seen do
      {:ok, posted}
    else
      case status(c, sha, context, state, text, url) do
        :ok -> {:ok, Map.put(posted, context, seen)}
        error -> {error, posted}
      end
    end
  end

  defp status(c, sha, context, state, text, url) do
    s = %{context: context, state: state, description: one_line(text), url: url}

    case call(c, fn -> c.mod.post_status(c.inst, c.source.repository, sha, s) end) do
      {:ok, _} -> :ok
      {:error, %Error{message: why}} -> {:error, refused(c, context, why)}
    end
  end

  defp one_line(text), do: String.replace(text, ~r/\s+/, " ")

  defp refused(c, what, why),
    do:
      "#{c.source.repository} did not take #{what}: #{why}. Give the integration's credentials write access to commit " <>
        "statuses (GitHub App: checks and commit statuses), or turn the reports off (checks: false)"

  defp call(c, fun), do: Forges.call(c.inst, fun)
end
