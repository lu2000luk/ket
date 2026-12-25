defmodule Ket.GitSource.Migration do
  @moduledoc """
  Moving a project between Ket's repository and one on a forge, history included (`git_migrations`, `gmg_`, 14 §7.6).
  No commit gets another id in either direction, so nothing deploys again.

  `survey/2` looks without changing anything: what a move would send, and the `blockers` that keep it from starting.
  `start/4` stores the move and queues `Ket.GitSource.Jobs.Migrate`; `run/1` is that job. `steps` is its progress
  (`%{"key", "status", "detail"}`).

  To the forge (the repository there is empty, or holds nothing but what Ket has):

    1. `check`: the survey again.
    2. `push`: Ket's writes are frozen (`git_repos.frozen_until`, `423 migrating`), then every branch and tag goes over
       with its history, `Ket.Git.Client.push/5` in batches. A rerun sends only what is missing.
    3. `default_branch` and `webhook`: settings of the repository there. A token that may not change them is a warning.
    4. `switch`: in one transaction, if Ket's refs still are what was pushed (a rollback does not wait for a freeze; then
       2 again), the project becomes forge-primary and the freeze ends.
    5. `protection`, only when asked for, since Ket itself could not push afterwards.

  To Ket: `fetch` follows the forge a last time under the freeze, `switch` makes Ket's repository the primary, closes
  the pull requests here and optionally keeps the forge as a linked remote on `mirror/*` branches.

  The freeze is a lease renewed before every long request. A run whose node died holds nothing after it, and `reap/1`
  (every minute) ends it. Every write of a run asks for `status` `running`: one that was ended stops there. Until the
  switch the project works as before, so a failed run is simply started again; after it a move counts as done.
  """
  use Ket.ID.Schema, prefix: "gmg"

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Error, Forges, GitSource, Integrations, Repo, Tenancy, Webhooks}
  alias Ket.Git.{Client, Object, Ref, Remote, Remotes, UploadPack, Walk}
  alias Ket.Git.Store, as: GitStore
  alias Ket.GitSource.{BranchMap, Follow, Jobs, PullRequest, Source, Write}
  alias Ket.Scripts.{DeployRequest, GitDeploy, GitRemotes}

  @type t :: %__MODULE__{}

  @rounds 5
  @batch 50
  # what a step needs besides its longest request
  @lease_margin_s 120
  @queue_lease_s 3_600
  @aside "before-ket"

  schema "git_migrations" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :direction, Ecto.Enum, values: [:to_forge, :to_ket]
    field :status, Ecto.Enum, values: [:queued, :running, :done, :failed], default: :queued
    field :repository, :string
    field :params, Ket.Types.JSON, default: %{}
    field :steps, Ket.Types.JSON, default: []
    field :refs_done, :integer, default: 0
    field :refs_total, :integer, default: 0
    field :error, :string
    field :lease_until, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :created_by, :string
    timestamps()
  end

  @doc "The project's last move, or nil."
  @spec latest(String.t()) :: t() | nil
  def latest(project_id) do
    Repo.one(
      from m in __MODULE__,
        where: m.project_id == ^project_id,
        order_by: [desc: m.inserted_at, desc: m.id],
        limit: 1
    )
  end

  # -- the look before -----------------------------------------------------------------------------------------------

  @typedoc """
  What a move would do. `refs`: `%{ref, forge, sha, status}` with `status` `create`, `update`, `same` or `unmapped`;
  `aside`: the branch that takes the commit in the way (`force_into_empty_branches`); `blockers`:
  `%{reason, message}`.
  """
  @type survey :: map()

  @doc """
  Looks at a move of `target`'s project in `direction` with `params` (string keys): `{:ok, survey}`, or why the forge
  or the parameters make even that impossible. Network, so outside a transaction.
  """
  @spec survey(map(), :to_forge | :to_ket, map()) :: {:ok, survey()} | {:error, Error.t()}
  def survey(target, :to_forge, params) do
    old = GitSource.get(target.project_id)

    with :ok <- not_there(old),
         {:ok, fields} <- GitSource.prepare(target, attrs(target, params, old)),
         fields = Map.put(fields, :branch_map, branch_map(fields, old)),
         source =
           struct(
             old || %Source{project_id: target.project_id},
             Map.put(fields, :created_by, nil)
           ),
         {:ok, c} <- Follow.connect(source),
         {:ok, remote} <- Follow.refs(c) do
      repo = GitDeploy.repo(target.project_id)
      items = items(repo, source.branch_map, remote)
      {items, aside, foreign} = in_the_way(c, items, remote, params)
      send = Enum.filter(items, &(&1.status in ["create", "update"]))

      {:ok,
       %{
         ctx: Map.merge(c, %{repo: repo, remote: remote}),
         fields: fields,
         refs: items,
         aside: aside,
         objects: MapSet.size(missing(target.project_id, send, remote)),
         protection: protection(target.project_id, source.branch_map),
         blockers: pending(target.project_id) ++ unmapped(items, source) ++ foreign
       }}
    end
  end

  def survey(target, :to_ket, params) do
    with {:ok, s} <- GitSource.fetch_active(target.project_id),
         {:ok, c} <- Follow.connect(s),
         {:ok, remote} <- Follow.refs(c) do
      repo = GitDeploy.repo(target.project_id)
      map = GitSource.branch_map(s, repo)

      refs =
        for {name, sha} <- Enum.sort(remote.heads),
            {local, _, _} <- [BranchMap.local(map, name)] do
          ref = "refs/heads/" <> local
          %{ref: ref, forge: name, sha: sha, at: nil, status: status(remote.locals[ref], sha)}
        end

      {:ok,
       %{
         ctx: Map.merge(c, %{repo: repo, remote: remote}),
         fields: %{},
         refs: refs,
         aside: nil,
         objects: nil,
         protection: [],
         blockers: pending(target.project_id) ++ mirror_blockers(target.project_id, params)
       }}
    end
  end

  defp status(nil, _sha), do: "create"
  defp status(%{sha: sha}, sha), do: "same"
  defp status(_here, _sha), do: "update"

  defp not_there(%Source{mode: :forge} = s),
    do:
      {:error,
       Error.new(
         :conflict,
         "the project's primary repository is #{s.repository} already. To move to another one, go back to Ket first " <>
           "(git_source.migrate_to_ket)",
         %{reason: "already_there"}
       )}

  defp not_there(_old), do: :ok

  defp attrs(target, params, old) do
    # only a whole repository keeps its commit ids
    base = %{
      mode: "forge",
      integration: params["integration"],
      repository: params["repository"],
      path_prefix: ""
    }

    case params["branch_map"] || carried(target, params, old) do
      nil -> base
      map -> Map.put(base, :branch_map, map)
    end
  end

  # the map in force is written down: whatever branch the forge calls its default, main stays main
  defp branch_map(fields, old) do
    case fields[:branch_map] || (old && old.branch_map) || [] do
      [] -> [%{"forge" => "env/*", "env" => "$1"}, %{"forge" => "*", "local" => "$1"}]
      map -> map
    end
  end

  # a linked remote of the chosen repository says which branch is what already
  defp carried(_target, _params, %Source{branch_map: [_ | _]}), do: nil

  defp carried(target, params, _old) do
    links = Repo.all(from r in Remote, where: r.project_id == ^target.project_id)
    repository = String.downcase(params["repository"] || "")

    with true <- repository != "",
         %Remote{path_prefix: ""} = r <- Enum.find(links, &(repository_of(&1.url) == repository)) do
      Enum.map(r.branch_map, &entry(&1, r)) ++
        [%{"forge" => "env/*", "env" => "$1"}, %{"forge" => "*", "local" => "$1"}]
    else
      _ -> nil
    end
  end

  defp repository_of(url) do
    path = URI.parse(url).path || ""
    path |> String.trim("/") |> String.replace_suffix(".git", "") |> String.downcase()
  end

  defp entry(%{"remote" => remote, "local" => "env/" <> slug}, r) do
    e = %{"forge" => remote, "env" => slug, "auto_deploy" => to_string(r.auto_deploy)}
    if r.auto_deploy == :canary, do: Map.put(e, "canary_percent", r.canary_percent), else: e
  end

  defp entry(%{"remote" => remote, "local" => local}, _r),
    do: %{"forge" => remote, "local" => local}

  # Ket's branches and tags with where they go; `at`: what the forge has there
  defp items(repo, map, remote) do
    default = "refs/heads/" <> repo.default_branch

    for r <- GitStore.refs(repo), not String.starts_with?(r.name, "refs/ket/") do
      {forge, at} = destination(r.name, map, remote)

      status =
        cond do
          forge == nil -> "unmapped"
          at == nil -> "create"
          at == r.sha -> "same"
          true -> "update"
        end

      %{ref: r.name, forge: forge, sha: r.sha, at: at, status: status}
    end
    # some forges make the first branch they get the default one
    |> Enum.sort_by(&{&1.ref != default, &1.ref})
  end

  defp destination("refs/heads/" <> branch, map, remote) do
    case BranchMap.forge(map, branch) do
      nil -> {nil, nil}
      forge -> {forge, remote.heads[forge]}
    end
  end

  defp destination("refs/tags/" <> tag = ref, _map, remote), do: {ref, remote.tags[tag]}

  defp ref_of(%{forge: "refs/tags/" <> _ = ref}), do: ref
  defp ref_of(%{forge: branch}), do: "refs/heads/" <> branch

  # Everything on the forge must be Ket's own (a rerun, a push mirror) for a push to lose nothing there. A lone first
  # commit (a README made with the repository) moves aside when that was asked for.
  defp in_the_way(c, items, remote, params) do
    pid = c.project.id
    theirs = Map.values(remote.heads) ++ Map.values(remote.tags)
    known = GitStore.existing(pid, theirs)
    load = &GitStore.bodies(pid, &1)

    behind? = fn i ->
      MapSet.member?(known, i.at) and not String.starts_with?(i.ref, "refs/tags/") and
        Walk.ancestor?(load, i.at, i.sha)
    end

    changed = for i <- items, i.status == "update", not behind?.(i), do: ref_of(i)

    make_room(c, items, Enum.sort(Enum.uniq(changed ++ unknown(remote, known))), remote, params)
  end

  defp unknown(remote, known) do
    for {kind, refs} <- [{"refs/heads/", remote.heads}, {"refs/tags/", remote.tags}],
        {name, sha} <- refs,
        not MapSet.member?(known, sha),
        do: kind <> name
  end

  defp make_room(c, items, foreign, remote, params) do
    cond do
      foreign == [] ->
        {items, nil, []}

      params["force_into_empty_branches"] && initial?(c, foreign -- kept(foreign, remote), remote) ->
        kept = kept(foreign, remote)
        [ref] = foreign -- kept
        {items, if(kept == [], do: aside(ref, items, remote)), []}

      true ->
        first? = initial?(c, foreign -- kept(foreign, remote), remote)
        {items, nil, [not_empty(c.source, foreign, first?)]}
    end
  end

  # what a move that stopped halfway put aside already: the commit in the way, on a branch of Ket's making
  defp kept(foreign, remote) do
    sha = &remote.heads[String.replace_prefix(&1, "refs/heads/", "")]

    for "refs/heads/" <> @aside <> _ = ref <- foreign,
        Enum.any?(foreign, &(&1 != ref and sha.(&1) == sha.(ref))),
        do: ref
  end

  defp initial?(c, ["refs/heads/" <> branch], remote) do
    sha = remote.heads[branch]
    timeout = c.source.fetch_timeout_s * 1000

    with {:ok, objects} <- Client.fetch(c.source.clone_url, c.auth, [sha], timeout: timeout),
         %{type: :commit, body: body} <- objects[sha],
         {:ok, %{parents: []}} <- Object.parse_commit(body) do
      true
    else
      _ -> false
    end
  end

  defp initial?(_c, _foreign, _remote), do: false

  # it only has to move when one of Ket's branches wants its place
  defp aside(ref, items, remote) do
    if Enum.any?(items, &(&1.forge != nil and ref_of(&1) == ref)) do
      taken = for i <- items, i.forge, do: i.forge

      names =
        Stream.concat(
          [@aside],
          Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{@aside}-#{&1}")
        )

      %{
        from: String.replace_prefix(ref, "refs/heads/", ""),
        to: Enum.find(names, &(&1 not in taken)),
        sha: remote.heads[String.replace_prefix(ref, "refs/heads/", "")]
      }
    end
  end

  defp not_empty(s, foreign, initial?) do
    names = Enum.map_join(Enum.take(foreign, 5), ", ", &short/1)
    more = if length(foreign) > 5, do: " and #{length(foreign) - 5} more", else: ""

    fix =
      if initial?,
        do:
          "It is a single first commit: set force_into_empty_branches to move it to a branch of its own",
        else:
          "Use an empty repository, or follow this one as it is with git_source.update (its branches win there)"

    %{
      reason: if(initial?, do: "first_commit", else: "not_empty"),
      message: "#{s.repository} holds commits Ket does not have (#{names}#{more}). #{fix}."
    }
  end

  defp short(ref),
    do:
      ref
      |> String.replace_prefix("refs/heads/", "")
      |> String.replace_prefix("refs/tags/", "tag ")

  defp unmapped(items, _s) do
    case for(%{status: "unmapped", ref: "refs/heads/" <> b} <- items, do: b) do
      [] ->
        []

      names ->
        [
          %{
            reason: "unmapped_branch",
            message:
              "no entry of branch_map gives #{Enum.join(Enum.take(names, 5), ", ")} a branch on the forge. Add one, " <>
                "or delete the branch in Ket."
          }
        ]
    end
  end

  # a request shows commits and an approval of the repository it was made in
  defp pending(project_id) do
    ids = for e <- Tenancy.list_environments(project_id), do: e.id

    n =
      Repo.aggregate(
        from(d in DeployRequest, where: d.env_id in ^ids and d.status == :pending),
        :count
      )

    if n == 0,
      do: [],
      else: [
        %{
          reason: "pending_deploy_requests",
          message:
            "#{n} deploy #{if n == 1, do: "request waits", else: "requests wait"} for a decision. Approve or reject " <>
              "#{if n == 1, do: "it", else: "them"} first (deploy_requests.list)."
        }
      ]
  end

  defp mirror_blockers(project_id, %{"keep_as_mirror" => true}) do
    taken =
      for "refs/heads/mirror/" <> b <-
            Enum.map(GitStore.refs(GitDeploy.repo(project_id)), & &1.name),
          do: b

    if taken == [],
      do: [],
      else: [
        %{
          reason: "mirror_taken",
          message:
            "the mirror goes to branches named mirror/<branch>, and Ket has #{length(taken)} already. Rename or " <>
              "delete them, or leave keep_as_mirror out."
        }
      ]
  end

  defp mirror_blockers(_project_id, _params), do: []

  # what each environment's branch should be protected with on the forge
  defp protection(project_id, map) do
    for env <- Tenancy.list_environments(project_id),
        branch = BranchMap.forge(map, "env/" <> env.slug),
        do: %{env: env.slug, branch: branch, review: GitDeploy.protected?(env)}
  end

  defp missing(_pid, [], _remote), do: MapSet.new()

  defp missing(pid, items, remote) do
    common = GitStore.existing(pid, Map.values(remote.heads) ++ Map.values(remote.tags))
    load = &GitStore.bodies(pid, &1)
    Walk.plan(load, Enum.map(items, & &1.sha), MapSet.to_list(common), [], nil).send
  end

  # -- starting ------------------------------------------------------------------------------------------------------

  @doc """
  Stores a move `survey/3` found no blockers for and queues it, in the caller's transaction. `{:error, conflict}`
  while another one of the project is not over.
  """
  @spec start(Ket.Actor.t(), map(), :to_forge | :to_ket, map(), String.t()) ::
          {:ok, t()} | {:error, Error.t()}
  def start(actor, target, direction, params, repository) do
    keys =
      if direction == :to_forge,
        do:
          ~w(check push default_branch webhook switch) ++
            if(params["apply_protection"], do: ["protection"], else: []),
        else: ~w(check fetch switch)

    row = %__MODULE__{
      project_id: target.project_id,
      direction: direction,
      repository: repository,
      params: params,
      steps: for(k <- keys, do: %{"key" => k, "status" => "pending", "detail" => nil}),
      lease_until: in_seconds(@queue_lease_s),
      created_by: actor.id
    }

    # one move at a time: the partial unique index decides, by the name each database gives it
    row
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint(:project_id)
    |> Ecto.Changeset.unique_constraint(:project_id, name: :git_migrations_running_index)
    |> Repo.insert()
    |> case do
      {:ok, m} ->
        if Oban.whereis(Oban),
          do: {:ok, _} = Oban.insert(Jobs.Migrate.new(%{migration: m.id}))

        {:ok, m}

      {:error, _} ->
        {:error,
         Error.new(
           :conflict,
           "a migration of this project is running already (git_source.migration_status)",
           %{reason: "migrating"}
         )}
    end
  end

  @doc "The refusal of a move with `blockers`."
  @spec refused([map()]) :: Error.t()
  def refused([first | _] = blockers),
    do:
      Error.new(:conflict, Enum.map_join(blockers, " ", &sentence(&1.message)), %{
        reason: first.reason,
        blockers: blockers
      })

  # a repository's name at the front (acme/app) stays as it is
  defp sentence(text), do: Regex.replace(~r/^[a-z]+(?= )/, text, &String.capitalize/1)

  # -- running -------------------------------------------------------------------------------------------------------

  @doc "Runs move `id` (the job). Failures end in the row, never in a frozen project."
  @spec run(String.t()) :: :ok
  def run(id) do
    q = from m in __MODULE__, where: m.id == ^id and m.status == :queued

    case Repo.update_all(q, set: [status: :running, lease_until: in_seconds(@lease_margin_s)]) do
      {1, _} -> id |> then(&Repo.get!(__MODULE__, &1)) |> guarded()
      _ -> :ok
    end
  end

  defp guarded(m) do
    result =
      try do
        with {:ok, m} <- move(m), do: finish(m)
      catch
        :throw, :ended ->
          Logger.warning("git migration #{m.id} was ended while it ran: this run stops")
          :ok

        kind, reason ->
          Logger.error(
            "git migration #{m.id}: " <> Exception.format(kind, reason, __STACKTRACE__)
          )

          {:error,
           Error.new(
             :internal,
             "Ket hit an error of its own. Start again; the server log has it under #{m.id}"
           )}
      end

    with {:error, %Error{message: msg}} <- result,
         do: fail(from(x in __MODULE__, where: x.id == ^m.id and x.status == :running), msg)
  end

  defp move(m) do
    project = Tenancy.get_project(m.project_id)
    target = %{org_id: project.org_id, project_id: project.id}

    with {:ok, actor} <- actor(m, project),
         m = m |> renew(GitSource.get(m.project_id) || %Source{}) |> step("check", "running"),
         {:ok, sv} <- survey(target, m.direction, m.params),
         :ok <- clear(sv) do
      go(step(m, "check", "done"), target, actor, sv)
    end
  end

  defp actor(m, project) do
    with {:error, why} <- GitRemotes.creator(m.created_by, project),
         do: {:error, Error.new(:forbidden, "#{m.created_by} started it, and #{why}")}
  end

  defp clear(%{blockers: []}), do: :ok
  defp clear(%{blockers: blockers}), do: {:error, refused(blockers)}

  defp go(%{direction: :to_forge} = m, target, actor, sv) do
    with {:ok, m, sv} <- push(m, target, sv, @rounds),
         s = sv.ctx.source,
         m = m |> freeze(s) |> setup("default_branch", fn -> default_branch(sv) end),
         m = m |> freeze(s) |> setup("webhook", fn -> webhook(target, sv) end),
         {:ok, m, sv} <- switch(m, target, actor, sv, @rounds) do
      {:ok, if(m.params["apply_protection"], do: protect(m, sv), else: m)}
    end
  end

  defp go(%{direction: :to_ket} = m, target, actor, sv) do
    s = sv.ctx.source

    with {:ok, m} <- fetch(m, s, System.monotonic_time(:second) + s.write_timeout_s + 5),
         do: back(m, target, actor, s)
  end

  # -- to the forge

  defp push(m, _target, _sv, 0), do: {:error, moving(m)}

  defp push(m, target, sv, rounds) do
    s = sv.ctx.source
    m = m |> step("push", "running") |> freeze(s)
    # the refs as they are now that nothing moves them
    repo = sv.ctx.repo
    items = items(repo, s.branch_map, sv.ctx.remote)
    sv = %{sv | refs: for(i <- items, i.forge, do: i)}
    todo = Enum.filter(sv.refs, &(&1.status in ["create", "update"]))
    m = update(m, refs_total: length(sv.refs), refs_done: length(sv.refs) - length(todo))

    case batches(m, sv, todo) do
      {:ok, m} ->
        n = length(sv.refs)

        {:ok,
         step(m, "push", "done", "#{n} #{if n == 1, do: "branch", else: "branches and tags"}"),
         sv}

      # an answer that never came, or somebody else pushed: what the forge has now decides
      {:again, _why} when rounds > 1 ->
        m = freeze(m, s)

        with {:ok, again} <- survey(target, :to_forge, m.params),
             :ok <- clear(again),
             do: push(m, target, again, rounds - 1)

      {:again, why} ->
        {:error, why}

      {:error, _} = e ->
        e
    end
  end

  defp batches(m, sv, todo) do
    todo
    |> Enum.chunk_every(@batch)
    |> Enum.reduce_while({:ok, m, sv.ctx.remote, sv.aside}, fn batch, {:ok, m, remote, aside} ->
      m = freeze(m, sv.ctx.source)

      case send_batch(m, sv.ctx, batch, remote, aside) do
        :ok ->
          m = update(m, refs_done: m.refs_done + length(batch))
          {:cont, {:ok, m, pushed(remote, batch), nil}}

        other ->
          {:halt, other}
      end
    end)
    |> case do
      {:ok, m, _remote, _aside} -> {:ok, m}
      other -> other
    end
  end

  defp pushed(remote, batch),
    do: %{remote | heads: Map.merge(remote.heads, Map.new(batch, &{&1.ref, &1.sha}))}

  # shortcut: a batch is one pack held in memory (the client streams no body); split a branch's history over several
  # pushes when a project's repository outgrows that
  defp send_batch(m, c, batch, remote, aside) do
    pid = c.project.id
    pack = batch |> then(&missing(pid, &1, remote)) |> UploadPack.pack(pid) |> Enum.to_list()

    moved =
      if aside, do: [%{name: "refs/heads/" <> aside.to, old: nil, new: aside.sha}], else: []

    commands = moved ++ for(i <- batch, do: %{name: ref_of(i), old: i.at, new: i.sha})

    case Client.push(c.source.clone_url, c.auth, commands, pack,
           timeout: c.source.fetch_timeout_s * 1000
         ) do
      {:ok, _} ->
        :ok

      {:stale, _} ->
        {:again,
         Error.new(
           :conflict,
           "somebody else keeps pushing to #{c.source.repository}. Start again when they are done"
         )}

      {:rejected, reason, lines} ->
        {:error, rejected(c.source, reason, lines)}

      {:error, msg} ->
        if msg =~ "atomic pushes" and length(commands) > 1,
          do: one_by_one(m, c, batch, remote, aside),
          else: {:again, push_error(c.source, msg)}
    end
  end

  # a server without atomic pushes takes one ref per push, the aside branch before the one that takes its place
  defp one_by_one(m, c, batch, remote, aside) do
    first =
      if aside,
        do: only(c, %{name: "refs/heads/" <> aside.to, old: nil, new: aside.sha}),
        else: :ok

    Enum.reduce_while(batch, {first, remote}, fn
      i, {:ok, remote} ->
        freeze(m, c.source)
        {:cont, {send_batch(m, c, [i], remote, nil), pushed(remote, [i])}}

      _i, stop ->
        {:halt, stop}
    end)
    |> elem(0)
  end

  defp only(c, command) do
    pack = Enum.to_list(UploadPack.pack(MapSet.new(), c.project.id))

    case Client.push(c.source.clone_url, c.auth, [command], pack,
           timeout: c.source.fetch_timeout_s * 1000
         ) do
      {:ok, _} -> :ok
      {:stale, _} -> :ok
      {:rejected, reason, lines} -> {:error, rejected(c.source, reason, lines)}
      {:error, msg} -> {:again, push_error(c.source, msg)}
    end
  end

  defp rejected(s, reason, lines) do
    said = String.trim(lines)
    said = if said == "", do: reason, else: "#{reason} (#{String.slice(said, 0, 600)})"

    Error.new(
      :conflict,
      "#{s.repository} refused the push: #{said}. Change that rule on the forge, or let Ket's App or token bypass " <>
        "it, then start again: what arrived already is not sent twice",
      %{reason: "forge_rejected"}
    )
  end

  defp push_error(s, msg) do
    fix =
      cond do
        msg =~ "refused the credentials" ->
          "Give the integration's token (or GitHub App) write access to the repository's contents"

        msg =~ ~r/timed out|took too long/ ->
          "Raise fetch_timeout_s (git_source.update)"

        true ->
          "Check that the forge is up"
      end

    Error.new(
      :connector_error,
      "#{s.repository}: #{msg}. #{fix}, then start again: what arrived already is not sent twice"
    )
  end

  defp moving(m),
    do:
      Error.new(
        :conflict,
        "Ket's branches kept moving while they were copied to #{m.repository}: something deploys or rolls back without " <>
          "a pause. Start again when that is over"
      )

  # a setting of the forge the token may not change is said, never fatal
  defp setup(m, key, fun) do
    m = step(m, key, "running")

    case fun.() do
      {:ok, detail} -> step(m, key, "done", detail)
      {:skip, detail} -> step(m, key, "skipped", detail)
      {:error, %Error{message: msg}} -> step(m, key, "warning", msg)
    end
  end

  # most forges made the first branch pushed the default one by now
  defp default_branch(%{ctx: c} = sv) do
    ref = "refs/heads/" <> c.repo.default_branch

    case Enum.find(sv.refs, &(&1.ref == ref)) do
      %{forge: branch} ->
        with {:ok, %{default: now}} <- Follow.refs(c),
             {:ok, _} <- set_default(c, now, branch),
             do: {:ok, branch}

      nil ->
        {:skip, "Ket has no branch #{c.repo.default_branch}"}
    end
  end

  defp set_default(_c, branch, branch), do: {:ok, nil}

  defp set_default(c, _now, branch),
    do: call(c, fn -> c.mod.set_default_branch(c.inst, c.source.repository, branch) end)

  defp webhook(target, %{ctx: c}) do
    with {:ok, i} <- Integrations.get(target, c.inst.id),
         {:ok, _i, endpoint} <- Integrations.ensure_inbound(i) do
      hook = %{url: Webhooks.incoming_url(endpoint), secret: endpoint.secret}

      if URI.parse(hook.url).host in [nil, ""],
        do:
          {:skip,
           "Ket has no public URL (KET_PUBLIC_URL): it looks at the forge every #{c.source.poll_seconds} s"},
        else: hook(c, hook)
    end
  end

  defp hook(c, hook) do
    with {:ok, how} <- call(c, fn -> c.mod.ensure_webhook(c.inst, c.source.repository, hook) end),
         do: {:ok, hooked(how)}
  end

  defp hooked(:app), do: "the GitHub App has one"
  defp hooked(:exists), do: "it was there already"
  defp hooked(:created), do: nil

  defp call(c, fun), do: Forges.call(c.inst, fun)

  defp protect(m, %{ctx: c} = sv) do
    setup(m, "protection", fn ->
      answers =
        for p <- sv.protection do
          renew(m, c.source)
          rule = fn -> c.mod.protect_branch(c.inst, c.source.repository, p.branch, p.review) end
          {p, call(c, rule)}
        end

      failed = for {p, {:error, %Error{message: msg}}} <- answers, do: "#{p.branch}: #{msg}"
      # a rule of the forge's own may ask for less, and Ket does not change it
      kept = for {p, {:ok, :exists}} <- answers, do: own_rule(p)

      case failed ++ kept do
        [] ->
          {:ok, Enum.map_join(sv.protection, ", ", & &1.branch)}

        why ->
          {:error, Error.new(:connector_error, "Set these by hand. " <> Enum.join(why, "; "))}
      end
    end)
  end

  defp own_rule(p) do
    review = if p.review, do: ", and asks for an approved pull request"

    "#{p.branch}: it had a rule already, which was kept. Check on the forge that it forbids force pushes and " <>
      "deletion#{review}"
  end

  defp switch(m, target, actor, sv, rounds) do
    m = m |> step("switch", "running") |> freeze(sv.ctx.source)

    tx =
      Repo.transact_write(fn ->
        with :ok <- quiet(target.project_id),
             :ok <- unmoved(sv),
             do: {:ok, m |> step("switch", "done") |> switched(target, actor, sv)}
      end)

    case tx do
      {:ok, m} ->
        {:ok, m, sv}

      {:error, :moved} ->
        m = freeze(m, sv.ctx.source)

        with {:ok, again} <- survey(target, :to_forge, m.params),
             :ok <- clear(again),
             {:ok, m, again} <- push(m, target, again, rounds - 1),
             do: switch(m, target, actor, again, rounds - 1)

      {:error, _} = e ->
        e
    end
  end

  defp quiet(project_id) do
    case pending(project_id) do
      [] -> :ok
      blockers -> {:error, refused(blockers)}
    end
  end

  # touching every ref makes a deploy that read them before lose its compare-and-set instead of landing behind the
  # switch
  defp unmoved(sv) do
    Repo.update_all(from(r in Ref, where: r.repo_id == ^sv.ctx.repo.id), inc: [version: 1])

    now =
      for r <- GitStore.refs(sv.ctx.repo),
          not String.starts_with?(r.name, "refs/ket/"),
          into: %{},
          do: {r.name, r.sha}

    if now == Map.new(sv.refs, &{&1.ref, &1.sha}), do: :ok, else: {:error, :moved}
  end

  defp switched(m, target, actor, sv) do
    {:ok, s, _} = GitSource.put(actor, target, sv.fields)

    for i <- sv.refs,
        do:
          Follow.remember(%{source: s}, %{
            name: ref_of(i),
            local: i.ref,
            sha: i.sha,
            commit: i.sha,
            status: "ok"
          })

    audit(m, target, s)
    thaw(m)
  end

  # -- to Ket

  # a write that is on its way to the forge right now is waited for: the follower leaves its branch alone
  defp fetch(m, s, deadline) do
    m = m |> step("fetch", "running") |> freeze(s)
    {:ok, res} = Follow.sync(s.project_id, "migrate")
    waits? = res.status == "busy" or Enum.any?(res.refs, &(&1.status == "waiting"))

    cond do
      res.status == "error" ->
        {:error,
         Error.new(
           :conflict,
           "the last look at the forge failed: #{res.error} To go back without what is new there, set mode ket with " <>
             "git_source.update"
         )}

      waits? and System.monotonic_time(:second) < deadline ->
        Process.sleep(1_000)
        fetch(m, s, deadline)

      waits? ->
        {:error,
         Error.new(
           :conflict,
           "a write or sync of #{s.repository} is still running. Start again when it is done"
         )}

      true ->
        n = length(res.refs)
        m = update(m, refs_done: n, refs_total: n)

        {:ok,
         step(m, "fetch", "done", "#{n} #{if n == 1, do: "branch", else: "branches and tags"}")}
    end
  end

  defp leave(m, target, s) do
    closed = close_pulls(s)

    with {:ok, link} <- mirror(m, s, target) do
      audit(m, target, s)
      m = step(m, "switch", "done", back_detail(closed, link))
      {:ok, thaw(m)}
    end
  end

  defp back(m, target, actor, s) do
    m = m |> step("switch", "running") |> freeze(s)

    tx =
      Repo.transact_write(fn ->
        with :ok <- quiet(target.project_id), :ok <- nothing_sent(s) do
          {:ok, s, _} = GitSource.put(actor, target, %{mode: :ket})
          leave(m, target, s)
        end
      end)

    case tx do
      {:ok, m} ->
        {:ok, m}

      {:error, :sent} ->
        with {:ok, m} <- fetch(m, s, System.monotonic_time(:second) + s.write_timeout_s + 5),
             do: back(m, target, actor, s)

      {:error, _} = e ->
        e
    end
  end

  defp nothing_sent(s) do
    since = DateTime.add(DateTime.utc_now(), -s.write_timeout_s)

    q =
      from w in Write,
        where: w.source_id == ^s.id and w.status == :pending and w.updated_at > ^since

    if Repo.exists?(q), do: {:error, :sent}, else: :ok
  end

  defp close_pulls(s) do
    {n, _} =
      Repo.update_all(
        from(p in PullRequest, where: p.project_id == ^s.project_id and p.state == :open),
        set: [
          state: :closed,
          error:
            "the project moved back to Ket's repository: closed here, still open on the forge",
          updated_at: DateTime.utc_now()
        ]
      )

    n
  end

  defp mirror(%{params: %{"keep_as_mirror" => true} = params} = m, s, target) do
    kind = GitSource.kind(s)

    attrs = %{
      env_id: mirror_env(target.project_id),
      url: s.clone_url,
      kind: %{"github" => "github", "gitlab" => "gitlab"}[kind] || "gitea",
      auth_secret: params["mirror_secret"],
      branch_map: [%{"remote" => "*", "local" => "mirror/$1"}],
      auto_deploy: "off"
    }

    attrs = if kind =~ "bitbucket", do: Map.put(attrs, :username, "x-token-auth"), else: attrs

    with {:error, cs} <-
           Remotes.create(
             target.project_id,
             GitDeploy.repo(target.project_id),
             attrs,
             m.created_by
           ),
         do: {:error, Error.from_changeset(cs)}
  end

  defp mirror(_m, _s, _target), do: {:ok, nil}

  # whose value of the secret the link sends, as git_remotes.create picks it
  defp mirror_env(project_id) do
    envs = Tenancy.list_environments(project_id)
    env = Enum.find(envs, &(&1.kind == :production)) || List.first(envs)
    env && env.id
  end

  defp back_detail(0, nil), do: nil

  defp back_detail(closed, link) do
    [
      closed > 0 &&
        "#{closed} pull #{if closed == 1, do: "request", else: "requests"} closed in Ket",
      link && "the forge is mirrored to mirror/*"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  # -- the row -------------------------------------------------------------------------------------------------------

  defp in_seconds(s), do: DateTime.add(DateTime.utc_now(), s)

  # writes wait from here for as long as one step can take
  defp freeze(m, s) do
    # the lease first: a run that was ended must not freeze the project again
    m = renew(m, s)

    {:ok, _} =
      m.project_id |> GitDeploy.repo() |> GitStore.update_repo(%{frozen_until: m.lease_until})

    m
  end

  defp renew(m, s), do: update(m, lease_until: in_seconds(s.fetch_timeout_s + @lease_margin_s))

  defp thaw(m) do
    if repo = GitStore.get_repo(m.project_id),
      do: {:ok, _} = GitStore.update_repo(repo, %{frozen_until: nil})

    m
  end

  defp step(m, key, status, detail \\ nil) do
    steps =
      for s <- m.steps,
          do: if(s["key"] == key, do: %{s | "status" => status, "detail" => detail}, else: s)

    update(m, steps: steps)
  end

  # only while the move is this run's: after `reap/1` another one may hold the project
  defp update(m, changes) do
    q = from x in __MODULE__, where: x.id == ^m.id and x.status == :running
    changes = [updated_at: DateTime.utc_now()] ++ changes

    case Repo.update_all(q, set: changes) do
      {1, _} -> struct!(m, changes)
      _ -> throw(:ended)
    end
  end

  defp finish(m) do
    m = update(m, status: :done, finished_at: DateTime.utc_now())
    notify(m, "git_source.migrated", nil)
    :ok
  end

  # ends the move `q` still finds; past the switch the project moved, and only a setting of the forge is left
  defp fail(q, msg) do
    msg = msg |> String.replace_invalid() |> String.slice(0, 2_000)

    case Repo.transact_write(fn -> stop(Repo.one(q), q, msg) end) do
      {:ok, %{status: :done} = m} -> notify(m, "git_source.migrated", nil)
      {:ok, m} -> notify(m, "git_source.migration_failed", m.error)
      {:error, :ended} -> :ok
    end

    :ok
  end

  defp stop(nil, _q, _msg), do: {:error, :ended}

  defp stop(m, q, msg) do
    moved? = Enum.any?(m.steps, &(&1["key"] == "switch" and &1["status"] == "done"))

    changes = [
      status: if(moved?, do: :done, else: :failed),
      steps: for(s <- m.steps, do: stopped(s, moved?)),
      error: if(!moved?, do: msg),
      finished_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now()
    ]

    case Repo.update_all(q, set: changes) do
      {1, _} -> {:ok, m |> struct!(changes) |> thaw()}
      _ -> {:error, :ended}
    end
  end

  defp stopped(%{"status" => status} = s, true) when status in ["running", "pending"],
    do: %{s | "status" => "warning", "detail" => "Ket stopped before it was done: set it by hand"}

  defp stopped(%{"status" => "running"} = s, false), do: %{s | "status" => "failed"}
  defp stopped(s, _moved?), do: s

  @doc "Marks moves whose lease ran out before `now` as failed: their node stopped, or no node runs jobs."
  @spec reap(DateTime.t()) :: :ok
  def reap(now) do
    q = from m in __MODULE__, where: m.status in [:queued, :running] and m.lease_until < ^now

    for m <- Repo.all(q) do
      fail(
        # a run that renewed its lease meanwhile goes on
        from(x in q, where: x.id == ^m.id),
        if(m.status == :queued,
          do:
            "no node with the jobs role picked it up. Check that one runs (KET_ROLES), then start again",
          else:
            "the node running it stopped, or a step hung. Start again: what arrived already is not sent twice"
        )
      )
    end

    :ok
  end

  defp notify(m, type, error) do
    project = Tenancy.get_project(m.project_id)

    Webhooks.enqueue_org(type, project.org_id, %Ket.Actor{kind: :system, id: "system"}, %{
      project_id: m.project_id,
      migration_id: m.id,
      direction: to_string(m.direction),
      repository: m.repository,
      error: error
    })
  end

  defp audit(m, target, s) do
    {:ok, _} =
      Ket.Audit.record(%{
        org_id: target.org_id,
        project_id: target.project_id,
        actor_kind: "system",
        actor_id: "system",
        on_behalf_of: m.created_by,
        op: "git_source.migrate_#{m.direction}",
        resource_type: "git_sources",
        resource_id: s.id,
        changes: %{
          mode: if(m.direction == :to_forge, do: ["ket", "forge"], else: ["forge", "ket"]),
          migration_id: [nil, m.id]
        }
      })
  end

  @doc "`:ok`, or the refusal every write gets while a move holds the project."
  @spec unfrozen(String.t()) :: :ok | {:error, Error.t()}
  def unfrozen(project_id) do
    case GitStore.get_repo(project_id) do
      %{frozen_until: %DateTime{} = until} ->
        if DateTime.after?(until, DateTime.utc_now()), do: {:error, frozen()}, else: :ok

      _ ->
        :ok
    end
  end

  defp frozen,
    do:
      Error.new(
        :migrating,
        "the project's repository is moving between Ket and a forge: writes wait until that is over. Try again in a " <>
          "minute, git_source.migration_status shows how far it is",
        %{retry_after: 30}
      )
end
