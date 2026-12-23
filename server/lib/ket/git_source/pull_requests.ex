defmodule Ket.GitSource.PullRequests do
  @moduledoc """
  The life of a project's pull and merge requests (14 §7.5): `sync/3` reads them from the forge, `reconcile/1` settles
  the deploy requests of merged ones, `merge/4` and `close/3` act on them there.

  1. `sync/3` runs on the forge's webhooks, every `pr_poll_seconds` (so a missed webhook only costs time) and after
     something Ket did. It lists the open ones and reads again those Ket still had as open.
  2. One against a mapped branch is kept as a `Ket.GitSource.PullRequest`. Its head is fetched and built, unless it
     comes from a fork: that is code of somebody who may not write to the repository, so Ket shows it and nothing more.
  3. Against an environment's branch it gets a deploy request (source `forge_pr`, branch `pull/<number>`): the script
     directories it changes, against what is live. Another head or another change is another request, so an approval
     never covers what the approver did not see.
  4. An approval on the forge counts when it is of the current head, its account is a Ket member
     (`Ket.Forges.Identities`), that member neither wrote nor pushed any of the change, holds `scripts:deploy` there (`scripts:grant` too
     for new capabilities), and `deploy_approval` lets the forge approve. Why one does not count is kept beside it. A
     counting reviewer who asks for changes takes the forge's approval back.
  5. Merged: the merge reaches the env branch like any push (`Ket.GitSource.Follow`), which waits as its own request in
     a protected environment. If that one holds nothing but what the approved requests showed, it is applied with their
     approver; otherwise it goes on waiting. Closed without merging: the request is rejected.

  Everything runs under the project's sync lock (`Ket.GitSource.Follow.locked/3`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Authz, Error, Forges, Git, GitSource, Repo, Tenancy}
  alias Ket.Forges.Identities
  alias Ket.Git.{Client, Mirror, Object}
  alias Ket.Git.Store, as: GitStore
  alias Ket.GitSource.{BranchMap, Checks, Follow, Forward, PullRequest, Push, Source, SourceRef}
  alias Ket.Scripts.{DeployRequest, DeployRequests, GitDeploy}

  @system %Actor{kind: :system, id: "system"}
  @lock_retries 5
  @partial "it has more commits than Ket reads, so Ket cannot tell who wrote it: split it into smaller pull requests, " <>
             "or merge it on the forge and approve the deploy request of the environment's branch"

  # -- sync ----------------------------------------------------------------------------------------------------------

  @doc """
  Reads pull request `number` (nil: all open ones) of the project from its forge. `{:ok, %{status, error}}`, `status`
  `ok`, `error` (on the source as `pulls_error`), `busy` (another sync holds the project) or `off`.
  """
  @spec sync(String.t(), pos_integer() | nil, String.t()) :: {:ok, map()}
  def sync(project_id, number, trigger) do
    retries = if trigger in ["merge", "close"], do: @lock_retries, else: 0

    case Follow.locked(project_id, retries, fn ->
           run(GitSource.active(project_id), number, trigger)
         end) do
      :aborted -> {:ok, %{status: "busy", error: nil}}
      res -> {:ok, res}
    end
  end

  defp run(nil, _number, _trigger), do: %{status: "off", error: nil}

  defp run(s, number, trigger) do
    error =
      with {:ok, c} <- Follow.connect(s, trigger),
           {:ok, actor} <- Follow.creator(c),
           repo = GitDeploy.repo(s.project_id),
           c = Map.merge(c, %{actor: actor, repo: repo, map: GitSource.branch_map(s, repo)}),
           {:ok, pulls} <- pulls(c, number) do
        first_error(for p <- pulls, do: {p.number, track(c, p)})
      else
        {:error, %Error{message: msg}} -> msg
      end

    if waiting(s) != [], do: Follow.sync(s.project_id, trigger)
    finish(s, number, error)
    %{status: if(error, do: "error", else: "ok"), error: error}
  end

  defp first_error(results) do
    Enum.find_value(results, fn
      {n, {:error, %Error{message: msg}}} -> "pull request #{n}: #{msg}"
      _ -> nil
    end)
  end

  defp finish(s, number, error) do
    error = error && error |> String.replace_invalid() |> String.slice(0, 2000)
    set = [pulls_error: error]
    set = if number, do: set, else: [last_pulls_at: DateTime.utc_now()] ++ set
    Repo.update_all(from(x in Source, where: x.id == ^s.id), set: set)
  end

  defp call(c, fun), do: Forges.call(c.inst, fun)

  defp pulls(c, nil) do
    open = Repo.all(from p in rows(c.source), where: p.state == :open)
    opts = [known: for(p <- open, p.head_sha, do: p.head_sha)]

    with {:ok, listed} <- call(c, fn -> c.mod.pulls(c.inst, c.source.repository, opts) end) do
      numbers = MapSet.new(listed, & &1.number)
      gone = Enum.reject(open, &MapSet.member?(numbers, &1.number))

      Enum.reduce_while(gone, {:ok, listed}, &also(c, &1, &2))
    end
  end

  defp pulls(c, number), do: with({:ok, p} <- pull(c, number), do: {:ok, [p]})

  defp also(c, row, {:ok, acc}) do
    case pull(c, row.number) do
      {:ok, p} -> {:cont, {:ok, [p | acc]}}
      error -> {:halt, error}
    end
  end

  defp pull(c, number) do
    row = Repo.one(from p in rows(c.source), where: p.number == ^number)
    opts = [known: List.wrap(row && row.head_sha)]

    case call(c, fn -> c.mod.pull(c.inst, c.source.repository, number, opts) end) do
      {:ok, p} -> {:ok, p}
      {:error, %Error{message: "HTTP 404" <> _}} when row != nil -> {:ok, vanished(row)}
      error -> error
    end
  end

  # deleted on the forge: nothing of it can be merged any more
  defp vanished(row),
    do: %{
      number: row.number,
      url: row.url,
      title: row.title,
      state: :closed,
      draft: row.draft,
      fork: row.fork,
      source: row.source_branch,
      target: row.target_branch,
      sha: row.head_sha,
      author: nil,
      merge_sha: nil,
      merged_by: nil,
      merge_base: nil,
      version: nil
    }

  # the pull requests of the source's repository
  defp rows(s),
    do:
      from(p in PullRequest,
        where:
          p.project_id == ^s.project_id and p.integration_id == ^s.integration_id and
            p.repository == ^s.repository
      )

  # -- one pull request ------------------------------------------------------------------------------------------------

  defp track(c, p) do
    row = Repo.one(from x in rows(c.source), where: x.number == ^p.number)
    local = BranchMap.local(c.map, p.target)

    cond do
      # nothing of Ket's: the branch is not mapped, or it was over before Ket saw it
      row == nil and (local == nil or p.state != :open) -> :ok
      row != nil and row.state != :open and p.state == row.state -> :ok
      true -> follow(c, row || new(c), p, local)
    end
  end

  defp new(c),
    do: %PullRequest{
      project_id: c.project.id,
      integration_id: c.source.integration_id,
      repository: c.source.repository,
      state: :open
    }

  defp follow(c, row, p, local) do
    env = local && env(c, elem(local, 0))

    options =
      if local, do: Follow.options(c, %{entry: elem(local, 2), sha: <<0::160>>}), else: %{}

    with {:ok, reviews} <- reviews(c, p),
         {:ok, head} <- head(c, row, p),
         members = members(c, p, reviews),
         {:ok, authors} <- authors(c, row, p, head, members) do
      x = %{
        env: env,
        reviews: reviews,
        members: members,
        authors: authors.members,
        accounts: authors.accounts,
        partial: authors.partial,
        head: head,
        proposal: proposal(c, env, p, head, options)
      }

      {:ok, {row, saved}} = Repo.transact_write(fn -> {:ok, {row, save(c, row, p, x)}} end)
      after_save(c, row, saved)
      :ok
    end
  end

  defp env(c, "env/" <> slug),
    do: Enum.find(Tenancy.list_environments(c.project.id), &(&1.slug == slug))

  defp env(_c, _local), do: nil

  # a merge can bring the approval Ket has not seen yet
  defp reviews(_c, %{state: :closed}), do: {:ok, []}
  defp reviews(c, p), do: call(c, fn -> c.mod.reviews(c.inst, c.source.repository, p) end)

  # Ket's commits of the head and of where it left the target branch, built: `{:ok, nil}` when there is nothing to build
  defp head(_c, %{commit: commit} = row, %{sha: sha, target: target} = p)
       when commit != nil and row.head_sha == sha and row.target_branch == target and
              row.base_commit != nil and not p.fork,
       do: {:ok, %{commit: commit, base: row.base_commit, forge_base: nil}}

  defp head(c, _row, %{state: :open, fork: false} = p) do
    with {:ok, left} <- call(c, fn -> c.mod.merge_base(c.inst, c.source.repository, p) end),
         {:ok, [commit, base]} <- bring(c, [p.sha, left]) do
      GitDeploy.prebuild(c.actor, c.project, [bin(commit)])
      {:ok, %{commit: commit, base: base, forge_base: left}}
    end
  end

  defp head(_c, _row, _p), do: {:ok, nil}

  defp bin(hex), do: Base.decode16!(hex, case: :lower)

  # forge commits (hex) as Ket's: themselves, or with a path prefix a commit of the folder
  defp bring(%{source: %{path_prefix: ""}} = c, shas) do
    tips = for sha <- shas, do: {"refs/heads/" <> sha, bin(sha)}
    haves = for r <- GitStore.refs(c.repo), String.starts_with?(r.name, "refs/heads/"), do: r.sha

    case Follow.pull(c, tips, haves) do
      {:ok, []} -> {:ok, shas}
      {:ok, _} -> {:error, Error.new(:connector_error, "the forge sent an incomplete history")}
      {:error, msg} -> {:error, fetch_error(c, msg)}
    end
  end

  defp bring(c, shas) do
    s = c.source
    opts = %{prefix: s.path_prefix, parent: nil, url: s.web_url || s.clone_url}
    limits = [timeout: s.fetch_timeout_s * 1000]

    with {:ok, objects} <- Client.fetch(s.clone_url, c.auth, Enum.map(shas, &bin/1), limits),
         {:ok, commits} <- import_all(c, objects, shas, opts) do
      {:ok, Enum.map(commits, &Object.hex/1)}
    else
      {:error, msg} -> {:error, fetch_error(c, msg)}
    end
  end

  defp import_all(c, objects, shas, opts) do
    Enum.reduce_while(shas, {:ok, []}, fn sha, {:ok, acc} ->
      case Mirror.import(c.project.id, objects, bin(sha), opts) do
        {:ok, commit} -> {:cont, {:ok, acc ++ [commit]}}
        {:error, msg} -> {:halt, {:error, msg}}
      end
    end)
  end

  defp fetch_error(c, msg),
    do: Error.new(:connector_error, Follow.explain(c.source, msg, :fetch_timeout_s))

  defp members(c, p, reviews) do
    users = [p.author, p.merged_by | Enum.map(reviews, & &1.user)]
    Identities.resolve(c.project.org_id, c.inst, c.mod, users, c.source.match_email)
  end

  # whose change it is: whoever made it in Ket or opened it, and whoever committed or pushed to it (somebody who pushed
  # to another's pull request must not approve it either), by account where the forge names one and by commit email
  defp authors(c, row, p, head, members) do
    # Ket opens, pushes and commits with the integration's account, whoever that is
    opener = if row.opened_by_ket, do: row.created_by, else: p.author && members[p.author.id]
    bot = row.opened_by_ket && p.author && p.author.id

    with {:ok, w} <- written(c, row, p, head) do
      users =
        for u <- w.authors ++ Enum.reject(w.committers ++ pushers(c, p, w.shas), &(&1.id == bot)),
            u.id not in w.known,
            uniq: true,
            do: u

      # the known ones were looked up with their head: only a link made since can say more
      known = resolve(c, Enum.map(w.known, &%{id: &1}), :off)
      found = Map.merge(known, resolve(c, users, c.source.match_email))

      {:ok,
       %{
         members: Enum.uniq(List.wrap(opener) ++ w.members ++ Map.values(found)),
         accounts: Enum.uniq(w.known ++ Enum.map(users, & &1.id)),
         partial: w.partial
       }}
    end
  end

  defp resolve(c, users, mode),
    do: Identities.resolve(c.project.org_id, c.inst, c.mod, users, mode)

  # without a new head: as when Ket first saw this one, but its push may be reported only now
  defp written(_c, row, p, head) when head == nil or head.forge_base == nil,
    do:
      {:ok,
       %{
         members: row.authors,
         known: row.author_accounts,
         authors: [],
         committers: [],
         shas: [p.sha],
         partial: row.authors_partial
       }}

  defp written(c, row, p, head) do
    with {:ok, {commits, partial?}} <- commits(c, head.forge_base, p.sha) do
      # the committer of what Ket committed through the forge's API is the integration's account
      keys = if row.opened_by_ket, do: [:author_email], else: [:author_email, :committer_email]
      emails = for m <- commits, k <- keys, e = m[k], uniq: true, do: e

      {:ok,
       %{
         members: for(e <- emails, m = Tenancy.member_by_email(e), uniq: true, do: m.id),
         known: [],
         authors: for(%{author: %{} = u} <- commits, do: u),
         committers: for(%{committer: %{} = u} <- commits, do: u),
         shas: [p.sha | Enum.map(commits, & &1.sha)],
         partial: partial?
       }}
    end
  end

  defp commits(c, base, head) do
    call(c, fn ->
      with {:ok, list, truncated?} <- c.mod.compare(c.inst, c.source.repository, base, head),
           do: {:ok, {list, truncated?}}
    end)
  end

  defp pushers(c, p, shas) do
    pushes =
      Repo.all(
        from x in Push,
          where: x.source_id == ^c.source.id and x.branch == ^p.source and x.sha in ^shas,
          select: x.pusher
      )

    for %{"id" => id, "login" => login} <- pushes, do: %{id: id, login: login}
  end

  defp proposal(_c, nil, _p, _head, _options), do: :nothing
  defp proposal(_c, _env, %{state: state}, _head, _options) when state != :open, do: :nothing
  defp proposal(_c, _env, _p, nil, _options), do: :nothing

  defp proposal(c, env, _p, head, options),
    do: GitDeploy.proposal(c.actor, c.project, env, bin(head.base), bin(head.commit), options)

  # -- what is kept ----------------------------------------------------------------------------------------------------

  defp save(c, row, p, x) do
    d = request(c, row, p, x)
    ours = ours(row, p)
    approvals = for r <- x.reviews, r.user.id not in ours, do: judge(c, p, x, d, r)
    d = approve(c, d, approvals)

    fields = %{
      number: p.number,
      url: p.url,
      title: p.title && String.slice(p.title, 0, 500),
      source_branch: p.source,
      target_branch: p.target,
      head_sha: p.sha,
      state: p.state,
      draft: p.draft,
      fork: p.fork,
      author: account(p.author) || row.author,
      authors: x.authors,
      author_accounts: x.accounts,
      authors_partial: x.partial,
      approvals: if(p.state == :closed, do: row.approvals, else: approvals),
      merge_sha: p.merge_sha || row.merge_sha,
      merged_by: merged_by(row, p),
      deploy_request_id: d && d.id,
      error: error(p, x.proposal),
      synced_at: DateTime.utc_now()
    }

    {:ok, saved} =
      row |> Ecto.Changeset.change(Map.merge(fields, commits(x.head))) |> Repo.insert_or_update()

    saved
  end

  defp commits(nil), do: %{}
  defp commits(head), do: %{commit: head.commit, base_commit: head.base}

  # the accounts of the review Ket posted for an approval in Ket: nobody's own
  defp ours(%{checks: %{"reviewed_sha" => sha, "reviewed_as" => ids}}, %{sha: sha}), do: ids
  defp ours(_row, _p), do: []

  defp account(nil), do: nil
  defp account(u), do: %{"id" => u.id, "login" => u.login}

  # merged from Ket: the forge only knows the credentials' own account
  defp merged_by(%{merged_by: %{"member" => _} = by}, _p), do: by
  defp merged_by(row, p), do: account(p.merged_by) || row.merged_by

  defp error(%{fork: true, state: :open}, _proposal),
    do: "it comes from a fork: Ket does not build or deploy code from outside the repository"

  defp error(_p, {:ng, why}), do: String.slice(why, 0, 2000)
  defp error(_p, _proposal), do: nil

  # the environment's deploy request for the pull request, after `p`: nil without one
  defp request(c, row, p, x) do
    d = row.deploy_request_id && Repo.get(DeployRequest, row.deploy_request_id)

    case p.state do
      :closed -> settle(d, :rejected, "pull request #{p.number} was closed without merging")
      :merged -> merged_request(row, p, d)
      :open -> open_request(c, row, p, x, d)
    end
  end

  defp merged_request(%{head_sha: sha}, %{sha: sha}, d), do: d

  defp merged_request(_row, p, d),
    do: settle(d, :superseded, "commits came in after Ket last saw pull request #{p.number}")

  defp open_request(_c, _row, _p, %{proposal: {:ng, why}}, d), do: settle(d, :superseded, why)

  defp open_request(_c, _row, p, %{proposal: :nothing}, d) do
    settle(d, :superseded, "pull request #{p.number} deploys nothing any more")
    nil
  end

  defp open_request(c, row, p, x, d), do: if(same?(d, x), do: d, else: create(c, row, p, x))

  defp settle(%{status: :pending} = d, status, why) do
    {:ok, d} = DeployRequests.decide(d, status, @system, String.slice(why, 0, 1000))
    d
  end

  defp settle(d, _status, _why), do: d

  # a request somebody rejected in Ket stays rejected until the pull request changes
  defp same?(nil, _x), do: false

  defp same?(d, x) do
    {:ok, changes, cap_diff} = x.proposal
    shown = fn list -> Enum.sort(Enum.map(list, &Map.delete(&1, "base"))) end
    rejected? = d.status == :rejected and String.starts_with?(d.decided_by || "", "mem_")

    (d.status == :pending or rejected?) and d.env_id == x.env.id and
      Object.hex(d.commit_sha) == x.head.commit and shown.(d.changes) == shown.(changes) and
      d.cap_diff == cap_diff
  end

  defp create(c, row, p, x) do
    {:ok, changes, cap_diff} = x.proposal
    by = if row.opened_by_ket, do: row.created_by, else: List.first(x.authors)

    actor =
      if by,
        do: %Actor{kind: :member, id: by, org_id: c.project.org_id},
        else: %Actor{kind: :system, id: "forge:#{(p.author && p.author.login) || "unknown"}"}

    {:ok, d} =
      DeployRequests.create(actor, x.env, c.repo, %{
        branch: "pull/#{p.number}",
        commit_sha: bin(x.head.commit),
        changes: changes,
        cap_diff: cap_diff,
        source: :forge_pr,
        message: String.slice("##{p.number} #{p.title}", 0, 500),
        reason: "pull request #{p.number} is not merged into #{p.target} yet"
      })

    # the one of another environment, when the pull request got another target branch
    old = row.deploy_request_id && Repo.get(DeployRequest, row.deploy_request_id)
    settle(old, :superseded, "superseded by #{d.id}")
    d
  end

  # -- approvals -------------------------------------------------------------------------------------------------------

  defp judge(c, p, x, d, r) do
    member = x.members[r.user.id]
    why = why_not(c, p, x, d, r, member)

    %{
      "user" => r.user.login,
      "user_id" => r.user.id,
      "member_id" => member,
      "state" => to_string(r.state),
      "sha" => r.sha,
      "at" => r.at && DateTime.to_iso8601(r.at),
      "counts" => why == nil,
      "why" => why
    }
  end

  defp why_not(_c, p, %{env: nil}, _d, _r, _member), do: "#{p.target} is no environment's branch"
  defp why_not(_c, _p, _x, nil, _r, _member), do: "there is nothing to deploy"
  defp why_not(c, p, x, d, r, member), do: outdated(p, r) || barred(c, x, d, r, member)

  defp outdated(_p, %{state: :approved, sha: nil}),
    do: "the forge does not say that it is for the latest commit"

  defp outdated(p, %{state: :approved, sha: sha}) when sha != p.sha,
    do: "it is for an older commit"

  defp outdated(_p, _r), do: nil

  defp barred(_c, _x, _d, _r, nil), do: "no Ket member"

  defp barred(c, x, d, r, member) do
    cond do
      r.state == :approved and (member in x.authors or r.user.id in x.accounts) ->
        "they wrote or pushed part of the change"

      r.state == :approved and x.partial ->
        @partial

      why = lacks(c.project, x.env, d, member) ->
        why

      c.source.deploy_approval == :ket ->
        "only approvals in Ket count (deploy_approval)"

      true ->
        nil
    end
  end

  # what `member` misses to approve `d`, or nil
  defp lacks(project, env, d, member) do
    actor = %Actor{kind: :member, id: member, org_id: project.org_id}
    res = Git.resource(project, env.id)

    cond do
      not Authz.can?(actor, "scripts:deploy", res) ->
        "they lack scripts:deploy on #{env.slug}"

      d.cap_diff != %{} and not Authz.can?(actor, "scripts:grant", res) ->
        "it adds capabilities and they lack scripts:grant"

      true ->
        nil
    end
  end

  # the forge's word on `d`; an approval given in Ket stays
  defp approve(c, %{status: :pending} = d, approvals) do
    {vetoes, yes} =
      approvals |> Enum.filter(& &1["counts"]) |> Enum.split_with(&(&1["state"] != "approved"))

    approver = if vetoes == [], do: Enum.max_by(yes, &(&1["at"] || ""), fn -> nil end)
    ket? = d.approved_via == :ket and c.source.deploy_approval != :forge

    cond do
      ket? or d.approved_by == approver["member_id"] -> d
      approver -> elem(DeployRequests.record_approval(d, approver["member_id"], :forge), 1)
      d.approved_by -> elem(DeployRequests.record_approval(d, nil, nil), 1)
      true -> d
    end
  end

  defp approve(_c, d, _approvals), do: d

  # -- after it --------------------------------------------------------------------------------------------------------

  defp after_save(c, old, row) do
    if type = event(c.source, old, row),
      do:
        GitSource.notify(c.source, type, @system, %{
          pull_request_id: row.id,
          number: row.number,
          url: row.url,
          title: row.title,
          source_branch: row.source_branch,
          target_branch: row.target_branch,
          author: row.author["login"],
          merged_by: row.merged_by["login"],
          deploy_request_id: row.deploy_request_id
        })

    if row.state != :open and row.opened_by_ket and c.source.delete_branches and
         String.starts_with?(row.source_branch, c.source.branch_prefix),
       do: Forward.drop(c, row.source_branch, bin(row.head_sha))

    if row.state == :open and row.commit != nil and shown(old) != shown(row),
      do: Checks.enqueue(row.project_id, %{pull: row.id})

    :ok
  end

  # the first look at a repository finds pull requests that were opened long ago
  defp event(%{last_pulls_at: nil}, %{id: nil}, _row), do: nil
  defp event(_s, %{id: nil}, %{state: :open}), do: "forge_pr.opened"
  defp event(_s, %{state: :open}, %{state: :merged}), do: "forge_pr.merged"
  defp event(_s, %{state: :open}, %{state: :closed}), do: "forge_pr.closed"
  defp event(_s, _old, _row), do: nil

  # what the reports to the forge depend on
  defp shown(row), do: {row.id, row.head_sha, row.approvals, row.deploy_request_id, row.error}

  # -- merged ----------------------------------------------------------------------------------------------------------

  # merged pull requests whose deploy request still waits
  defp waiting(s) do
    Repo.all(
      from p in rows(s),
        join: d in DeployRequest,
        on: d.id == p.deploy_request_id,
        where: p.state == :merged and d.status == :pending,
        order_by: [p.updated_at, p.id],
        select: {p, d}
    )
  end

  @doc "After every sync of `s`: `reconcile/1`, and another look at the open pull requests when a branch moved."
  @spec followed(Source.t(), [map()]) :: :ok
  def followed(s, results) do
    reconcile(s)
    moved = for %{status: "ok", name: "refs/heads/" <> b} <- results, do: b

    if moved != [] and
         Repo.exists?(from p in rows(s), where: p.state == :open and p.target_branch in ^moved),
       do: GitSource.refresh_pulls(s.project_id, nil)

    :ok
  end

  @doc """
  Settles the deploy requests of merged pull requests, now that the forge was followed after the merge (see the
  moduledoc, 5). One whose branch could not be followed yet (`Ket.GitSource.SourceRef` `error`) waits on.
  """
  @spec reconcile(Source.t()) :: :ok
  def reconcile(s) do
    project = Tenancy.get_project(s.project_id)

    for {{env_id, target}, group} <-
          Enum.group_by(waiting(s), fn {p, d} -> {d.env_id, p.target_branch} end),
        followed?(s, target),
        do: settle_all(s, project, Tenancy.get_environment(env_id), Enum.map(group, &elem(&1, 1)))

    :ok
  end

  defp followed?(s, target) do
    ref = Repo.get_by(SourceRef, source_id: s.id, name: "refs/heads/" <> target)
    ref == nil or ref.error == nil
  end

  defp settle_all(_s, _project, nil, ds),
    do: DeployRequests.decide_all(ds, :superseded, @system, "its environment is gone")

  defp settle_all(s, project, env, ds) do
    id = DeployRequests.pending_id(env.id, "env/" <> env.slug)
    b = id && Repo.get!(DeployRequest, id)

    approved =
      Enum.filter(ds, &(&1.approved_by && lacks(project, env, &1, &1.approved_by) == nil))

    if b != nil and approved != [] and GitDeploy.covered?(b, approved) and
         land(s, project, env, b, approved) == :ok do
      settled(env, ds -- approved, nil)
    else
      settled(env, ds, b)
    end

    Checks.enqueue(project.id, %{env: env.id})
  end

  defp land(s, project, env, b, ds) do
    approver = List.last(ds).approved_by
    actor = %Actor{kind: :member, id: approver, org_id: project.org_id}
    t = %{org_id: project.org_id, project_id: project.id, env_id: env.id, env: env}

    res =
      Repo.transact_write(fn ->
        with :ok <- DeployRequests.land(t, b, ds, actor, "its pull request was merged") do
          audit(s, project, env, ds, actor)
          {:ok, nil}
        end
      end)

    with {:ok, _} <- res, do: :ok
  end

  defp audit(s, project, env, ds, approver) do
    for d <- ds do
      {:ok, _} =
        Ket.Audit.record(%{
          org_id: project.org_id,
          project_id: project.id,
          env_id: env.id,
          actor_kind: "system",
          actor_id: "system",
          on_behalf_of: approver.id,
          op: "deploy_requests.approve",
          resource_type: "deploy_requests",
          resource_id: d.id,
          changes: %{
            status: ["pending", "applied"],
            approved_via: [nil, d.approved_via],
            git_source: [nil, s.id]
          }
        })
    end
  end

  # nothing (more) to apply: `b` is what still waits on the env branch
  defp settled(env, ds, b) do
    for d <- ds do
      {status, why} =
        if d.changes != [] and DeployRequests.live?(env.id, d),
          do: {:applied, "its pull request was merged"},
          else: verdict(env, d, b)

      actor = if d.approved_by, do: %Actor{kind: :member, id: d.approved_by}, else: @system
      DeployRequests.decide(d, status, actor, why)
    end
  end

  defp verdict(_env, %{changes: []}, nil), do: {:applied, "its pull request was merged"}

  defp verdict(env, _d, nil),
    do: {:superseded, "what was merged into #{env.slug} is not what this pull request showed"}

  defp verdict(_env, %{approved_by: nil}, b),
    do: {:superseded, "superseded by #{b.id}: merged without an approval that counts"}

  defp verdict(env, _d, b),
    do:
      {:superseded,
       "superseded by #{b.id}: #{env.slug} holds more than this pull request showed, so that request waits " <>
         "for an approval of its own"}

  # -- from Ket --------------------------------------------------------------------------------------------------------

  @doc """
  Merges `row` on the forge as `actor` with `method` (`merge`, `squash`, `rebase`; nil: the repository's way) after
  reading it again, and follows it: `{:ok, row}` as it is then. Into an environment's branch it needs `scripts:deploy`
  there, a change that builds, and in one that requires approval an approval that counts.
  """
  @spec merge(Actor.t(), map(), PullRequest.t(), String.t() | nil) ::
          {:ok, PullRequest.t()} | {:error, Error.t()}
  def merge(actor, project, row, method) do
    with {:ok, c, row, p} <- current(project, row, "merge"),
         :ok <- mergeable(c, actor, project, row),
         {:ok, sha} <- send_merge(c, p, method) do
      # the follower takes the merge over as the member who asked for it
      set = [merged_by: %{"member" => actor.id, "login" => name(actor)}, merge_sha: sha]
      Repo.update_all(from(x in PullRequest, where: x.id == ^row.id), set: set)
      again(project, row, "merge")
    end
  end

  defp name(%{kind: :member, id: id}) do
    m = Tenancy.get_member(id)
    (m && (m.name || m.email)) || id
  end

  defp name(actor), do: actor.id

  defp send_merge(c, p, method) do
    case call(c, fn -> c.mod.merge(c.inst, c.source.repository, p, method) end) do
      {:ok, sha} ->
        {:ok, sha}

      {:error, %Error{message: why}} ->
        {:error,
         Error.new(
           :conflict,
           "#{c.source.repository} did not merge pull request #{p.number}: #{why}. Check its required reviews, " <>
             "checks and conflicts at #{p.url}, and that the integration's credentials may merge",
           %{reason: "forge_rejected"}
         )}
    end
  end

  @doc "Closes `row` on the forge without merging; its deploy request is rejected."
  @spec close(Actor.t(), map(), PullRequest.t()) :: {:ok, PullRequest.t()} | {:error, Error.t()}
  def close(actor, project, row) do
    with {:ok, c, row, p} <- current(project, row, "close"),
         :ok <- may_deploy(c, actor, project, row),
         {:ok, _} <- call(c, fn -> c.mod.close_pull(c.inst, c.source.repository, p) end),
         do: again(project, row, "close")
  end

  # the pull request as the forge has it now, still open
  defp current(project, row, why) do
    with {:ok, s} <- GitSource.fetch_active(project.id),
         :ok <- same_repository(s, row),
         {:ok, c} <- Follow.connect(s, why),
         {:ok, row} <- again(project, row, why),
         {:ok, p} <- pull(c, row.number) do
      cond do
        row.state != :open or p.state != :open ->
          {:error, Error.new(:conflict, "pull request #{row.number} is #{p.state} already")}

        p.sha != row.head_sha ->
          {:error,
           Error.new(:conflict, "pull request #{row.number} got new commits just now: look again")}

        true ->
          {:ok, c, row, p}
      end
    end
  end

  defp same_repository(s, row) do
    if s.integration_id == row.integration_id and s.repository == row.repository,
      do: :ok,
      else:
        {:error,
         Error.new(
           :conflict,
           "the pull request is on #{row.repository}, which is not the project's git source any more (#{s.repository})"
         )}
  end

  defp again(project, row, why) do
    case sync(project.id, row.number, why) do
      {:ok, %{status: "ok"}} ->
        {:ok, Repo.get!(PullRequest, row.id)}

      {:ok, %{status: "busy"}} ->
        {:error,
         Error.new(:unavailable, "Ket is copying the repository right now: try again in a moment")}

      {:ok, %{error: error}} ->
        {:error, Error.new(:connector_error, error || "the forge is not the primary any more")}
    end
  end

  @doc "The environment whose branch `row` is to be merged into, or nil."
  @spec target_env(map(), map(), PullRequest.t()) :: map() | nil
  def target_env(c, project, row) do
    map = GitSource.branch_map(c.source, GitDeploy.repo(project.id))

    case BranchMap.local(map, row.target_branch) do
      {"env/" <> _ = local, _, _} -> env(c, local)
      _ -> nil
    end
  end

  defp may_deploy(c, actor, project, row) do
    env = target_env(c, project, row)

    if env == nil or Authz.can?(actor, "scripts:deploy", Git.resource(project, env.id)),
      do: :ok,
      else:
        {:error,
         Error.new(
           :forbidden,
           "#{row.target_branch} is #{env.slug}'s branch: you need scripts:deploy there",
           %{permission: "scripts:deploy"}
         )}
  end

  defp mergeable(c, actor, project, row) do
    env = target_env(c, project, row)
    d = row.deploy_request_id && Repo.get(DeployRequest, row.deploy_request_id)

    with :ok <- may_deploy(c, actor, project, row),
         :ok <- deployable(env, row),
         do: if(env && d, do: approved(actor, project, env, d), else: :ok)
  end

  defp deployable(%{slug: slug}, %{error: why, fork: false}) when why != nil,
    do:
      {:error,
       Error.new(:conflict, "#{slug} could not deploy it: #{why}. Fix that first", %{
         reason: "not_deployable"
       })}

  defp deployable(_env, _row), do: :ok

  defp approved(actor, project, env, d) do
    cond do
      d.status == :rejected ->
        {:error,
         Error.new(:conflict, "its deploy request was rejected: #{d.reason}", %{
           reason: "rejected"
         })}

      d.approved_by == nil and needs_approval?(actor, project, env, d) ->
        {:error,
         Error.new(
           :conflict,
           "#{env.slug} needs an approval first: approve the pull request on the forge as a mapped member, or its " <>
             "deploy request #{d.id} in Ket",
           %{reason: "approval_required", deploy_request_id: d.id}
         )}

      true ->
        :ok
    end
  end

  # whoever may grant capabilities can merge new ones into an environment without approvals
  defp needs_approval?(actor, project, env, d),
    do:
      GitDeploy.protected?(env) or
        (d.cap_diff != %{} and
           not Authz.can?(actor, "scripts:grant", Git.resource(project, env.id)))

  @doc "Whether deploy request `d` waits for an approval in `env`."
  @spec waits?(map(), DeployRequest.t() | nil) :: boolean()
  def waits?(_env, nil), do: false

  def waits?(env, d),
    do: d.status == :pending and (GitDeploy.protected?(env) or d.cap_diff != %{})

  # -- deploy requests decided in Ket ----------------------------------------------------------------------------------

  @doc "The pull request that deploy request `d` is of, or nil."
  @spec of_request(DeployRequest.t()) :: PullRequest.t() | nil
  def of_request(d),
    do:
      Repo.one(
        from p in PullRequest, where: p.deploy_request_id == ^d.id, order_by: p.id, limit: 1
      )

  @doc "Whether `actor` may approve `d` in Ket as far as the git source has a say (`deploy_approval`, the authors)."
  @spec approvable(Actor.t(), String.t(), DeployRequest.t()) :: :ok | {:error, Error.t()}
  def approvable(actor, project_id, %{source: :forge_pr} = d) do
    s = GitSource.active(project_id)
    row = of_request(d)

    cond do
      s != nil and s.deploy_approval == :forge ->
        {:error,
         Error.new(
           :conflict,
           "this project approves on the forge (deploy_approval: forge): approve pull request " <>
             "#{(row && (row.url || row.number)) || d.branch} there",
           %{reason: "approve_on_forge"}
         )}

      row != nil ->
        uninvolved(actor, row)

      true ->
        :ok
    end
  end

  def approvable(_actor, _project_id, _d), do: :ok

  defp uninvolved(actor, row) do
    cond do
      actor.id in row.authors ->
        {:error, Error.new(:forbidden, "a second member must approve: the change is yours")}

      row.authors_partial ->
        {:error,
         Error.new(:conflict, "pull request #{row.number}: #{@partial}", %{
           reason: "authors_unknown"
         })}

      true ->
        :ok
    end
  end

  @doc "Who merged forge commit `hex` of source `s` through a pull request: `{:member, id}`, `{:user, user}` or nil."
  @spec merger(Source.t(), String.t()) :: {:member, String.t()} | {:user, map()} | nil
  def merger(s, hex) do
    # Bitbucket names merge commits by their first 12 characters
    shas = [hex, binary_part(hex, 0, 12)]

    case Repo.one(from p in rows(s), where: p.merge_sha in ^shas, select: p.merged_by, limit: 1) do
      %{"member" => id} -> {:member, id}
      %{"id" => id, "login" => login} -> {:user, %{id: id, login: login}}
      _ -> nil
    end
  end
end
