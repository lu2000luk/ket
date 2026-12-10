defmodule Ket.Crashes.Releases do
  @moduledoc """
  Releases and deploy markers (06 §2.7.3). Releases are project-level (`version` unique per project), created
  implicitly on the first crash or session that names them (`ensure/2`, from `Ket.Crashes.IssueWriter`) or by
  `releases.create`; deploys are env-level markers (`releases.deploy`).

  Ordering (`compare/3`, 06 §2.7.2): semver when both versions parse (`pkg@1.2.3+build`: the part after the last
  `@`, a missing minor or patch read as 0, build metadata ignored), else the `first_seen_at` order.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Crashes.{Release, ReleaseDeploy}
  alias Ket.{Error, Repo}
  alias Ket.Repo.Page

  @max_version 200
  # implicit (crash/session) release creation stops at this many releases per project; `releases.create` does not
  @max_implicit 10_000

  @doc "The semver of a release version string, or nil."
  @spec semver(String.t() | nil) :: Version.t() | nil
  def semver(nil), do: nil

  def semver(version) do
    v = version |> String.split("@") |> List.last() |> String.trim_leading("v")

    v =
      case Regex.run(~r/\A(\d+)(?:\.(\d+))?(?:\.(\d+))?(.*)\z/s, v) do
        [_, a, b, c, rest] -> "#{a}.#{zero(b)}.#{zero(c)}#{rest}"
        _ -> v
      end

    case Version.parse(v) do
      {:ok, ver} -> ver
      :error -> nil
    end
  end

  defp zero(""), do: "0"
  defp zero(n), do: n

  @doc "The zero-padded sortable form of a semver version (a release sorts after its pre-releases), or nil."
  @spec semver_sort(String.t()) :: String.t() | nil
  def semver_sort(version) do
    case semver(version) do
      nil ->
        nil

      v ->
        base = Enum.map_join([v.major, v.minor, v.patch], ".", &pad/1)
        if v.pre == [], do: base <> "~", else: base <> "-" <> Enum.join(v.pre, ".")
    end
  end

  defp pad(n), do: n |> min(99_999_999) |> Integer.to_string() |> String.pad_leading(8, "0")

  @doc """
  `:gt`, `:eq` or `:lt` of release `a` against `b`; `first_seen` maps versions to their first-seen times for the
  fallback order (a version missing there sorts first). Equal strings are `:eq`.
  """
  @spec compare(String.t(), String.t(), map()) :: :gt | :eq | :lt
  def compare(a, a, _first_seen), do: :eq

  def compare(a, b, first_seen) do
    case {semver(a), semver(b)} do
      {%Version{} = va, %Version{} = vb} ->
        Version.compare(va, vb)

      _ ->
        case {first_seen[a], first_seen[b]} do
          {nil, _} -> :lt
          {_, nil} -> :gt
          {x, y} -> DateTime.compare(x, y)
        end
    end
  end

  @doc "First-seen times of `versions` in `project_id` (`%{version => DateTime}`)."
  @spec first_seen(String.t(), [String.t()]) :: map()
  def first_seen(_project_id, []), do: %{}

  def first_seen(project_id, versions) do
    from(r in Release,
      where: r.project_id == ^project_id and r.version in ^versions,
      select: {r.version, r.first_seen_at}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Creates the missing releases of `project_id` from `%{version => first_seen_at}` (existing ones are kept; a
  version over 200 bytes, empty or with a NUL is skipped). Runs in the caller's transaction. `implicit: true` (the
  issue writer: untrusted names) creates new ones only while the project has fewer than 10 000 releases.
  """
  @spec ensure(String.t(), map(), keyword()) :: :ok
  def ensure(project_id, seen, opts \\ []) do
    now = DateTime.utc_now()
    seen = if opts[:implicit], do: within_cap(project_id, seen), else: seen

    rows =
      for {v, at} <- seen, valid?(v) do
        %{
          id: Ket.ID.generate("rel"),
          project_id: project_id,
          version: v,
          semver_sort: semver_sort(v),
          first_seen_at: usec(at),
          inserted_at: now,
          updated_at: now
        }
      end

    if rows != [],
      do:
        Repo.insert_all(Release, rows,
          on_conflict: :nothing,
          conflict_target: [:project_id, :version]
        )

    :ok
  end

  defp within_cap(project_id, seen) do
    missing = Map.drop(seen, Map.keys(first_seen(project_id, Map.keys(seen))))

    if missing == %{} do
      %{}
    else
      n = Repo.aggregate(from(r in Release, where: r.project_id == ^project_id), :count)
      missing |> Enum.take(max(@max_implicit - n, 0)) |> Map.new()
    end
  end

  defp valid?(v),
    do:
      is_binary(v) and v != "" and byte_size(v) <= @max_version and
        not String.contains?(v, <<0>>)

  # timestamp(6) columns take microsecond precision only
  defp usec(%DateTime{microsecond: {us, _}} = at), do: %{at | microsecond: {us, 6}}

  @doc "Creates a release (or returns the existing one with that version)."
  @spec create(String.t(), String.t(), DateTime.t() | nil) ::
          {:ok, Release.t()} | {:error, Error.t()}
  def create(project_id, version, at \\ nil) do
    if valid?(version) do
      :ok = ensure(project_id, %{version => at || DateTime.utc_now()})
      {:ok, Repo.get_by!(Release, project_id: project_id, version: version)}
    else
      {:error, Error.new(:invalid_input, "version must be 1..#{@max_version} bytes")}
    end
  end

  @forge_fields [:integration_id, :external_url, :commit_sha, :notes, :released_at, :prerelease]
  @max_notes 65_536

  @doc """
  Imports a forge release (14 §5.1): creates `version` (first seen = `released_at`, else now) or enriches the
  existing one in place (an SDK-created release keeps its first seen), with `source: "forge"` and `attrs`
  `integration_id`, `external_url`, `commit_sha`, `notes` (cut at 64 KiB), `released_at`, `prerelease`.
  `{:ok, release, :created | :updated | :unchanged}`.
  """
  @spec import_forge(String.t(), String.t(), map()) ::
          {:ok, Release.t(), :created | :updated | :unchanged} | {:error, Error.t()}
  def import_forge(project_id, version, attrs) do
    existed? =
      Repo.exists?(
        from r in Release, where: r.project_id == ^project_id and r.version == ^version
      )

    with {:ok, rel} <- create(project_id, version, attrs[:released_at]) do
      fields =
        attrs
        |> Map.take(@forge_fields)
        |> Map.update(:notes, nil, &notes/1)
        |> Map.update(:released_at, nil, &(&1 && usec(&1)))
        |> Map.put(:source, "forge")

      apply_forge(rel, Map.reject(fields, fn {k, v} -> Map.get(rel, k) == v end), existed?)
    end
  end

  defp apply_forge(rel, changes, _existed?) when changes == %{}, do: {:ok, rel, :unchanged}

  defp apply_forge(rel, changes, existed?) do
    rel = rel |> Ecto.Changeset.change(changes) |> Repo.update!()
    {:ok, rel, if(existed?, do: :updated, else: :created)}
  end

  defp notes(nil), do: nil
  defp notes(n) when byte_size(n) <= @max_notes, do: n

  defp notes(n), do: valid_prefix(binary_part(n, 0, @max_notes))

  # never end inside a UTF-8 sequence
  defp valid_prefix(bin) do
    if String.valid?(bin), do: bin, else: valid_prefix(binary_part(bin, 0, byte_size(bin) - 1))
  end

  @doc "A deleted forge release: the Ket release stays (crash history points at it), its `external_url` is cleared."
  @spec forget_url(String.t(), String.t()) :: :ok
  def forget_url(project_id, version) do
    from(r in Release, where: r.project_id == ^project_id and r.version == ^version)
    |> Repo.update_all(set: [external_url: nil, updated_at: DateTime.utc_now()])

    :ok
  end

  @doc "Records a deploy of `version` (created if new) to the environment."
  @spec deploy(String.t(), String.t(), String.t(), map()) ::
          {:ok, {ReleaseDeploy.t(), Release.t()}} | {:error, Error.t()}
  def deploy(project_id, env_id, version, attrs) do
    with :ok <- deploy_url(attrs[:url]),
         {:ok, rel} <- create(project_id, version) do
      now = DateTime.utc_now()

      deploy = %ReleaseDeploy{
        id: Ecto.UUID.load!(Ket.ID.uuid7()),
        release_id: rel.id,
        env_id: env_id,
        deployed_at: usec(attrs[:deployed_at] || now),
        url: attrs[:url],
        inserted_at: now
      }

      d = Repo.insert!(deploy)

      # 12 §7.4: a release deploy is a Grafana annotation (never blocks the marker)
      Ket.Integrations.annotate(%{project_id: project_id, env_id: env_id}, "releases", %{
        text: "Release #{version} deployed",
        at: d.deployed_at,
        tags: ["release:" <> String.slice(version, 0, 100)]
      })

      {:ok, {d, rel}}
    end
  end

  # the dashboard renders it as a link: http(s) only, like `issues.link`
  defp deploy_url(nil), do: :ok

  defp deploy_url(u) when is_binary(u) and byte_size(u) <= 2000 do
    case URI.new(u) do
      {:ok, %URI{scheme: s, host: h}} when s in ["http", "https"] and is_binary(h) and h != "" ->
        :ok

      _ ->
        deploy_url(:bad)
    end
  end

  defp deploy_url(_),
    do: {:error, Error.new(:invalid_input, "url must be an http(s) URL of at most 2000 bytes")}

  @doc """
  A page of the project's releases, newest first seen first; `query` matches a version substring, `version` one
  version exactly.
  """
  @spec list(String.t(), map()) :: {:ok, {[Release.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, params) do
    q = from(r in Release, where: r.project_id == ^project_id)

    q =
      case params[:query] do
        s when is_binary(s) and s != "" ->
          pattern = "%#{escape_like(s)}%"
          from(r in q, where: fragment("lower(?) LIKE lower(?) ESCAPE '\\'", r.version, ^pattern))

        _ ->
          q
      end

    q = if v = params[:version], do: from(r in q, where: r.version == ^v), else: q

    Page.query(q, [desc: :first_seen_at, desc: :id], params[:limit], params[:after])
  end

  @doc "The deploys of `release_ids` per release (`%{release_id => [ReleaseDeploy]}`, newest first, ≤ 20 each)."
  @spec deploys([String.t()]) :: map()
  def deploys([]), do: %{}

  def deploys(release_ids) do
    from(d in ReleaseDeploy,
      where: d.release_id in ^release_ids,
      order_by: [desc: d.deployed_at]
    )
    |> Repo.all()
    |> Enum.group_by(& &1.release_id)
    |> Map.new(fn {k, v} -> {k, Enum.take(v, 20)} end)
  end

  @doc "A page of one environment's deploys, newest first."
  @spec env_deploys(String.t(), map()) ::
          {:ok, {[ReleaseDeploy.t()], String.t() | nil}} | {:error, Error.t()}
  def env_deploys(env_id, params) do
    from(d in ReleaseDeploy, where: d.env_id == ^env_id)
    |> Page.query([desc: :deployed_at, desc: :id], params[:limit], params[:after])
  end

  @doc "Versions of releases by id."
  @spec versions([String.t()]) :: map()
  def versions([]), do: %{}

  def versions(ids),
    do: Repo.all(from(r in Release, where: r.id in ^ids, select: {r.id, r.version})) |> Map.new()

  @doc false
  def escape_like(s), do: String.replace(s, ~r/[\\%_]/, "\\\\\\0")
end
