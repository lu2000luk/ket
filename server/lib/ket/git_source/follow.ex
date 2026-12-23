defmodule Ket.GitSource.Follow do
  @moduledoc """
  Following the forge (14 §7.2): `sync/2` brings a forge-primary project's copy to where the forge's branches and
  tags are; `follow/3` is the same for the refs a write needs, from inside it.

  1. `ls-refs` lists branches, tags and the default branch; each branch maps through the branch map (first match,
     one forge branch per local one). Refs whose commit is here already are skipped, and so is a branch with a Ket
     write on its way (`Ket.GitSource.Write`, `pending` for less than `write_timeout_s`): that write records itself.
  2. Without a path prefix one `fetch` brings the whole missing history (`have` lines name what is here) and commits
     and tags are stored as they are, so the shas are the forge's. With one, each tip's subtree becomes a Ket commit
     (`Ket.Git.Mirror`, as linked remotes do) and tags are left out.
  3. The script directories of the new commits are built, then each branch moves (only from where it was before the
     listing: a Ket write that landed since stays) in its own transaction through
     `Ket.Git.Apply` (`forge: :follow`, effects `Ket.Scripts.GitDeploy`): a mapped env branch deploys exactly like a
     push to it, with the `auto_deploy` of its map entry. The actor is the member whose Ket write made the commit, else
     the one whose forge account merged or pushed it (`Ket.Forges.Identities`; a deploy waits when they may not write
     scripts here), else the one who set the source up; each needs `scripts:write` at that moment. Audit:
     `git_source.sync` as `system` on their behalf. Afterwards merged pull requests are settled
     (`Ket.GitSource.PullRequests.followed/2`) and the new commits checked (`Ket.GitSource.Checks`).
  4. A free branch or tag gone from the forge is deleted while it is still where the forge last had it; env branches,
     the default branch and refs that only stopped mapping are forgotten.

  A branch that failed (say its build) is tried again when it moves, on a manual sync, or by the poll after ten
  minutes. The `alert_after`th failed sync in a row sends `git_source.failing`, the next clean one `git_source.recovered`; a
  failure never touches what is deployed.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Actor, Error, Forges, Git, GitSource, Repo, Tenancy}
  alias Ket.Forges.Identities
  alias Ket.Git.{Apply, Client, Mirror, Object, ReceivePack}
  alias Ket.Git.Store, as: GitStore
  alias Ket.GitSource.{BranchMap, Checks, PullRequests, Push, Source, SourceRef, Write}
  alias Ket.Scripts.{GitDeploy, GitRemotes}

  @retry_failed_s 600
  @tag_chunk 500
  @index_timeout_ms 300_000

  @typedoc "A source with what talking to its forge takes."
  @type ctx :: %{
          source: Source.t(),
          project: map(),
          inst: map(),
          mod: module(),
          auth: Client.auth(),
          trigger: String.t()
        }

  @doc "The forge connection of `source`: its integration resolved and git credentials minted."
  @spec connect(Source.t(), String.t()) :: {:ok, ctx()} | {:error, Error.t()}
  def connect(%Source{} = s, trigger \\ "write") do
    with %{} = project <- Tenancy.get_project(s.project_id) || missing("the project is gone"),
         {:ok, inst, mod} <- Forges.install(s.integration_id),
         {:ok, auth} <- Forges.call(inst, fn -> mod.git_auth(inst) end) do
      {:ok, %{source: s, project: project, inst: inst, mod: mod, auth: auth, trigger: trigger}}
    end
  end

  defp missing(message), do: {:error, Error.new(:not_found, message)}

  @doc """
  The forge's refs (`Ket.Git.Client.remote_refs/3`), its failure explained, with Ket's own from just before (`locals`):
  `follow/3` moves a ref only from there, so a write that lands after the listing is never undone.
  """
  @spec refs(ctx()) :: {:ok, map()} | {:error, Error.t()}
  def refs(c) do
    locals = Map.new(GitStore.refs(GitDeploy.repo(c.source.project_id)), &{&1.name, &1})

    case Client.remote_refs(c.source.clone_url, c.auth, timeout: c.source.write_timeout_s * 1000) do
      {:ok, refs} -> {:ok, Map.put(refs, :locals, locals)}
      {:error, msg} -> {:error, Error.new(:connector_error, explain(c.source, msg))}
    end
  end

  @doc "A git client failure with what to do about it; `timeout` is the setting that limits the call."
  @spec explain(Source.t(), String.t(), :write_timeout_s | :fetch_timeout_s) :: String.t()
  def explain(s, msg, timeout \\ :write_timeout_s) do
    fix =
      cond do
        msg =~ "refused the credentials" ->
          "give the integration's token (or GitHub App) read and write access to the repository's contents"

        msg =~ "not found" ->
          "check the repository name, and that the integration's credentials can see it"

        msg =~ "MiB limit" ->
          "raise max_fetch_mib, or set path_prefix to the folder that holds scripts/"

        msg =~ ~r/timed out|took too long/ and timeout == :fetch_timeout_s ->
          "raise fetch_timeout_s, or set path_prefix to the folder that holds scripts/ (then Ket downloads no history)"

        msg =~ "timed out" ->
          "try again; if the forge often takes this long, raise write_timeout_s"

        true ->
          "Ket tries again by itself; git_source.sync tries now"
      end

    "#{s.repository}: #{msg}. #{String.capitalize(String.first(fix)) <> String.slice(fix, 1..-1//1)}."
  end

  # -- sync ---------------------------------------------------------------------------------------------------------

  @doc """
  Follows every mapped ref of `project_id`'s forge now. `{:ok, %{status, error, refs}}` with `status` `ok`, `error`
  (recorded on the source), `busy` (another sync or write holds the project) or `off` (not forge-primary).
  """
  @spec sync(String.t(), String.t()) :: {:ok, map()}
  def sync(project_id, trigger) do
    case locked(project_id, 0, fn -> run(GitSource.active(project_id), trigger) end) do
      :aborted -> {:ok, %{status: "busy", error: nil, refs: []}}
      res -> {:ok, res}
    end
  end

  @doc "Runs `fun` while no other sync of the project runs in the cluster; `:aborted` after `retries` waits."
  @spec locked(String.t(), non_neg_integer(), (-> result)) :: result | :aborted
        when result: term()
  def locked(project_id, retries, fun),
    do: :global.trans({{__MODULE__, project_id}, self()}, fun, [node() | Node.list()], retries)

  defp run(nil, _trigger), do: %{status: "off", error: nil, refs: []}

  defp run(s, trigger) do
    with {:ok, c} <- connect(s, trigger),
         {:ok, remote} <- refs(c),
         c = %{c | source: %{s | default_branch: remote.default || s.default_branch}},
         {:ok, results} <- follow(c, remote, nil) do
      res = finish(c.source, results, first_error(results), trigger)
      PullRequests.followed(s, results)
      res
    else
      {:error, %Error{message: msg}} -> finish(s, [], msg, trigger)
    end
  end

  defp first_error(results) do
    Enum.find_value(results, fn
      %{status: "ng", name: n, reason: why} -> "#{Path.relative_to(n, "refs/heads")}: #{why}"
      _ -> nil
    end)
  end

  @doc """
  Brings the forge refs named in `only` (all of them when nil, deletions included) here; `remote` is `refs/1`'s
  answer. The caller holds the project's lock (`locked/3`). One result per ref that changed, was skipped or failed.
  """
  @spec follow(ctx(), map(), [String.t()] | nil) :: {:ok, [map()]} | {:error, Error.t()}
  def follow(c, remote, only) do
    s = c.source
    repo = GitDeploy.repo(s.project_id)

    c =
      Map.merge(c, %{
        repo: repo,
        known:
          Map.new(Repo.all(from r in SourceRef, where: r.source_id == ^s.id), &{&1.name, &1}),
        locals: remote.locals,
        busy: if(only, do: MapSet.new(), else: busy(s))
      })

    with {:ok, actor} <- creator(c),
         :ok <- not_emptied(c, remote) do
      c = Map.put(c, :actor, actor)
      {changed, settled} = c |> items(remote, only) |> Enum.map(&state(c, &1)) |> split()
      gone = if only, do: [], else: gone(c, remote)

      brought = bring(c, changed)
      check(c, brought)

      {:ok, settled ++ brought ++ Enum.map(gone, &drop(c, &1))}
    end
  end

  # the first import brings what was there before Ket; a commit that failed before was reported then
  defp check(c, brought) do
    default = "refs/heads/" <> c.repo.default_branch

    for %{status: status} = m when status in ["ok", "ng"] <- brought,
        c.known != %{} and head?(m.name) and m.commit != nil,
        not match?(%{error: e, sha: sha} when is_binary(e) and is_binary(sha), c.known[m.name]) or
          c.known[m.name].sha != Object.hex(m.sha),
        do: Checks.enqueue_ref(c.source, m, here(c, m.local) || here(c, default))

    :ok
  end

  @doc "The actor syncs of `c.source` fall back to: who saved it last, their permissions counted now."
  @spec creator(ctx()) :: {:ok, Actor.t()} | {:error, Error.t()}
  def creator(c) do
    case GitRemotes.creator(c.source.created_by, c.project) do
      {:ok, actor} ->
        {:ok, actor}

      {:error, _} ->
        {:error,
         Error.new(
           :forbidden,
           "whoever set up this git source can no longer write scripts here: save it again (git_source.update) as a " <>
             "member with scripts:write"
         )}
    end
  end

  # an answer without branches after there were some reads like a broken forge, not like a wish to delete everything
  defp not_emptied(c, remote) do
    if remote.heads == %{} and Enum.any?(c.known, fn {n, _} -> head?(n) end),
      do:
        {:error,
         Error.new(
           :connector_error,
           "#{c.source.repository} lists no branches any more: Ket keeps its copy as it is. Push a branch, or point " <>
             "the git source at another repository"
         )},
      else: :ok
  end

  defp head?(name), do: String.starts_with?(name, "refs/heads/")

  # forge refs with a Ket write on its way
  defp busy(s) do
    since = DateTime.add(DateTime.utc_now(), -s.write_timeout_s)

    from(w in Write,
      where: w.source_id == ^s.id and w.status == :pending and w.updated_at > ^since,
      select: w.name
    )
    |> Repo.all()
    |> MapSet.new()
  end

  # -- what changed ---------------------------------------------------------------------------------------------------

  defp items(c, remote, only) do
    map = GitSource.branch_map(c.source, c.repo)

    heads =
      for {name, sha} <- remote.heads,
          String.valid?(name),
          {local, i, entry} <- [BranchMap.local(map, name)] do
        {{i, name},
         %{name: "refs/heads/" <> name, local: "refs/heads/" <> local, sha: sha, entry: entry}}
      end
      |> Enum.sort()
      |> Enum.map(&elem(&1, 1))
      # two forge branches on one local branch: the earlier entry, then the first by name, wins
      |> Enum.uniq_by(& &1.local)

    tags =
      if c.source.path_prefix == "",
        do:
          for(
            {name, sha} <- remote.tags,
            String.valid?(name),
            do: %{name: "refs/tags/" <> name, local: "refs/tags/" <> name, sha: sha, entry: %{}}
          ),
        else: []

    items = if only, do: Enum.filter(heads, &(&1.name in only)), else: heads ++ tags
    Enum.map(items, &Map.merge(&1, %{commit: nil, status: nil, reason: nil}))
  end

  defp state(c, m) do
    known = c.known[m.name]
    hex = Object.hex(m.sha)
    here = c.locals[m.local]

    cond do
      MapSet.member?(c.busy, m.name) ->
        %{m | status: "waiting", reason: "a write from Ket to this branch is on its way"}

      why = unusable(c, m.local) ->
        %{m | status: "skipped", reason: why}

      here != nil and up_to_date?(c, m, known, hex, here) ->
        m = %{m | status: "unchanged", commit: here.sha}
        if known == nil or known.error, do: remember(c, m)
        m

      failed_lately?(c, known, hex) ->
        %{m | status: "ng", reason: known.error}

      true ->
        m
    end
  end

  defp split(items), do: Enum.split_with(items, &is_nil(&1.status))

  defp up_to_date?(%{source: %{path_prefix: ""}}, m, _known, _hex, here), do: here.sha == m.sha

  defp up_to_date?(_c, _m, known, hex, here),
    do:
      known != nil and known.error == nil and known.sha == hex and
        known.commit == Object.hex(here.sha)

  defp failed_lately?(%{trigger: "poll"}, %SourceRef{error: e, sha: hex, synced_at: at}, hex)
       when is_binary(e),
       do: DateTime.diff(DateTime.utc_now(), at) < @retry_failed_s

  defp failed_lately?(_c, _known, _hex), do: false

  defp unusable(c, "refs/heads/env/" <> slug = local) do
    if not Map.has_key?(c.locals, local), do: "the project has no environment #{slug}"
  end

  defp unusable(_c, local) do
    if not Git.valid_ref_name?(local),
      do: "#{local} is not a name Ket can store (at most 100 bytes)"
  end

  # -- import -------------------------------------------------------------------------------------------------------

  defp bring(_c, []), do: []

  # tmp is a random private temp dir
  # sobelow_skip ["Traversal.FileModule"]
  defp bring(c, items) do
    tmp = Path.join(System.tmp_dir!(), "ket-source-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    try do
      case fetch(c, items, tmp) do
        {:ok, items} ->
          commits = for %{commit: sha, name: n} <- items, sha != nil, head?(n), do: sha
          _built = GitDeploy.prebuild(c.actor, c.project, commits)
          move_all(c, items)

        {:error, msg} ->
          Enum.map(
            items,
            &%{&1 | status: "ng", reason: explain(c.source, msg, :fetch_timeout_s)}
          )
      end
    after
      File.rm_rf(tmp)
    end
  end

  defp fetch(%{source: %{path_prefix: ""}} = c, items, tmp) do
    with {:ok, missing} <- pull(c, Enum.map(items, &{&1.name, &1.sha}), haves(c, items), tmp) do
      {:ok,
       for m <- items do
         if m.name in missing,
           do: %{m | status: "ng", reason: "the forge sent an incomplete history of it"},
           else: %{m | commit: m.sha}
       end}
    end
  end

  defp fetch(c, items, tmp) do
    s = c.source

    with {:ok, objects} <-
           Client.fetch(s.clone_url, c.auth, Enum.map(items, & &1.sha),
             tmp_dir: tmp,
             timeout: s.fetch_timeout_s * 1000
           ) do
      {:ok, Enum.map(items, &subtree(c, &1, objects))}
    end
  end

  @doc false
  # the commits here to name in a fetch of `items`, best first, since the client sends only some: where the moved refs
  # were, then branches, then tags
  def haves(%{known: known, locals: locals}, items) do
    names = for m <- items, n <- Enum.uniq([m.name, m.local]), do: n
    all = Enum.uniq(Map.keys(known) ++ Map.keys(locals))

    {heads, others} =
      all |> Enum.reject(&String.starts_with?(&1, "refs/ket/")) |> Enum.split_with(&head?/1)

    Enum.uniq(
      for n <- names ++ heads ++ others,
          sha <- [known_sha(known[n]), locals[n] && locals[n].sha],
          sha != nil,
          do: sha
    )
  end

  defp known_sha(%{sha: hex}) when is_binary(hex), do: Base.decode16!(hex, case: :lower)
  defp known_sha(_), do: nil

  defp subtree(c, m, objects) do
    here = c.locals[m.local]

    opts = %{
      prefix: c.source.path_prefix,
      parent: here && here.sha,
      url: c.source.web_url || c.source.clone_url
    }

    case Mirror.import(c.project.id, objects, m.sha, opts) do
      {:ok, commit} -> %{m | commit: commit}
      :unchanged -> %{m | commit: here.sha}
      {:error, msg} -> %{m | status: "ng", reason: msg}
    end
  end

  @doc """
  Fetches the history of forge commits `tips` (`[{ref name, sha}]`) that is not stored yet, given `haves`, and stores
  it as it is: `{:ok, names of refs whose history is incomplete}`.
  """
  @spec pull(ctx(), [{String.t(), Object.sha()}], [Object.sha()], String.t() | nil) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def pull(c, tips, haves, tmp \\ nil) do
    pid = c.project.id
    stored = GitStore.existing(pid, Enum.map(tips, &elem(&1, 1)))
    wanted = Enum.reject(tips, fn {_, sha} -> MapSet.member?(stored, sha) end)
    max = c.source.max_fetch_mib * 1024 * 1024
    timeout = c.source.fetch_timeout_s * 1000

    if wanted == [] do
      {:ok, []}
    else
      have = GitStore.existing(pid, haves)

      with {:ok, pack} <-
             Client.fetch_pack(
               c.source.clone_url,
               c.auth,
               Enum.map(wanted, &elem(&1, 1)),
               Enum.filter(haves, &MapSet.member?(have, &1)),
               max_pack: max,
               timeout: timeout
             ),
           {:ok, %{missing: missing}} <-
             ReceivePack.ingest(
               pid,
               %{
                 commands: for({n, sha} <- wanted, do: %{old: nil, new: sha, name: n}),
                 pack: pack
               },
               tmp_dir: tmp,
               max_objects: 5_000_000,
               max_inflated_bytes: max * 10,
               deadline: System.monotonic_time(:millisecond) + max(timeout, @index_timeout_ms)
             ) do
        {:ok, missing}
      end
    end
  end

  # branches one by one (each may deploy); tags have no effects, so they share transactions
  defp move_all(c, items) do
    {tags, heads} = Enum.split_with(items, &(not head?(&1.name)))

    Enum.map(heads, &hd(move(c, [&1]))) ++
      (tags |> Enum.chunk_every(@tag_chunk) |> Enum.flat_map(&move(c, &1)))
  end

  defp move(c, items) do
    {ready, failed} = Enum.split_with(items, &(&1.commit != nil))
    for m <- failed, do: remember(c, m)
    failed ++ if(ready == [], do: [], else: moved(c, ready))
  end

  defp moved(c, ready) do
    updates = for m <- ready, do: %{name: m.local, old: here(c, m.local), new: m.commit}
    {actor, held} = writer(c, hd(ready))

    tx =
      Repo.transact_write(fn ->
        with {:ok, results} <-
               Apply.ref_update(actor, c.project, updates,
                 via: :remote,
                 effects: GitDeploy,
                 forge: :follow,
                 options: Map.merge(options(c, hd(ready)), held)
               ) do
          {:ok,
           for {m, res} <- Enum.zip(ready, results) do
             res = raced(res)
             m = Map.merge(m, Map.take(res, [:status, :reason, :messages, :deploy_request_id]))
             if m.status != "waiting", do: remember(c, m)
             if m.status == "ok" and head?(m.name), do: audit(c, actor, m, res)
             m
           end}
        end
      end)

    case tx do
      {:ok, done} ->
        done

      {:error, %Error{message: msg}} ->
        for m <- ready do
          m = %{m | status: "ng", reason: msg}
          remember(c, m)
          m
        end
    end
  end

  defp here(c, ref), do: c.locals[ref] && c.locals[ref].sha

  # Ket's ref left where it was when the forge was listed: a write landed since, so the listing is out of date
  defp raced(%{status: "ng", reason: "ref changed, fetch and retry"} = r),
    do: %{
      r
      | status: "waiting",
        reason: "a write from Ket landed meanwhile: the next sync looks again"
    }

  defp raced(r), do: r

  # `{actor, options}`: the member whose write made this commit, when Ket pushed it but could not record it (14 §7.3);
  # else the member the forge account is that merged or pushed it, whose deploy waits when they may not write scripts
  # shortcut: an account that is no member acts as whoever set the source up, as before they pushed to Ket itself
  defp writer(c, m) do
    q =
      from w in Write,
        where: w.source_id == ^c.source.id and w.forge_sha == ^Object.hex(m.sha),
        order_by: [desc: w.inserted_at],
        limit: 1

    with %Write{actor_id: id} = w <- Repo.one(q),
         {:ok, actor} <- GitRemotes.creator(id, c.project) do
      if w.status == :pending, do: Repo.update!(Ecto.Changeset.change(w, status: :done))
      {actor, %{}}
    else
      _ -> pushed_by(c, m)
    end
  end

  defp pushed_by(c, m) do
    hex = Object.hex(m.sha)

    member =
      case head?(m.name) && (PullRequests.merger(c.source, hex) || pusher(c, m, hex)) do
        {:member, id} -> id
        {:user, user} -> member(c, user)
        _ -> nil
      end

    with id when is_binary(id) <- member,
         {:ok, actor} <- GitRemotes.creator(id, c.project) do
      {actor, %{}}
    else
      nil -> {c.actor, %{}}
      {:error, _} -> {c.actor, %{hold: "whoever pushed it lacks scripts:write"}}
    end
  end

  defp pusher(c, m, hex) do
    branch = String.replace_prefix(m.name, "refs/heads/", "")

    case Repo.get_by(Push, source_id: c.source.id, branch: branch, sha: hex) do
      %Push{pusher: %{"id" => id, "login" => login}} -> {:user, %{id: id, login: login}}
      nil -> nil
    end
  end

  defp member(c, user) do
    org = c.project.org_id
    Identities.resolve(org, c.inst, c.mod, [user], c.source.match_email)[user.id]
  end

  @doc false
  # the push options of an update of `m` (`entry`: its branch map entry, `sha`)
  def options(c, m) do
    mode = m.entry["auto_deploy"] || "stable"

    %{
      message: "sync #{c.source.repository}@#{binary_part(Object.hex(m.sha), 0, 12)}",
      auto_deploy: mode,
      canary: if(mode == "canary", do: m.entry["canary_percent"] || 10)
    }
  end

  @doc "Records what forge ref `m.name` is here (`sha`, `commit`), or `m.reason` when bringing it here failed."
  @spec remember(ctx() | %{source: Source.t()}, map()) :: :ok
  def remember(c, m) do
    row = %{
      source_id: c.source.id,
      name: m.name,
      local: m.local,
      sha: m.sha && Object.hex(m.sha),
      commit: m.commit && Object.hex(m.commit),
      error: if(m.status == "ng", do: String.replace_invalid(m.reason || "failed")),
      synced_at: DateTime.utc_now()
    }

    # a failure keeps the commit that is still here
    fields = if row.error && row.commit == nil, do: [:commit], else: []

    Repo.insert_all(SourceRef, [row],
      on_conflict: {:replace, [:local, :sha, :commit, :error, :synced_at] -- fields},
      conflict_target: [:source_id, :name]
    )

    :ok
  end

  # -- refs gone from the forge ---------------------------------------------------------------------------------------

  defp gone(c, remote) do
    map = GitSource.branch_map(c.source, c.repo)

    for {name, known} <- c.known,
        not MapSet.member?(c.busy, name),
        verdict = gone?(c, name, known, remote, map),
        do: {verdict, known}
  end

  defp gone?(c, "refs/heads/" <> b, known, remote, map) do
    cond do
      Map.has_key?(remote.heads, b) ->
        if not maps_to?(map, b, known.local), do: :forget

      Git.env_slug(known.local) || known.local == "refs/heads/" <> c.repo.default_branch ->
        :forget

      true ->
        still_there(c, known)
    end
  end

  defp gone?(c, "refs/tags/" <> t, known, remote, _map),
    do: if(not Map.has_key?(remote.tags, t), do: still_there(c, known))

  defp maps_to?(map, b, ref) do
    case BranchMap.local(map, b) do
      {local, _, _} -> "refs/heads/" <> local == ref
      nil -> false
    end
  end

  defp still_there(c, known) do
    here = c.locals[known.local]
    if here && Object.hex(here.sha) == known.commit, do: :delete, else: :forget
  end

  defp drop(c, {verdict, known}) do
    {:ok, sha} = Object.from_hex(known.sha || Object.hex(Object.zero()))
    m = %{name: known.name, local: known.local, sha: sha, commit: nil, entry: %{}}

    res =
      if verdict == :delete,
        do: Repo.transact_write(fn -> delete(c, known.local) end),
        else: {:ok, [%{status: "forgotten", reason: nil}]}

    case res do
      {:ok, [%{status: status, reason: why}]} when status in ["ng", "waiting"] ->
        Map.merge(m, %{status: status, reason: why})

      {:error, %Error{message: why}} ->
        Map.merge(m, %{status: "ng", reason: why})

      {:ok, [%{status: status}]} ->
        Repo.delete_all(
          from r in SourceRef, where: r.source_id == ^c.source.id and r.name == ^known.name
        )

        Map.merge(m, %{status: if(status == "ok", do: "deleted", else: status), reason: nil})
    end
  end

  defp delete(c, ref) do
    update = %{name: ref, old: here(c, ref), new: nil}
    opts = [via: :remote, effects: GitDeploy, forge: :follow]
    with {:ok, [r]} <- Apply.ref_update(c.actor, c.project, [update], opts), do: {:ok, [raced(r)]}
  end

  # -- records ------------------------------------------------------------------------------------------------------

  defp audit(c, actor, m, res) do
    {:ok, _} =
      Ket.Audit.record(%{
        org_id: c.project.org_id,
        project_id: c.project.id,
        actor_kind: "system",
        actor_id: "system",
        on_behalf_of: actor.id,
        op: "git_source.sync",
        resource_type: "git_sources",
        resource_id: c.source.id,
        changes: %{
          ref: [res.old, res.new],
          forge_sha: [nil, Object.hex(m.sha)],
          deploy_request_id: [nil, res.deploy_request_id]
        }
      })
  end

  defp finish(s, results, error, trigger) do
    error = error && error |> String.replace_invalid() |> String.slice(0, 2000)
    before = s.failures
    failures = if error, do: before + 1, else: 0

    # `s` was read when the sync began: a settings change made meanwhile stays
    {n, _} =
      Repo.update_all(from(x in Source, where: x.id == ^s.id),
        set: [
          status: if(error, do: :error, else: :ok),
          last_error: error,
          failures: failures,
          last_trigger: trigger,
          last_sync_at: DateTime.utc_now(),
          default_branch: s.default_branch
        ]
      )

    if n == 1, do: alert(s, before, failures, error)
    GitSource.prune(s)
    %{status: if(error, do: "error", else: "ok"), error: error, refs: results}
  end

  defp alert(s, before, failures, error) do
    type =
      cond do
        before < s.alert_after and failures >= s.alert_after -> "git_source.failing"
        before >= s.alert_after and failures == 0 -> "git_source.recovered"
        true -> nil
      end

    if type do
      if error, do: Logger.warning("git source #{s.id} failing (#{failures} syncs): #{error}")

      GitSource.notify(s, type, %Actor{kind: :system, id: "system"}, %{
        failures: failures,
        error: error
      })
    end
  end
end
