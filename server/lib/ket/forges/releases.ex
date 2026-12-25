defmodule Ket.Forges.Releases do
  @moduledoc """
  The release source (14 §5): forge releases (tags on Bitbucket, or when `from` is `tags`) become Ket releases.

  Config: `from` (`releases` | `tags`; default `releases`, Bitbucket `tags` only), `tag_filter` (glob, default
  `*`), `version_template` (default `{tag}`) and `templates` (`[{match, template}]`, first matching glob wins: one
  per platform in a multi-app repo), `include_prereleases` (true), `drafts` (false), `environment_map` (forge
  environment, or branch on Gitea/Forgejo/Bitbucket → Ket env slug), `path_map` (stack path prefix → repo path
  prefix, for suspect commits). Template placeholders: `{tag}`, `{tag_without_v}`, `{version}` (the tag without
  the matched glob's literal prefix and a leading `v`).

  Import (`import_one/4`) is idempotent: `Ket.Crashes.Releases.import_forge/3` creates or enriches the release, the
  first import sends `release.imported`, and a release with a commit and none recorded yet gets its
  `release_commits` from the compare with the previous forge release (at most 1000, paged), then its suspect
  commits refreshed. Deploy markers (14 §5.2) are recorded once per release, env and time, only for a commit that
  has a release.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Crashes.{Release, ReleaseDeploy}
  alias Ket.Crashes.Releases, as: CrashReleases
  alias Ket.{Error, Repo}
  alias Ket.Forges.{BitbucketDC, ReleaseCommit, Source, Suspects}

  @defaults %{
    "tag_filter" => "*",
    "version_template" => "{tag}",
    "templates" => [],
    "include_prereleases" => true,
    "drafts" => false,
    "environment_map" => %{},
    "path_map" => %{}
  }
  @max_commits 1000
  @max_files 300
  @tags_only [Ket.Forges.Bitbucket, Ket.Forges.BitbucketDC]

  @doc "The defaults of a release source's config."
  def defaults, do: @defaults

  @doc "The effective config of `s` (defaults overlaid; `from` defaults per forge)."
  @spec config(Source.t() | map(), module()) :: map()
  def config(%Source{config: c}, mod), do: config(c, mod)

  def config(c, mod) do
    from = if mod in @tags_only, do: "tags", else: c["from"] || "releases"
    @defaults |> Map.merge(c) |> Map.put("from", from)
  end

  @doc "Checks a release source config; `{:ok, config}` or `invalid_input` naming the key."
  @spec validate(module(), map()) :: {:ok, map()} | {:error, Error.t()}
  def validate(mod, c) do
    checks = [
      {"from", c["from"] in [nil, "tags"] or (c["from"] == "releases" and mod not in @tags_only),
       "from must be releases or tags (Bitbucket has tags only)"},
      {"tag_filter", short?(c["tag_filter"]),
       "tag_filter must be a glob of at most 200 characters"},
      {"version_template", template?(c["version_template"]),
       "version_template must use {tag}, {tag_without_v} or {version}"},
      {"templates", templates?(c["templates"]),
       "templates must be at most 20 {match, template} pairs"},
      {"include_prereleases", c["include_prereleases"] in [nil, true, false],
       "include_prereleases must be a boolean"},
      {"drafts", c["drafts"] in [nil, true, false], "drafts must be a boolean"},
      {"environment_map", string_map?(c["environment_map"]),
       "environment_map must map names to env slugs"},
      {"path_map", string_map?(c["path_map"]),
       "path_map must map path prefixes to repository prefixes"}
    ]

    unknown = Map.keys(c) -- (["from"] ++ Map.keys(@defaults))

    case Enum.find(checks, &(not elem(&1, 1))) do
      _ when unknown != [] ->
        {:error,
         Error.new(:invalid_input, "unknown config keys: #{Enum.join(unknown, ", ")}", %{
           reason: "config"
         })}

      nil ->
        {:ok, c}

      {key, _, msg} ->
        {:error, Error.new(:invalid_input, msg, %{reason: "config", key: key})}
    end
  end

  defp short?(nil), do: true
  defp short?(s), do: is_binary(s) and String.length(s) in 1..200

  defp template?(nil), do: true
  defp template?(t), do: short?(t) and t =~ ~r/\{(tag|tag_without_v|version)\}/

  defp templates?(nil), do: true

  defp templates?(list) when is_list(list) and length(list) <= 20,
    do: Enum.all?(list, &(is_map(&1) and short?(&1["match"]) and template?(&1["template"])))

  defp templates?(_), do: false

  defp string_map?(nil), do: true

  defp string_map?(m) when is_map(m) and map_size(m) <= 50,
    do: Enum.all?(m, fn {k, v} -> short?(k) and short?(v) end)

  defp string_map?(_), do: false

  # --- versions -------------------------------------------------------------------------------------------------------

  @doc "The Ket version of forge tag `tag` under `config`, or nil when the tag filter excludes it."
  @spec version(map(), String.t()) :: String.t() | nil
  def version(config, tag) do
    if glob?(config["tag_filter"] || "*", tag) do
      case Enum.find(config["templates"] || [], &glob?(&1["match"], tag)) do
        nil -> render(config["version_template"] || "{tag}", tag, "")
        t -> render(t["template"], tag, literal_prefix(t["match"]))
      end
    end
  end

  defp render(template, tag, prefix) do
    version = tag |> String.replace_prefix(prefix, "") |> strip_v()

    template
    |> String.replace("{tag_without_v}", strip_v(tag))
    |> String.replace("{tag}", tag)
    |> String.replace("{version}", version)
  end

  defp strip_v("v" <> rest = tag), do: if(rest =~ ~r/^[0-9]/, do: rest, else: tag)
  defp strip_v(tag), do: tag

  defp literal_prefix(glob), do: glob |> String.split(["*", "?"], parts: 2) |> hd()

  @doc "Whether `name` matches glob `pattern` (`*` any run, `?` one character)."
  @spec glob?(String.t(), String.t()) :: boolean()
  def glob?(pattern, name) do
    re =
      pattern
      |> Regex.escape()
      |> String.replace("\\*", ".*")
      |> String.replace("\\?", ".")

    Regex.match?(~r/\A#{re}\z/s, name)
  end

  # --- sync ---------------------------------------------------------------------------------------------------------

  @doc "One poll of `s`: list releases (with the stored ETag) or tags and import each. `{:ok, stats, cursor}`."
  @spec sync(Source.t(), map(), module()) :: {:ok, map(), map()} | {:error, String.t()}
  def sync(s, inst, mod) do
    cfg = config(s, mod)

    case list(s, inst, mod, cfg) do
      {:ok, :not_modified} ->
        {:ok, Map.merge(s.stats || %{}, %{"not_modified" => true}), s.cursor}

      {:ok, releases, etag} ->
        stats =
          releases
          |> Enum.sort_by(&sort_key/1)
          |> Enum.reduce(%{"seen" => length(releases)}, fn r, acc ->
            Map.update(acc, to_string(import_one(s, inst, mod, r)), 1, &(&1 + 1))
          end)

        {:ok, stats, Map.put(s.cursor || %{}, "etag", etag)}

      {:error, _} = e ->
        e
    end
  end

  # oldest first, so each release's compare finds the one before it already imported
  defp sort_key(r),
    do: {r.released_at == nil, r.released_at && DateTime.to_unix(r.released_at, :microsecond)}

  defp list(s, inst, mod, %{"from" => "releases"}) do
    mod.releases(inst, s.repository, etag: s.cursor["etag"])
  end

  defp list(s, inst, mod, _cfg) do
    with {:ok, tags} <- mod.tags(inst, s.repository, []),
         do: {:ok, Enum.map(tags, &from_tag/1), nil}
  end

  @doc false
  def from_tag(t),
    do: %{
      id: t.name,
      tag: t.name,
      name: t.name,
      notes: t.message,
      sha: t.sha,
      commitish: t.sha,
      url: nil,
      released_at: t.date,
      prerelease: String.contains?(t.name, "-"),
      draft: false,
      assets: []
    }

  @doc """
  Imports one normalized forge release into `s`'s project; `:created`, `:updated`, `:unchanged` or `:skipped`
  (filtered out: a draft, a pre-release, a tag outside the filter).
  """
  @spec import_one(Source.t(), map(), module(), map()) ::
          :created | :updated | :unchanged | :skipped
  def import_one(s, inst, mod, rel) do
    cfg = config(s, mod)
    version = rel.tag && version(cfg, rel.tag)

    cond do
      version == nil -> :skipped
      rel.draft and cfg["drafts"] != true -> :skipped
      rel.prerelease and cfg["include_prereleases"] == false -> :skipped
      true -> store(s, inst, mod, rel, version)
    end
  end

  defp store(s, inst, mod, rel, version) do
    sha = commit_sha(s, inst, mod, rel)

    attrs = %{
      integration_id: s.integration_id,
      external_url: http_url(rel.url),
      commit_sha: sha,
      notes: rel.notes,
      released_at: rel.released_at || commit_date(s, inst, mod, sha),
      prerelease: rel.prerelease == true
    }

    case CrashReleases.import_forge(s.project_id, version, attrs) do
      {:ok, r, change} ->
        if change == :created, do: Ket.Forges.imported(s, r)
        if r.commit_sha, do: fill_commits(s, inst, mod, r)
        change

      {:error, _} ->
        :skipped
    end
  end

  # Data Center tags carry no date: the tagged commit's
  defp commit_date(s, inst, BitbucketDC, sha) when is_binary(sha),
    do: BitbucketDC.commit_date(inst, s.repository, sha)

  defp commit_date(_s, _inst, _mod, _sha), do: nil

  defp usec(%DateTime{microsecond: {us, _}} = at), do: %{at | microsecond: {us, 6}}

  defp http_url(u) when is_binary(u) do
    if String.starts_with?(u, ["https://", "http://"]) and byte_size(u) <= 2000, do: u
  end

  defp http_url(_), do: nil

  # GitHub and Gitea give `target_commitish` (often a branch): the tag's own commit is asked for
  defp commit_sha(_s, _inst, _mod, %{sha: sha}) when is_binary(sha), do: sha

  defp commit_sha(s, inst, mod, rel) do
    if is_binary(rel.commitish) and rel.commitish =~ ~r/\A[0-9a-f]{40}\z/,
      do: rel.commitish,
      else: tag_sha(s, inst, mod, rel.tag)
  end

  defp tag_sha(s, inst, mod, tag) do
    case mod.tag_sha(inst, s.repository, tag) do
      {:ok, sha} -> sha
      {:error, _} -> nil
    end
  end

  # --- release commits ----------------------------------------------------------------------------------------------

  @doc """
  Fills `r`'s commits once (from the previous forge release's commit to `r.commit_sha`), then refreshes the suspect
  commits of issues in `r`. Returns the number stored.
  """
  @spec fill_commits(Source.t(), map(), module(), Release.t()) :: non_neg_integer()
  def fill_commits(s, inst, mod, r) do
    if Repo.exists?(from c in ReleaseCommit, where: c.release_id == ^r.id) do
      0
    else
      prev = previous(r)

      case mod.compare(inst, s.repository, prev && prev.commit_sha, r.commit_sha) do
        {:ok, [_ | _] = commits, truncated} -> store_commits(s, inst, mod, r, commits, truncated)
        _ -> 0
      end
    end
  end

  # coalesce(...) < ^at compares wrongly on libSQL (the parameter is not typed as a datetime there)
  # no coalesce(...) < ^at: libSQL compares that against the untyped parameter wrongly
  defp previous(r) do
    at = r.released_at || r.first_seen_at

    Repo.one(
      from p in Release,
        where:
          p.project_id == ^r.project_id and p.id != ^r.id and p.source == "forge" and
            not is_nil(p.commit_sha) and
            p.commit_sha != ^r.commit_sha and
            (p.released_at < ^at or (is_nil(p.released_at) and p.first_seen_at < ^at)),
        order_by: [desc: coalesce(p.released_at, p.first_seen_at)],
        limit: 1
    )
  end

  defp store_commits(s, inst, mod, r, commits, truncated) do
    commits = Enum.take(commits, @max_commits)

    rows =
      commits
      |> Enum.with_index()
      |> Enum.map(fn {c, i} ->
        %{
          id: Ecto.UUID.load!(Ket.ID.uuid7()),
          release_id: r.id,
          position: i,
          sha: c.sha,
          parent_sha: c.parent_sha,
          author_name: c.author_name,
          author_email: c.author_email,
          authored_at: c.authored_at && usec(c.authored_at),
          message: c.message,
          url: c.url,
          files: files(s, inst, mod, c.sha)
        }
      end)

    rows |> Enum.chunk_every(200) |> Enum.each(&Repo.insert_all(ReleaseCommit, &1))

    if truncated or length(commits) >= @max_commits,
      do: r |> Ecto.Changeset.change(commits_truncated: true) |> Repo.update!()

    Suspects.refresh(r)
    length(rows)
  end

  defp files(s, inst, mod, sha) do
    case mod.commit_paths(inst, s.repository, sha) do
      {:ok, paths} -> paths |> Enum.filter(&is_binary/1) |> Enum.take(@max_files)
      {:error, _} -> []
    end
  end

  @doc "The commits of release `release_id`, newest first."
  @spec commits(String.t()) :: [ReleaseCommit.t()]
  def commits(release_id),
    do:
      Repo.all(from c in ReleaseCommit, where: c.release_id == ^release_id, order_by: c.position)

  @doc """
  One page of the commits of the project's release `version` (`releases.commits`): `{:ok, release, commits, next}`,
  newest first; `cursor` is the `next` of the previous page.
  """
  @spec commits(String.t(), String.t(), pos_integer(), String.t() | nil) ::
          {:ok, Release.t(), [ReleaseCommit.t()], String.t() | nil} | {:error, Error.t()}
  def commits(project_id, version, limit, cursor) do
    with %Release{} = r <- Repo.get_by(Release, project_id: project_id, version: version),
         {pos, ""} <- Integer.parse(cursor || "-1") do
      rows =
        Repo.all(
          from c in ReleaseCommit,
            where: c.release_id == ^r.id and c.position > ^pos,
            order_by: c.position,
            limit: ^(limit + 1)
        )

      {page, rest} = Enum.split(rows, limit)
      {:ok, r, page, if(rest != [], do: Integer.to_string(List.last(page).position))}
    else
      nil -> {:error, Error.new(:not_found, "release not found")}
      _ -> {:error, Error.new(:invalid_input, "after is not a cursor of this list")}
    end
  end

  # --- webhook events -----------------------------------------------------------------------------------------------

  @doc "Applies one webhook event to release source `s`; returns 1 when it changed something, else 0."
  @spec apply_event(Source.t(), map(), module(), term()) :: 0 | 1
  def apply_event(s, inst, mod, {:release, rel}) do
    if config(s, mod)["from"] == "releases", do: changed(import_one(s, inst, mod, rel)), else: 0
  end

  def apply_event(s, _inst, mod, {:release_deleted, tag}) when is_binary(tag) do
    case version(config(s, mod), tag) do
      nil ->
        0

      v ->
        CrashReleases.forget_url(s.project_id, v)
        1
    end
  end

  def apply_event(s, inst, mod, {:tags, tags}) do
    if config(s, mod)["from"] == "tags",
      do: Enum.sum(for t <- tags, do: changed(import_one(s, inst, mod, from_tag(t)))),
      else: 0
  end

  def apply_event(s, _inst, mod, {:deployment, d}), do: deploy(s, config(s, mod), d)
  def apply_event(_s, _inst, _mod, _event), do: 0

  defp changed(c) when c in [:created, :updated], do: 1
  defp changed(_c), do: 0

  @doc """
  A forge deployment (or a green CI run of a mapped branch) as a deploy marker (14 §5.2): the environment maps
  through `environment_map` to a Ket env of the project, the release is the one with the deployed commit. Once per
  release, env and time. Returns 1 when a marker was recorded.
  """
  @spec deploy(Source.t(), map(), map()) :: 0 | 1
  def deploy(s, cfg, d) do
    with slug when is_binary(slug) <- cfg["environment_map"][d.environment],
         %{id: env_id} <-
           Enum.find(Ket.Tenancy.list_environments(s.project_id), &(&1.slug == slug)),
         sha when is_binary(sha) <- d.sha,
         %Release{} = r <- by_commit(s.project_id, sha),
         false <- deployed?(r.id, env_id, d.at),
         {:ok, {marker, _}} <-
           CrashReleases.deploy(s.project_id, env_id, r.version, %{
             deployed_at: d.at,
             url: http_url(d.url)
           }) do
      # as releases.deploy: the event writes the chart annotation (22 §19), which also reaches Grafana
      :ok =
        Ket.Webhooks.enqueue(
          "release.deployed",
          env_id,
          %Ket.Actor{kind: :system, id: "forge"},
          Map.take(marker, [:id, :release_id, :env_id, :deployed_at, :url])
          |> Map.put(:version, r.version)
        )

      1
    else
      _ -> 0
    end
  end

  defp by_commit(project_id, sha) do
    Repo.one(
      from r in Release,
        where: r.project_id == ^project_id and r.commit_sha == ^sha,
        order_by: [desc: r.inserted_at],
        limit: 1
    )
  end

  # a redelivered event carries the same time; without one, a marker of the last hour counts
  defp deployed?(release_id, env_id, at) do
    q = from d in ReleaseDeploy, where: d.release_id == ^release_id and d.env_id == ^env_id

    q =
      case at do
        nil -> from d in q, where: d.deployed_at > ^DateTime.add(DateTime.utc_now(), -3600)
        at -> from d in q, where: d.deployed_at == ^usec(at)
      end

    Repo.exists?(q)
  end
end
