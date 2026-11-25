defmodule Ket.Git do
  @moduledoc """
  Git-backed scripts (03 §21, R-18): one repository per project at `/<org>/<project>.git`, served over smart HTTP
  as a protocol view over the app DB (no on-disk repos, every node serves it).

  - `Ket.Git.Object`, `Ket.Git.PktLine`, `Ket.Git.Pack`: the formats (SHA-1, pack v2/v3 with OFS/REF deltas).
  - `Ket.Git.Store`: repos, objects, refs (compare-and-set) and the ref log; `Ket.Git.Walk`: reachability.
  - `Ket.Git.UploadPack` (protocol v2 `ls-refs`, `fetch`), `Ket.Git.ReceivePack` (v0 with `report-status`,
    `side-band-64k`, `atomic`, `push-options`, `delete-refs`, `ofs-delta`, thin packs).
  - `Ket.Git.Apply.ref_update/4`: the one ref-update pipeline (03 §21.4) behind pushes and the `git.*` Ops; the
    deploy effects plug in through `Ket.Git.Effects` (implemented by `Ket.Scripts.GitDeploy`, #159).
  - `Ket.Git.Auth`: HTTP Basic with the login password or a `ket_pat_`/`ket_sat_` key whose surfaces contain `git`.
  - `Ket.Git.Jobs.GC`: weekly removal of unreachable objects (03 §21.8).
  - Linked remotes (03 §21.6): `Ket.Git.Remote` rows and `Ket.Git.Remotes` (branch maps, mirrored branches),
    `Ket.Git.Client` (smart-HTTP v2 `ls-refs` / depth-1 `fetch` through `Ket.Egress`) and `Ket.Git.Mirror` (the
    subtree import); the sync job is `Ket.Scripts.GitRemotes` (it needs the deploy effects).

  This module holds the helpers the transport and the Ops share: repo lookup by slugs, ref visibility, revision
  resolution, ref-name validation.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Authz,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Keys,
      Ket.Repo,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON
    ],
    exports: [
      Apply,
      Auth,
      Client,
      Effects,
      Mirror,
      Object,
      Pack,
      PktLine,
      ReceivePack,
      Ref,
      Remote,
      Remotes,
      Repository,
      Store,
      UploadPack,
      Walk
    ]

  alias Ket.Git.Jobs.GC
  alias Ket.Git.{Object, Ref, Store}
  alias Ket.Tenancy

  @doc "Oban crontab of `Ket.Jobs`: the weekly GC (on the `default` queue)."
  def jobs, do: [crontab: [GC.cron()]]

  @browse_cache :ket_git_browse
  @browse_entries 5_000

  @doc "Per-node children: the auth cache and failure counters, and the repo browser's cache (`cached/2`)."
  def child_specs do
    import Cachex.Spec, only: [hook: 1]

    [
      Ket.Git.Auth,
      Supervisor.child_spec(
        {Cachex,
         [
           @browse_cache,
           [hooks: [hook(module: Cachex.Limit.Scheduled, args: {@browse_entries, [], []})]]
         ]},
        id: @browse_cache
      )
    ]
  end

  @doc """
  `fun.()` memoized per node under `key` (an LRU of 5,000 entries). Only for results fixed by their key, e.g. per
  commit id: git objects never change, so nothing is invalidated. Without the cache (not started) it just runs.
  """
  def cached(key, fun) do
    case Cachex.get(@browse_cache, key) do
      {:ok, nil} ->
        value = fun.()
        _ = Cachex.put(@browse_cache, key, value)
        value

      {:ok, value} ->
        value

      {:error, _} ->
        fun.()
    end
  end

  @doc "The live org of a `/<org>/...` path, or nil."
  def lookup_org(org_slug), do: Tenancy.get_org_by_slug(org_slug)

  @doc "The live org and project of a `/<org>/<project>.git` path."
  @spec lookup(String.t(), String.t()) :: {:ok, map(), map()} | :error
  def lookup(org_slug, project_slug) do
    with %{} = org <- Tenancy.get_org_by_slug(org_slug),
         %{} = project <- Tenancy.get_project_by_slug(org.id, project_slug) do
      {:ok, org, project}
    else
      _ -> :error
    end
  end

  @doc "The resource map `Ket.Authz.can?/3` takes for a project (and optionally one of its envs)."
  def resource(project, env_id \\ nil),
    do: %{org_id: project.org_id, project_id: project.id, env_id: env_id}

  @doc """
  Whether `actor` may read the repository (`scripts:read` on the project). A key whose grants match branch names
  (R-19 `match.branch`) passes here and sees only those branches (`visible_refs/3`).
  """
  def can_read?(actor, project),
    do: Ket.Authz.can?(actor, "scripts:read", Map.put(resource(project), :key, {"branch", :any}))

  @doc """
  Whether `actor` may push (`scripts:write` on the project). A key whose grants match branch names passes here;
  `Ket.Git.Apply` then checks each ref against them.
  """
  def can_write?(actor, project),
    do: Ket.Authz.can?(actor, "scripts:write", Map.put(resource(project), :key, {"branch", :any}))

  @doc """
  Whether `actor`'s key grants (R-19 `match.branch`) cover ref `name` for `perm` (no DB read; true for actors
  without key grants). Tags and other refs are covered only by grants without a branch matcher.
  """
  def branch_allowed?(actor, project, perm, "refs/heads/" <> branch),
    do: Ket.Authz.key_allowed?(actor, perm, resource(project), {"branch", branch})

  # a tag or any other ref: only grants without a branch matcher cover it
  def branch_allowed?(actor, project, perm, name),
    do: Ket.Authz.key_allowed?(actor, perm, resource(project), {"ref", name})

  @doc """
  The refs `actor` may see (03 §21.5): `refs/heads/env/<env>` and `refs/ket/deployed/<env>` only with `scripts:read`
  on that environment (a ref naming no live environment stays visible); a key whose grants match branch names
  (R-19) sees only the branches they match (`refs/ket/deployed/<env>` follows `env/<env>`).
  """
  @spec visible_refs(Ket.Actor.t(), map(), Ket.Git.Repository.t()) :: [Ref.t()]
  def visible_refs(actor, project, repo) do
    refs = Store.refs(repo)
    envs = Map.new(Tenancy.list_environments(project.id), &{&1.slug, &1.id})
    # one authz check per environment, whatever the number of its refs
    readable =
      for ref <- refs,
          env_id = Map.get(envs, env_slug(ref.name)),
          uniq: true,
          into: %{},
          do: {env_id, Ket.Authz.can?(actor, "scripts:read", env_resource(project, env_id))}

    Enum.filter(refs, fn ref ->
      Map.get(readable, Map.get(envs, env_slug(ref.name)), true) and
        branch_allowed?(actor, project, "scripts:read", grant_ref(ref.name))
    end)
  end

  # branch_allowed?/4 checks the env branch itself
  defp env_resource(project, env_id),
    do: Map.put(resource(project, env_id), :key, {"branch", :any})

  # the branch a ref's visibility follows: a deployed marker follows its env branch
  defp grant_ref("refs/ket/deployed/" <> slug), do: "refs/heads/env/" <> slug
  defp grant_ref(name), do: name

  @doc "Whether `actor` may see the ref `name`: the one-ref form of `visible_refs/3`."
  @spec ref_visible?(Ket.Actor.t(), map(), String.t()) :: boolean()
  def ref_visible?(actor, project, name) do
    branch_allowed?(actor, project, "scripts:read", grant_ref(name)) and
      env_ref_visible?(actor, project, name)
  end

  defp env_ref_visible?(actor, project, name) do
    with slug when is_binary(slug) <- env_slug(name),
         %{id: env_id} <- Enum.find(Tenancy.list_environments(project.id), &(&1.slug == slug)) do
      Ket.Authz.can?(actor, "scripts:read", env_resource(project, env_id))
    else
      _ -> true
    end
  end

  @doc "The environment slug an env ref belongs to (`refs/heads/env/<slug>`, `refs/ket/deployed/<slug>`), else nil."
  def env_slug("refs/heads/env/" <> slug), do: slug
  def env_slug("refs/ket/deployed/" <> slug), do: slug
  def env_slug(_), do: nil

  @doc """
  Resolves a revision to a commit (or any object for a full id): a 40-hex id, `HEAD`, a full ref name, a branch or a
  tag name (annotated tags peeled to their target). A named ref `actor` cannot see (`ref_visible?/3`) does not
  match; a full id is a capability and is not checked against the visible refs.
  """
  @spec resolve(Ket.Actor.t(), map(), Ket.Git.Repository.t(), String.t()) ::
          {:ok, Object.sha()} | :error
  def resolve(actor, project, repo, rev) do
    with {:ok, sha} <- rev_sha(actor, project, repo, rev), do: peel(project.id, sha)
  end

  defp rev_sha(actor, project, repo, rev) do
    case Object.from_hex(rev) do
      {:ok, sha} ->
        {:ok, sha}

      :error ->
        names =
          if rev == "HEAD",
            do: ["refs/heads/" <> repo.default_branch],
            else: [rev, "refs/heads/" <> rev, "refs/tags/" <> rev]

        Enum.find_value(names, :error, &ref_sha(actor, project, repo, &1))
    end
  end

  defp peel(project_id, sha, depth \\ 0)
  defp peel(_project_id, _sha, 10), do: :error

  defp peel(project_id, sha, depth) do
    case Store.body(project_id, sha) do
      {:ok, :tag, body} ->
        case Object.parse_tag(body) do
          {:ok, t} -> peel(project_id, t.object, depth + 1)
          _ -> :error
        end

      {:ok, _type, _body} ->
        {:ok, sha}

      :error ->
        :error
    end
  end

  defp ref_sha(actor, project, repo, name) do
    case Store.ref(repo, name) do
      %Ref{sha: sha} -> if ref_visible?(actor, project, name), do: {:ok, sha}
      nil -> nil
    end
  end

  @max_branch_bytes 100

  @doc """
  `git check-ref-format` for a full ref name (`refs/...`), plus 03 §21.1: a branch name is at most 100 bytes.
  """
  @spec valid_ref_name?(term()) :: boolean()
  def valid_ref_name?(name) when is_binary(name) and byte_size(name) <= 1024 do
    parts = String.split(name, "/")

    String.starts_with?(name, "refs/") and length(parts) >= 3 and
      Enum.all?(parts, &valid_component?/1) and not String.ends_with?(name, ".") and
      not String.contains?(name, ["..", "@{", "\\", " ", "~", "^", ":", "?", "*", "["]) and
      not String.match?(name, ~r/[\x00-\x1f\x7f]/) and name != "@" and branch_length_ok?(name)
  end

  def valid_ref_name?(_), do: false

  defp valid_component?(""), do: false
  defp valid_component?("." <> _), do: false
  defp valid_component?(c), do: not String.ends_with?(c, ".lock")

  defp branch_length_ok?("refs/heads/" <> branch), do: byte_size(branch) <= @max_branch_bytes
  defp branch_length_ok?(_), do: true

  @doc "Whether `name` (a branch name without `refs/heads/`) matches a glob of `patterns` (`*` matches any run)."
  @spec matches?([String.t()], String.t()) :: boolean()
  def matches?(patterns, name) do
    Enum.any?(List.wrap(patterns), fn p ->
      is_binary(p) and
        Regex.match?(~r/\A#{p |> Regex.escape() |> String.replace("\\*", ".*")}\z/s, name)
    end)
  end
end
