defmodule Ket.GitSource.Forward do
  @moduledoc """
  Sending a Ket write to the forge first (14 §7.3, §7.4): `write/5` for a commit on a branch, `delete/3` for a branch;
  `land/4` then moves Ket's copy. The first two talk to the forge and run outside any transaction (an Op's
  `prepare/3`); `land/4` runs in the Op's.

  1. The branch is followed first (`Ket.GitSource.Follow`), so `build` makes its commit on the forge's current head.
  2. Its scripts are built and every check of the ref pipeline runs (`Ket.Git.Apply.check/4`): what Ket would refuse
     never reaches the forge.
  3. A `git_forge_writes` row marks the write as on its way; then one of two transports sends it. `push` is a
     compare-and-swap push of Ket's own commit (`Ket.Git.Client.push/5`); `api` is the forge's commit API
     (`commit_files`), whose commit is then fetched. `write_via: auto` pushes, unless the branch wants signed commits,
     which only the forge can sign.
  4. The refusal decides: the branch moved meanwhile → again from step 1, three times; protected → a new branch and a
     pull request (`protected: pull_request`), or `forge_protected`; anything else → `forge_rejected`. An answer that
     never came is settled by reading the branch again. Nothing is ever forced.

  A `build` that answers `{:diverged, commit}` (a write on an older head the author wants to keep, `on_conflict:
  branch`) goes straight to a new branch and pull request.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Error, Forges, GitSource, Repo, Tenancy}
  alias Ket.Git.{Apply, Client, Object, UploadPack, Walk}
  alias Ket.Git.Store, as: GitStore

  alias Ket.GitSource.{
    BranchMap,
    Changes,
    Checks,
    Follow,
    Migration,
    PullRequest,
    SourceRef,
    Write
  }

  alias Ket.Scripts.GitDeploy

  @tries 3
  @lock_retries 5

  @protected ~r/GH006|GH013|protected|rule violations|not allowed to (force )?push|you can only (push|merge)|permission denied to update branch|branch permission|pull requests? (is|are) required|through (a )?(pull|merge) requests?|approving review is required|required status check/i
  @stale ~r/fast.?forward|fetch first|stale|has changed since|does not match|not the (current )?(tip|head)|cannot lock ref|already exists|branch has (moved|changed)|failed to update ref|incorrect old value/i

  defstruct [
    :write,
    :source,
    :sha,
    :forge_sha,
    :branch,
    :local,
    :pull_request,
    exact: true,
    messages: []
  ]

  @typedoc """
  A write the forge took: `sha` is Ket's commit, what the local branch moves to (nil: deleted) unless it became
  `pull_request`,
  `forge_sha` the commit there (hex), `branch` the forge branch, `messages` the builds; `exact` false when the forge's
  commit may hold more than `sha` does.
  """
  @type t :: %__MODULE__{}

  @type build ::
          (Object.sha() | nil ->
             {:ok, Object.sha()} | {:diverged, Object.sha()} | {:error, Error.t()})

  # -- the two writes ------------------------------------------------------------------------------------------------

  @doc """
  Commits to local branch `branch` through the forge. `build` gets the head to commit on (nil: the branch does not
  exist) and may run again when the forge moves. Opts: `message` (required: the commit's), `create` (the branch must
  not exist on the forge), `bare` (no new commit: a branch at one that exists), `options` (push options for the checks), `check: false` (skip builds and checks: the change
  is live already or was checked), `row` (a `queued` write to continue). `{:ok, nil}` when the project is not
  forge-primary, `migrating` while it moves.
  """
  @spec write(Actor.t(), map(), String.t(), keyword(), build()) ::
          {:ok, t() | nil} | {:error, Error.t()}
  def write(actor, project, branch, opts, build) do
    with_forge(project, branch, fn c, forge_branch ->
      attempt(c, Map.merge(work(actor, branch, forge_branch, opts), %{build: build}), @tries)
    end)
  end

  @doc "Deletes local branch `branch` on the forge; `{:ok, nil}` when the project is not forge-primary."
  @spec delete(Actor.t(), map(), String.t()) :: {:ok, t() | nil} | {:error, Error.t()}
  def delete(actor, project, branch) do
    with_forge(project, branch, fn c, forge_branch ->
      w = work(actor, branch, forge_branch, message: "delete #{branch}")

      with {:ok, remote} <- Follow.refs(c),
           :ok <- check(c, w, w.local, nil),
           do: send_delete(c, w, remote.heads[forge_branch])
    end)
  end

  defp send_delete(c, w, nil), do: {:ok, result(c, w, nil, nil, nil)}

  defp send_delete(c, w, tip) do
    row = start(c, w, nil)
    command = %{name: w.ref, old: tip, new: nil}

    case push(c, command, []) do
      {:ok, _} -> {:ok, result(c, w, row, nil, nil)}
      {:stale, _} -> failed(row, moved(c, w, nil))
      {:protected, why} -> failed(row, protected_error(c, w, why))
      {:error, e} -> failed(row, e)
    end
  end

  defp work(actor, branch, forge_branch, opts) do
    %{
      actor: actor,
      branch: branch,
      local: "refs/heads/" <> branch,
      forge_branch: forge_branch,
      ref: "refs/heads/" <> forge_branch,
      message: Keyword.fetch!(opts, :message),
      create: Keyword.get(opts, :create, false),
      check: Keyword.get(opts, :check, true),
      options: Keyword.get(opts, :options, %{}),
      bare: Keyword.get(opts, :bare, false),
      row: Keyword.get(opts, :row)
    }
  end

  # every write of Ket's asks here first, so this is also where one waits for a move between the two (14 §7.6)
  defp with_forge(project, branch, fun) do
    with :ok <- Migration.unfrozen(project.id),
         %{} = s <- GitSource.active(project.id),
         {:ok, forge_branch} <- mapped(s, GitDeploy.repo(project.id), branch),
         {:ok, c} <- Follow.connect(s) do
      fun.(c, forge_branch)
    else
      nil -> {:ok, nil}
      {:error, _} = e -> e
    end
  end

  defp mapped(s, repo, branch) do
    case s |> GitSource.branch_map(repo) |> BranchMap.forge(branch) do
      nil -> {:error, unmapped(s, branch)}
      forge_branch -> {:ok, forge_branch}
    end
  end

  defp unmapped(s, branch) do
    Error.new(
      :invalid_input,
      "#{branch} has no branch on #{s.repository}: no entry of the git source's branch_map leads to it. Add one " <>
        "(git_source.update) or use a branch that is mapped",
      %{reason: "unmapped_branch"}
    )
  end

  # -- one try -------------------------------------------------------------------------------------------------------

  defp attempt(c, w, tries) do
    with {:ok, at} <- current(c, w),
         :ok <- absent(w, at) do
      case w.build.(at.base) do
        {:ok, sha} -> forward(c, w, at, sha, tries)
        {:diverged, sha} -> diverged(c, w, at, sha)
        {:error, _} = e -> e
      end
    end
  end

  defp absent(%{create: true} = w, %{tip: tip}) when tip != nil,
    do:
      {:error,
       Error.new(
         :conflict,
         "the forge already has a branch #{w.forge_branch}: pick another name",
         %{
           head: Object.hex(tip)
         }
       )}

  defp absent(_w, _at), do: :ok

  # nothing to send: the forge's head is what the write wanted
  defp forward(c, w, %{tip: tip, base: sha}, sha, _tries) when tip != nil,
    do: {:ok, result(c, w, w.row, sha, Object.hex(tip))}

  defp forward(c, w, at, sha, tries) do
    with {:ok, lines} <- built(c, w, w.local, sha) do
      rules = protection(c, w)

      if rules.review and at.tip != nil,
        do: protected(c, w, at, sha, rules, "#{w.forge_branch} only takes pull requests", lines),
        else: c |> send_commit(w, at, sha, rules) |> settled(c, w, at, sha, rules, tries, lines)
    end
  end

  defp settled(answer, c, w, at, sha, rules, tries, lines) do
    case answer do
      {:ok, fwd} ->
        {:ok, %{fwd | messages: lines}}

      {:stale, row} when tries > 1 ->
        _ = fail(row, "the forge branch moved; tried again")
        attempt(c, %{w | row: keep_queued(w.row)}, tries - 1)

      {:stale, row} ->
        failed(row, moved(c, w, nil))

      {:protected, row, why} ->
        protected(c, %{w | row: row}, at, sha, rules, why, lines)

      {:error, row, e} ->
        failed(row, e)
    end
  end

  defp keep_queued(%Write{} = row), do: Repo.reload(row)
  defp keep_queued(nil), do: nil

  defp built(_c, %{check: false}, _ref, _sha), do: {:ok, []}

  defp built(c, w, ref, sha) do
    lines = GitDeploy.prebuild(w.actor, c.project, [sha])
    with :ok <- check(c, w, ref, sha), do: {:ok, lines}
  end

  defp check(c, w, ref, sha) do
    case Apply.check(w.actor, c.project, %{name: ref, old: :any, new: sha},
           effects: GitDeploy,
           options: w.options,
           forge: :forwarded
         ) do
      :ok -> :ok
      {:ng, reason} -> {:error, Error.new(:conflict, reason, %{reason: reason})}
    end
  end

  defp protection(c, w) do
    case Forges.call(c.inst, fn ->
           c.mod.protection(c.inst, c.source.repository, w.forge_branch)
         end) do
      {:ok, rules} -> rules
      # the push finds out, as it does on forges whose rules do not say who may bypass them (GitHub)
      {:error, _} -> %{review: false, signed: false}
    end
  end

  # -- where the branch is -------------------------------------------------------------------------------------------

  # `tip`: the forge's head (nil: no such branch); `base`: Ket's commit for it, or the local head without one
  defp current(c, w) do
    with {:ok, remote} <- Follow.refs(c),
         tip = remote.heads[w.forge_branch],
         {:ok, base} <- base(c, w, remote, tip),
         do: {:ok, %{tip: tip, base: base}}
  end

  defp local_head(c, ref) do
    case GitStore.ref(GitDeploy.repo(c.project.id), ref) do
      nil -> nil
      r -> r.sha
    end
  end

  defp base(c, w, _remote, nil), do: {:ok, local_head(c, w.local)}

  defp base(c, w, remote, tip) do
    follow = fn -> Follow.follow(c, remote, [w.ref]) end

    case Follow.locked(c.project.id, @lock_retries, follow) do
      :aborted ->
        {:error,
         Error.new(
           :unavailable,
           "Ket is still copying #{c.source.repository} (a sync is running): try again in a moment"
         )}

      {:ok, results} ->
        here(c, w, tip, results)

      {:error, _} = e ->
        e
    end
  end

  # the head itself without a path prefix, even when Ket could not move its own branch there (a broken build must be
  # fixable from Ket); with one, the commit Ket made of it
  defp here(%{source: %{path_prefix: ""}} = c, w, tip, results) do
    if MapSet.member?(GitStore.existing(c.project.id, [tip]), tip),
      do: {:ok, tip},
      else: not_here(c, w, results)
  end

  defp here(c, w, tip, results) do
    hex = Object.hex(tip)

    case Repo.get_by(SourceRef, source_id: c.source.id, name: w.ref) do
      %SourceRef{sha: ^hex, error: nil, commit: commit} when commit != nil ->
        {:ok, Base.decode16!(commit, case: :lower)}

      _ ->
        not_here(c, w, results)
    end
  end

  defp not_here(c, w, results) do
    why = Enum.find_value(results, "it could not be read", & &1.reason)

    {:error,
     Error.new(
       :conflict,
       "Ket could not take over the current state of #{w.forge_branch} on #{c.source.repository}: #{why}. Fix that " <>
         "on the forge, then save again",
       %{reason: "forge_out_of_sync"}
     )}
  end

  # -- sending -------------------------------------------------------------------------------------------------------

  defp send_commit(c, w, at, sha, rules) do
    row = start(c, w, sha)

    case transmit(c, w, at, sha, rules) do
      {:ok, forge_sha, local, exact?} ->
        row = update(row, forge_sha: forge_sha, commit: Object.hex(local))
        {:ok, %{result(c, w, row, local, forge_sha) | exact: exact?}}

      {:stale, _} ->
        {:stale, row}

      {:protected, why} ->
        {:protected, row, why}

      {:error, e} ->
        {:error, row, e}
    end
  end

  # {:ok, forge commit (hex), Ket's commit, whether both hold the same tree}
  defp transmit(c, w, at, sha, rules) do
    via =
      cond do
        c.source.write_via != :auto -> c.source.write_via
        rules.signed and c.inst.kind != "bitbucket_dc" -> :api
        true -> :push
      end

    with {:ok, parent} <- parent(c, at, sha) do
      # the commit APIs start from a commit and need a change; an empty repository or a bare branch is a push
      files = if (via == :api and parent) && not w.bare, do: files(c, sha), else: []

      if files == [],
        do: by_push(c, w, at, sha, parent),
        else: by_api(c, w, at, sha, parent, files)
    end
  end

  # the forge commit the write goes on: the branch's head, else (a new branch) the one its first parent is there
  defp parent(_c, %{tip: tip}, _sha) when tip != nil, do: {:ok, tip}

  defp parent(c, _at, sha) do
    case Changes.commit(c.project.id, sha) do
      %{parents: [first | _]} -> {:ok, forge_commit(c, first)}
      _ -> {:ok, nil}
    end
  end

  # the forge's commit for Ket's `sha`: itself without a path prefix, else what the follower or a write recorded
  defp forge_commit(%{source: %{path_prefix: ""}}, sha), do: sha

  defp forge_commit(c, sha) do
    hex = Object.hex(sha)
    id = c.source.id
    writes = from w in Write, where: w.source_id == ^id and w.commit == ^hex, select: w.forge_sha
    refs = from r in SourceRef, where: r.source_id == ^id and r.commit == ^hex, select: r.sha

    found =
      Enum.find(Repo.all(refs) ++ Repo.all(writes), & &1) ||
        trailer(Changes.commit(c.project.id, sha))

    found && Base.decode16!(found, case: :lower)
  end

  defp trailer(%{message: m}) do
    case Regex.run(~r/^Ket-Remote-Sha: ([0-9a-f]{40})$/m, m) do
      [_, hex] -> hex
      nil -> nil
    end
  end

  defp trailer(nil), do: nil

  defp by_push(c, w, at, sha, parent) do
    pid = c.project.id

    with {:ok, commit} <- outgoing(c, w, sha, parent) do
      common = [at.tip, parent | known_shas(c)] |> Enum.filter(& &1) |> Enum.uniq()
      common = MapSet.to_list(GitStore.existing(pid, common))
      plan = Walk.plan(&GitStore.bodies(pid, &1), [commit], common, [], nil)
      # behind a path prefix the rest of the forge's tree is not here, and there already
      send = GitStore.existing(pid, MapSet.to_list(plan.send))
      command = %{name: w.ref, old: at.tip, new: commit}

      with {:ok, _} <- push(c, command, Enum.to_list(UploadPack.pack(send, pid))),
           do: {:ok, Object.hex(commit), sha, true}
    end
  end

  # every head and tag Ket saw on the forge: what it need not be sent
  defp known_shas(c) do
    for hex <- Repo.all(from r in SourceRef, where: r.source_id == ^c.source.id, select: r.sha),
        {:ok, sha} <- [Object.from_hex(hex || "")],
        do: sha
  end

  # the commit to push for Ket's `sha`
  defp outgoing(%{source: %{path_prefix: ""}}, _w, sha, _parent), do: {:ok, sha}

  defp outgoing(c, %{bare: true} = w, sha, parent) do
    case forge_commit(c, sha) do
      nil -> outgoing(c, %{w | bare: false}, sha, parent)
      theirs -> {:ok, theirs}
    end
  end

  # shortcut: the head's whole tree is fetched (within the client's 50 MiB) to rewrite the few trees above the
  # prefix; ask for `filter=blob:none` when a monorepo outgrows that
  defp outgoing(c, _w, sha, parent) do
    pid = c.project.id
    ours = Changes.commit(pid, sha)
    prefix = c.source.path_prefix

    with {:ok, objects} <- forge_objects(c, parent),
         root = parent && forge_tree(objects, parent),
         {tree, trees} = Changes.graft(objects, root, prefix, ours.tree),
         body = Object.encode_commit(%{ours | tree: tree, parents: List.wrap(parent)}),
         {:ok, shas} <- GitStore.write(pid, trees ++ [{:commit, body}]) do
      {:ok, List.last(shas)}
    else
      {:error, msg} when is_binary(msg) ->
        {:error, connector(Follow.explain(c.source, msg, :fetch_timeout_s))}

      {:error, _} ->
        {:error, Error.new(:internal, "object storage failed")}
    end
  end

  defp forge_objects(_c, nil), do: {:ok, %{}}

  defp forge_objects(c, parent) do
    opts = [timeout: c.source.fetch_timeout_s * 1000]
    Client.fetch(c.source.clone_url, c.auth, [parent], opts)
  end

  defp forge_tree(objects, sha) do
    with %{type: :commit, body: body} <- objects[sha],
         {:ok, commit} <- Object.parse_commit(body),
         do: commit.tree,
         else: (_ -> nil)
  end

  # the push itself: `{:ok, messages} | {:stale, _} | {:protected, why} | {:error, %Error{}}`
  defp push(c, command, pack) do
    opts = [timeout: c.source.write_timeout_s * 1000]

    case Client.push(c.source.clone_url, c.auth, [command], pack, opts) do
      {:ok, messages} -> {:ok, messages}
      {:stale, at} -> {:stale, at}
      {:rejected, reason, messages} -> refused(c, command, String.trim("#{reason} #{messages}"))
      {:error, msg} -> unanswered(c, command, Follow.explain(c.source, msg))
    end
  end

  # the answer to a push or API call never came, or was a refusal: the branch itself says what happened
  defp unanswered(c, command, msg) do
    case Follow.refs(c) do
      {:ok, remote} -> where(remote.heads[branch_of(command)], command, msg, &connector/1)
      {:error, e} -> {:error, e}
    end
  end

  defp refused(c, command, why) do
    cond do
      why =~ @stale and not (why =~ @protected) ->
        {:stale, nil}

      why =~ @protected ->
        {:protected, why}

      true ->
        case Follow.refs(c) do
          {:ok, remote} -> where(remote.heads[branch_of(command)], command, why, &rejected/1)
          {:error, _} -> {:error, rejected(why)}
        end
    end
  end

  defp where(sha, %{new: sha}, _why, _error) when sha != nil, do: {:ok, ""}
  defp where(nil, %{new: nil}, _why, _error), do: {:ok, ""}
  defp where(sha, %{old: sha}, why, error), do: {:error, error.(why)}
  defp where(sha, _command, _why, _error), do: {:stale, sha}

  defp branch_of(%{name: "refs/heads/" <> b}), do: b

  # -- the commit API ------------------------------------------------------------------------------------------------

  defp files(c, sha) do
    pid = c.project.id
    commit = Changes.commit(pid, sha)
    base = Changes.tree(pid, List.first(commit.parents))
    Changes.files(pid, base, commit.tree, c.source.path_prefix)
  end

  defp by_api(c, w, at, sha, parent, files) do
    commit = %{
      branch: w.forge_branch,
      parent: Object.hex(parent),
      create: at.tip == nil,
      message: w.message,
      author: author(c, sha),
      files: Enum.map(files, &file(c, &1))
    }

    # what the branch looks like when the call changed nothing
    before = %{name: w.ref, old: at.tip, new: :unknown}

    case Forges.call(c.inst, fn -> c.mod.commit_files(c.inst, c.source.repository, commit) end) do
      {:ok, hex} -> made(c, sha, hex)
      {:error, %Error{message: why}} -> api_refused(c, before, why, sha)
    end
  end

  # no answer, or the forge's own failure: the commit may have arrived
  defp api_refused(c, before, why, sha) do
    if why =~ ~r/\A(request failed|HTTP 5\d\d|rate_limited)/,
      do:
        c
        |> unanswered(before, "#{c.source.repository}: #{why}. Try again in a moment.")
        |> arrived(c, sha),
      else: refused(c, before, why)
  end

  # the branch moved although no answer came: to this very change?
  defp arrived({:stale, tip}, %{source: %{path_prefix: ""}} = c, sha) when tip != nil do
    with {:ok, _, theirs, _} = made <- made(c, sha, Object.hex(tip)),
         true <- Changes.tree(c.project.id, theirs) == Changes.tree(c.project.id, sha) do
      made
    else
      _ -> {:stale, tip}
    end
  end

  defp arrived(answer, _c, _sha), do: answer

  defp file(c, f) do
    %{
      path: f.path,
      mode: f.mode,
      content: f.sha && blob(c.project.id, f.sha),
      old: f.old && Object.hex(f.old)
    }
  end

  defp blob(pid, sha) do
    {:ok, :blob, body} = GitStore.body(pid, sha)
    body
  end

  defp author(c, sha) do
    [_, name, email] = Regex.run(~r/\A(.*?) ?<([^>]*)>/, Changes.commit(c.project.id, sha).author)
    %{name: name, email: email}
  end

  # the forge's commit becomes Ket's; behind a path prefix Ket's own stays, and the follower compares the trees
  defp made(%{source: %{path_prefix: ""}} = c, sha, hex) do
    {:ok, theirs} = Object.from_hex(hex)
    tree = Changes.tree(c.project.id, sha)
    # its parent first: the forge made its commit on that one
    haves = Changes.commit(c.project.id, sha).parents ++ known_shas(c)

    case Follow.pull(c, [{"refs/heads/new", theirs}], haves) do
      {:ok, []} ->
        # another change slipped in between: build what the branch holds now
        if Changes.tree(c.project.id, theirs) != tree,
          do: GitDeploy.prebuild(%Actor{kind: :system, id: "system"}, c.project, [theirs])

        {:ok, hex, theirs, true}

      {:ok, _} ->
        {:error,
         connector(
           "the forge has commit #{hex}, but did not send it: the next sync takes it over"
         )}

      {:error, msg} ->
        why = Follow.explain(c.source, msg, :fetch_timeout_s)
        {:error, connector(why <> " The forge has commit #{hex}.")}
    end
  end

  defp made(_c, sha, hex), do: {:ok, hex, sha, false}

  # -- branch and pull request (14 §7.4) -----------------------------------------------------------------------------

  defp protected(c, w, at, sha, rules, why, lines) do
    if c.source.protected == :refuse or at.tip == nil,
      do: failed(w.row, protected_error(c, w, why)),
      else: propose(c, w, sha, rules, why, lines)
  end

  # `w.build` kept a commit on an older head: offered as its own branch
  defp diverged(c, w, %{tip: nil}, _sha), do: failed(w.row, moved(c, w, nil))

  defp diverged(c, w, _at, sha) do
    with {:ok, lines} <- built(c, w, "refs/heads/" <> branch_name(c, w, sha), sha) do
      propose(c, w, sha, protection(c, w), "#{w.forge_branch} moved on the forge", lines)
    end
  end

  defp propose(c, w, sha, rules, why, lines) do
    name = branch_name(c, w, sha)
    on = %{w | forge_branch: name, ref: "refs/heads/" <> name}
    row = w.row || start(c, w, sha)

    case transmit(c, on, %{tip: nil, base: nil}, sha, rules) do
      {:ok, forge_sha, local, _exact?} -> open(c, w, row, {name, local, forge_sha}, why, lines)
      {:stale, _} -> failed(row, rejected("the forge already has a branch #{name}"))
      {:protected, msg} -> failed(row, protected_error(c, on, msg))
      {:error, e} -> failed(row, e)
    end
  end

  defp branch_name(c, w, sha) do
    id = String.slice(Object.hex(sha), 0, 10)
    c.source.branch_prefix <> handle(w.actor) <> "/" <> id
  end

  defp handle(%{kind: :member, id: id}) do
    m = Tenancy.get_member(id)
    text = (m && (m.name || m.email |> String.split("@") |> hd())) || "member"

    case text |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-") do
      "" -> "member"
      slug -> String.slice(slug, 0, 30) |> String.trim("-")
    end
  end

  defp handle(%{kind: kind}), do: to_string(kind)

  defp open(c, w, row, {name, local, forge_sha}, why, lines) do
    [title | rest] = String.split(w.message, "\n", parts: 2)
    title = String.slice(title, 0, 200)

    body =
      String.trim("""
      #{rest |> List.first() |> to_string() |> String.trim()}

      Opened by Ket: #{why |> String.split("\n") |> hd() |> String.slice(0, 200)}.
      """)

    pr = %{title: title, body: body, source: name, target: w.forge_branch}
    call = fn -> c.mod.create_pr(c.inst, c.source.repository, pr) end

    case Forges.call(c.inst, call) do
      {:ok, %{number: n, url: url}} when is_integer(n) ->
        pr = Map.merge(pr, %{number: n, url: url, local: local, sha: forge_sha, why: why})
        {:ok, opened(c, w, row, pr, lines)}

      {:ok, _} ->
        failed(row, rejected("the forge did not say which pull request it opened from #{name}"))

      {:error, %Error{message: msg}} ->
        {:ok, tip} = Object.from_hex(forge_sha)
        _ = push(c, %{name: "refs/heads/" <> name, old: tip, new: nil}, [])
        failed(row, rejected("no pull request could be opened for the change: #{msg}"))
    end
  end

  defp opened(c, w, row, pr, lines) do
    record = record(c, w, pr)
    update(row, status: :pull_request, forge_sha: pr.sha)

    GitSource.notify(c.source, "forge_pr.opened", w.actor, %{
      pull_request_id: record.id,
      number: pr.number,
      url: pr.url,
      source_branch: pr.source,
      target_branch: pr.target,
      title: pr.title,
      author: nil,
      merged_by: nil,
      deploy_request_id: nil
    })

    # its deploy request, builds and checks
    GitSource.refresh_pulls(c.project.id, pr.number)

    line =
      "#{pr.target} was not changed: #{pr.url || "pull request #{pr.number}"} holds the change"

    %{result(c, w, nil, pr.local, pr.sha) | pull_request: record, messages: lines ++ [line]}
  end

  # the forge's webhook may have been faster
  defp record(c, w, pr) do
    key = %{
      project_id: c.project.id,
      integration_id: c.source.integration_id,
      repository: c.source.repository,
      number: pr.number
    }

    {:ok, row} =
      (Repo.get_by(PullRequest, key) || struct(PullRequest, key))
      |> Ecto.Changeset.change(%{
        url: pr.url,
        title: pr.title,
        source_branch: pr.source,
        target_branch: pr.target,
        head_sha: pr.sha,
        opened_by_ket: true,
        created_by: w.actor.id,
        reason: String.slice(pr.why, 0, 500)
      })
      |> Repo.insert_or_update()

    row
  end

  @doc "Deletes forge branch `branch` while it is still at `sha`; what the forge says does not matter."
  @spec drop(map(), String.t(), Object.sha()) :: :ok
  def drop(c, branch, sha) do
    _ = push(c, %{name: "refs/heads/" <> branch, old: sha, new: nil}, [])
    :ok
  end

  # -- after the forge took it ---------------------------------------------------------------------------------------

  defp result(c, w, row, sha, forge_sha),
    do: %__MODULE__{
      write: row,
      source: c.source,
      sha: sha,
      forge_sha: forge_sha,
      branch: w.forge_branch,
      local: w.local
    }

  @doc """
  Moves Ket's branch to what the forge took, in the caller's transaction: `{:ok, result}` of `Ket.Git.Apply`, or an
  error (the forge keeps the commit and the follower takes it over). `opts` as `Ket.Git.Apply.ref_update/4`.
  """
  @spec land(Actor.t(), map(), t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def land(actor, project, %__MODULE__{pull_request: nil} = f, opts) do
    update = %{name: f.local, old: :any, new: newest(project.id, f)}

    if gone?(project.id, f) do
      settle(f)
      {:ok, %{name: f.local, new: nil, messages: [], deploy_request_id: nil, status: "ok"}}
    else
      applied(actor, project, f, update, opts)
    end
  end

  defp applied(actor, project, f, update, opts) do
    case Apply.ref_update(actor, project, [update], Keyword.put(opts, :forge, :forwarded)) do
      {:ok, [%{status: "ok"} = r]} ->
        settle(f)
        {:ok, r}

      {:ok, [%{reason: why}]} ->
        {:error,
         Error.new(
           :conflict,
           "the forge took the change (#{f.forge_sha || "branch deleted"}), but Ket could not apply it: #{why}. The " <>
             "next sync tries again",
           %{reason: why}
         )}

      {:error, _} = e ->
        e
    end
  end

  defp gone?(pid, %{sha: nil} = f), do: GitStore.ref(GitDeploy.repo(pid), f.local) == nil
  defp gone?(_pid, _f), do: false

  # the follower may have brought the branch past this commit meanwhile
  defp newest(_pid, %{sha: nil}), do: nil

  defp newest(pid, f) do
    case GitStore.ref(GitDeploy.repo(pid), f.local) do
      %{sha: head} when head != f.sha ->
        if Walk.ancestor?(&GitStore.bodies(pid, &1), f.sha, head), do: head, else: f.sha

      _ ->
        f.sha
    end
  end

  @doc "Records a landed write: its row is done and the forge ref is known at its new commit."
  @spec settle(t() | nil) :: :ok
  def settle(nil), do: :ok
  def settle(%__MODULE__{pull_request: %{}}), do: :ok

  def settle(%__MODULE__{} = f) do
    if f.write, do: update(f.write, status: :done, error: nil)
    name = "refs/heads/" <> f.branch

    if f.sha do
      {:ok, theirs} = Object.from_hex(f.forge_sha)
      m = %{name: name, local: f.local, sha: theirs, commit: f.sha, status: "ok", reason: nil}
      # otherwise the follower looks at the forge's commit itself
      if f.exact, do: Follow.remember(%{source: f.source}, m)
      parent = Changes.commit(f.source.project_id, f.sha).parents |> List.first()
      Checks.enqueue_ref(f.source, m, parent)
    else
      Repo.delete_all(from r in SourceRef, where: r.source_id == ^f.source.id and r.name == ^name)
    end

    :ok
  end

  # -- write rows ----------------------------------------------------------------------------------------------------

  defp start(_c, %{row: %Write{} = row} = w, sha),
    do: update(row, status: :pending, name: w.ref, local: w.local, commit: sha && Object.hex(sha))

  defp start(c, w, sha) do
    Repo.insert!(%Write{
      source_id: c.source.id,
      name: w.ref,
      local: w.local,
      commit: sha && Object.hex(sha),
      actor_id: w.actor.id,
      message: w.message
    })
  end

  defp update(row, fields), do: row |> Ecto.Changeset.change(fields) |> Repo.update!(force: true)

  defp fail(nil, _why), do: nil

  # a queued write stays queued: its job decides
  defp fail(row, why) do
    status = if row.changes, do: :queued, else: :failed
    update(row, status: status, error: why |> String.replace_invalid() |> String.slice(0, 2000))
  end

  defp failed(row, %Error{} = e) do
    fail(row, e.message)
    {:error, e}
  end

  # -- errors --------------------------------------------------------------------------------------------------------

  defp connector(msg), do: Error.new(:connector_error, msg)

  defp rejected(why) do
    why = why |> String.replace_invalid() |> String.slice(0, 500)

    Error.new(:conflict, "the forge refused the change: #{why}", %{
      reason: "forge_rejected",
      forge: why
    })
  end

  defp protected_error(c, w, why) do
    Error.new(
      :conflict,
      "#{w.forge_branch} is protected on #{c.source.repository}: #{why |> String.replace_invalid() |> String.slice(0, 500)}. " <>
        "Let Ket's integration push to it in the forge's branch rules, or set the git source's `protected` to " <>
        "pull_request so that such changes become pull requests",
      %{reason: "forge_protected"}
    )
  end

  defp moved(c, w, _head) do
    Error.new(
      :conflict,
      "#{w.forge_branch} on #{c.source.repository} keeps moving: reload and try again",
      %{reason: "stale_base"}
    )
  end
end
