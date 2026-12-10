defmodule Ket.Forges.Artifacts do
  @moduledoc """
  The debug artifact source (14 §6): files on the forge matched by rules go through the debug artifact pipeline
  (`Ket.Crashes.Artifacts` upload + finalize), so processing, lookup, the cache and the 180-day retention apply
  unchanged, and Ket's copy outlives the forge's expiry (GitHub 90 days, GitLab 30).

  Config: `rules` (≤ 20, first match wins) `{source: release_asset | ci_artifact | download, match: {name_glob,
  workflow?, job?, branch?, path?}, type: bundle | sourcemap | dsym | proguard | breakpad | elf | pdb | macho | pe |
  wasm | auto, release?: "{release}" | template, dist?, unzip?}`; `per_run_bytes` (default 5 GiB), `per_day_bytes`
  (20 GiB), `allow_external` (GitLab release links on another host). `path` picks one file of a GitLab job's
  artifacts. `{release}` is the Ket release of the forge release (through the release source's templates) or of the
  CI run's commit; a rule template may use `{tag}`, `{branch}`, `{sha}`.

  A sync lists the newest releases (assets), successful CI runs after the last one seen, or Downloads, and queues
  one `Ket.Forges.Jobs.FetchArtifact` per new file (a cursor of fetched keys, so a redelivered webhook or a re-run
  poll fetches nothing twice). A fetch downloads the file, skips it with a run warning `artifact_too_large` past
  the type's cap (bundle or source map 500 MiB, debug file 2 GiB) or the daily cap, dedupes by the forge's digest
  or SHA-256 against the project's uploads, unpacks zips (`unzip`, `auto`) within the 06 bundle limits (10 000
  entries, 2 GiB), and uploads each file with its type, release and checksum.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Crashes.Artifacts, as: CrashArtifacts
  alias Ket.Crashes.{DebugArtifactUpload, Release}
  alias Ket.{Error, Repo, Storage}
  alias Ket.Forges.{HTTP, Source}
  alias Ket.Forges.Releases, as: ForgeReleases
  alias Ket.Integrations.Integration

  @gib 1_073_741_824
  @sources ~w(release_asset ci_artifact download)
  @types ~w(bundle sourcemap dsym proguard breakpad elf pdb macho pe wasm auto)
  @max_entries 10_000
  @max_unpacked 2 * @gib
  @fetched_keep 1000
  @recent_releases 10

  @doc "Checks an artifact source config; `{:ok, config}` or `invalid_input`."
  @spec validate(module(), map()) :: {:ok, map()} | {:error, Error.t()}
  def validate(_mod, c) do
    unknown = Map.keys(c) -- ~w(rules per_run_bytes per_day_bytes allow_external)

    cond do
      unknown != [] ->
        invalid("unknown config keys: #{Enum.join(unknown, ", ")}")

      not rules?(c["rules"]) ->
        invalid("rules must be at most 20 rules with a source, a match and a type")

      not bytes?(c["per_run_bytes"]) ->
        invalid("per_run_bytes must be a positive number of bytes")

      not bytes?(c["per_day_bytes"]) ->
        invalid("per_day_bytes must be a positive number of bytes")

      c["allow_external"] not in [nil, true, false] ->
        invalid("allow_external must be a boolean")

      true ->
        {:ok, c}
    end
  end

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg, %{reason: "config"})}

  defp bytes?(nil), do: true
  defp bytes?(n), do: is_integer(n) and n > 0

  defp rules?(nil), do: true
  defp rules?(rules) when is_list(rules) and length(rules) <= 20, do: Enum.all?(rules, &rule?/1)
  defp rules?(_), do: false

  defp rule?(%{"source" => s, "type" => t} = r) when s in @sources and t in @types,
    do:
      match_keys?(r["match"] || %{}) and optional_string?(r["release"]) and
        optional_string?(r["dist"]) and
        r["unzip"] in [nil, true, false]

  defp rule?(_), do: false

  defp match_keys?(m) when is_map(m),
    do:
      Enum.all?(m, fn {k, v} -> k in ~w(name_glob workflow job branch path) and is_binary(v) end)

  defp match_keys?(_), do: false

  defp optional_string?(v), do: v == nil or is_binary(v)

  # --- sync -----------------------------------------------------------------------------------------------------------

  @doc "One poll of `s`: queue every new matching file. `{:ok, stats, cursor}`."
  @spec sync(Source.t(), map(), module()) :: {:ok, map(), map()} | {:error, String.t()}
  def sync(s, inst, mod) do
    with {:ok, files, last_run} <- candidates(s, inst, mod, s.config["rules"] || []) do
      fetched = MapSet.new(s.cursor["fetched"] || [])
      per_run = s.config["per_run_bytes"] || 5 * @gib

      {queued, stats} =
        files
        |> Enum.reject(&MapSet.member?(fetched, &1.key))
        |> Enum.reduce({[], %{"matched" => length(files), "queued" => 0, "warnings" => []}}, fn f,
                                                                                                {q,
                                                                                                 st} ->
          plan(f, q, st, per_run)
        end)

      for f <- Enum.reverse(queued), do: Ket.Forges.fetch_artifact(job_args(s, f))

      keys = Enum.map(queued, & &1.key) ++ (s.cursor["fetched"] || [])

      cursor = %{
        "fetched" => Enum.take(Enum.uniq(keys), @fetched_keep),
        "last_run_id" => last_run || s.cursor["last_run_id"]
      }

      {:ok, stats, Map.merge(s.cursor || %{}, cursor)}
    end
  end

  defp plan(f, queued, stats, per_run) do
    used = queued |> Enum.map(&(&1.size || 0)) |> Enum.sum()

    cond do
      f.expired ->
        {queued, warn(stats, "artifact_expired", f)}

      is_integer(f.size) and f.size > cap(f) ->
        {queued, warn(stats, "artifact_too_large", f)}

      is_integer(f.size) and used + f.size > per_run ->
        {queued, warn(stats, "run_cap_reached", f)}

      true ->
        {[f | queued], Map.update!(stats, "queued", &(&1 + 1))}
    end
  end

  defp warn(stats, code, f),
    do: Map.update!(stats, "warnings", &Enum.take([%{"code" => code, "file" => f.name} | &1], 20))

  defp cap(%{type: t, unzip: true}) when t != "bundle", do: @max_unpacked
  defp cap(%{type: "auto"}), do: @max_unpacked
  defp cap(%{type: t}), do: CrashArtifacts.max_bytes(t)

  defp job_args(s, f),
    do: %{
      source_id: s.id,
      key: f.key,
      url: f.url,
      name: f.name,
      type: f.type,
      release: f.release,
      dist: f.dist,
      unzip: f.unzip,
      path: f.path,
      digest: f.digest
    }

  @doc """
  The files the rules match now, without fetching (`{:ok, files, newest_run_id}`): `%{key, source, name, size, url,
  type, release, dist, unzip, path, digest, expired, rule}`. `opts[:releases]` limits the releases looked at.
  """
  @spec candidates(Source.t() | map(), map(), module(), [map()], keyword()) ::
          {:ok, [map()], String.t() | nil} | {:error, String.t()}
  def candidates(s, inst, mod, rules, opts \\ []) do
    by_source = Enum.group_by(Enum.with_index(rules), fn {r, _i} -> r["source"] end)

    with {:ok, assets} <- assets(s, inst, mod, by_source["release_asset"], opts),
         {:ok, ci, last_run} <- ci(s, inst, mod, by_source["ci_artifact"]),
         {:ok, dls} <- downloads(s, inst, mod, by_source["download"]) do
      {:ok, assets ++ ci ++ dls, last_run}
    end
  end

  defp assets(_s, _inst, _mod, nil, _opts), do: {:ok, []}

  defp assets(s, inst, mod, rules, opts) do
    case mod.releases(inst, s.repository, limit: Keyword.get(opts, :releases, @recent_releases)) do
      {:ok, releases, _etag} ->
        version = release_version(s.project_id, mod)

        {:ok,
         for(
           r <- Enum.take(releases, Keyword.get(opts, :releases, @recent_releases)),
           a <- r.assets,
           external_ok?(s, a),
           f =
             file("asset:#{r.id}:#{a.id}", "release_asset", a, %{
               tag: r.tag,
               release: version.(r.tag)
             }),
           m = match(f, rules),
           m != nil,
           do: m
         )}

      {:ok, :not_modified} ->
        {:ok, []}

      {:error, _} = e ->
        e
    end
  end

  # GitLab release links may point anywhere: only the same GitLab unless allowed
  defp external_ok?(s, a), do: Map.get(a, :same_host, true) or s.config["allow_external"] == true

  defp ci(_s, _inst, _mod, nil), do: {:ok, [], nil}

  defp ci(s, inst, mod, rules) do
    case mod.ci_artifacts(inst, s.repository, after: s.cursor["last_run_id"]) do
      {:ok, list} ->
        files =
          for a <- list,
              f = file("ci:#{a.id}", "ci_artifact", a, %{release: by_commit(s.project_id, a.sha)}),
              m = match(f, rules),
              m != nil,
              do: m

        last = list |> Enum.map(&String.to_integer(&1.run_id)) |> Enum.max(fn -> nil end)
        {:ok, files, last && Integer.to_string(last)}

      {:error, _} = e ->
        e
    end
  end

  defp downloads(_s, _inst, _mod, nil), do: {:ok, []}

  defp downloads(s, inst, mod, rules) do
    with {:ok, list} <- mod.downloads(inst, s.repository, []) do
      {:ok,
       for(
         d <- list,
         f = file("dl:#{d.id}", "download", d, %{}),
         m = match(f, rules),
         m != nil,
         do: m
       )}
    end
  end

  defp file(key, source, x, ctx),
    do: %{
      key: key,
      source: source,
      name: x.name,
      size: x[:size],
      url: x.url,
      digest: x[:digest],
      expired: x[:expired] == true,
      workflow: x[:workflow],
      job: x[:job],
      branch: x[:branch],
      sha: x[:sha],
      tag: ctx[:tag],
      release: ctx[:release]
    }

  # the first rule matching the file decides its type, release and unpacking
  defp match(f, rules),
    do:
      Enum.find_value(rules, fn {r, i} ->
        if matches?(r["match"] || %{}, f), do: matched(f, r, i)
      end)

  defp matches?(m, f) do
    ForgeReleases.glob?(m["name_glob"] || "*", f.name || "") and
      Enum.all?([{"workflow", f.workflow}, {"job", f.job}, {"branch", f.branch}], fn {k, v} ->
        m[k] in [nil, v]
      end)
  end

  defp matched(f, r, i) do
    m = r["match"] || %{}

    Map.merge(f, %{
      rule: i,
      type: r["type"],
      release: release(r["release"], f),
      dist: r["dist"],
      unzip: r["unzip"] == true,
      path: m["path"],
      url: if(m["path"] && f.source == "ci_artifact", do: f.url <> "/" <> m["path"], else: f.url)
    })
  end

  defp release(nil, f), do: f.release
  defp release("{release}", f), do: f.release

  defp release(t, f) do
    t
    |> String.replace("{release}", f.release || "")
    |> String.replace("{tag}", f.tag || "")
    |> String.replace("{branch}", f.branch || "")
    |> String.replace("{sha}", f.sha || "")
  end

  # the Ket version of a forge tag: the release source's templates when the project has one
  defp release_version(project_id, mod) do
    case Repo.get_by(Source, project_id: project_id, type: :release) do
      %Source{} = rs ->
        cfg = ForgeReleases.config(rs, mod)
        &ForgeReleases.version(cfg, &1)

      nil ->
        & &1
    end
  end

  defp by_commit(_project_id, nil), do: nil

  defp by_commit(project_id, sha) do
    Repo.one(
      from r in Release,
        where: r.project_id == ^project_id and r.commit_sha == ^sha,
        order_by: [desc: r.inserted_at],
        limit: 1,
        select: r.version
    )
  end

  @doc "Webhook events need nothing applied here: the artifact source syncs after them (`Ket.Forges.receive/3`)."
  @spec apply_event(Source.t(), map(), module(), term()) :: 0
  def apply_event(_s, _inst, _mod, _event), do: 0

  # --- fetch ----------------------------------------------------------------------------------------------------------

  @doc """
  Fetches one queued file (the `FetchArtifact` job) into the upload pipeline. `:ok` when uploaded, deduped or
  skipped (the reason in the source's warnings); `{:error, msg}` to retry a failed download.
  """
  @spec fetch(map()) :: :ok | {:error, String.t()}
  def fetch(%{"source_id" => id} = a) do
    with %Source{enabled: true} = s <- Repo.get(Source, id),
         %Integration{deleted_at: nil} = i <- Repo.get(Integration, s.integration_id),
         {:ok, inst, mod} <- install(i) do
      download(s, inst, mod, a)
    else
      _ -> :ok
    end
  end

  defp install(i) do
    case Map.fetch(Ket.Forges.kinds(), i.kind) do
      {:ok, mod} ->
        case Ket.Integrations.resolved(i, nil) do
          {:ok, inst} -> {:ok, inst, mod}
          _ -> :error
        end

      :error ->
        :error
    end
  end

  defp download(s, inst, mod, a) do
    type = a["type"]

    max =
      if type in ["auto"] or (a["unzip"] && type != "bundle"),
        do: @max_unpacked,
        else: CrashArtifacts.max_bytes(type)

    left = (s.config["per_day_bytes"] || 20 * @gib) - today_bytes(s)

    with {:ok, auth} <- mod.auth(inst),
         {:ok, bytes} <- HTTP.download(mod.base(inst), a["url"], auth, min(max, max(left, 0) + 1)) do
      if byte_size(bytes) > left,
        do: skipped(s, "day_cap_reached", a["name"]),
        else: store(s, a, bytes)
    else
      {:error, :too_large} ->
        skipped(s, if(left < max, do: "day_cap_reached", else: "artifact_too_large"), a["name"])

      {:error, msg} ->
        {:error, msg}
    end
  end

  defp today_bytes(s) do
    day = %{DateTime.utc_now() | hour: 0, minute: 0, second: 0, microsecond: {0, 6}}

    # summed here: libSQL's sum() over a prefixed-id table came back mistyped
    Repo.all(
      from u in DebugArtifactUpload,
        where:
          u.project_id == ^s.project_id and u.created_by == ^created_by(s) and
            u.inserted_at >= ^day,
        select: u.size_bytes
    )
    |> Enum.map(&(&1 || 0))
    |> Enum.sum()
  end

  defp created_by(s), do: "forge:" <> s.id

  defp store(s, a, bytes) do
    files = files(a, bytes)

    case files do
      {:error, code} ->
        skipped(s, code, a["name"])

      list ->
        for {name, type, data} <- list, do: upload(s, a, name, type, data)
        :ok
    end
  end

  # what to upload from one fetched file: `[{name, type, bytes}]`, or `{:error, warning}`
  defp files(%{"type" => "bundle"} = a, bytes), do: [{a["name"], "bundle", bytes}]

  defp files(%{"type" => "auto"} = a, bytes) do
    cond do
      zip?(bytes) -> with {:ok, entries} <- unzip(bytes), do: auto_entries(a, bytes, entries)
      t = auto_type(a["name"]) -> [{a["name"], t, bytes}]
      true -> {:error, "unknown_file_type"}
    end
  end

  defp files(%{"unzip" => true} = a, bytes) do
    with {:ok, entries} <- unzip(bytes) do
      glob = a["path"] || "*"

      for {n, d} <- entries,
          n = to_string(n),
          ForgeReleases.glob?(glob, n) or ForgeReleases.glob?(glob, Path.basename(n)),
          wanted?(a["type"], n),
          do: {n, a["type"], d}
    end
  end

  defp files(a, bytes), do: [{a["name"], a["type"], bytes}]

  # a zip with a manifest.json is a JS bundle (06 §2.5.4); otherwise each entry typed by its name
  defp auto_entries(a, bytes, entries) do
    if List.keymember?(entries, ~c"manifest.json", 0),
      do: [{a["name"], "bundle", bytes}],
      else:
        for({n, d} <- entries, t = auto_type(to_string(n)), t != nil, do: {to_string(n), t, d})
  end

  # a dSYM zip holds the DWARF file under Contents/Resources/DWARF; other types take every file
  defp wanted?("dsym", n), do: String.contains?(n, ".dSYM/Contents/Resources/DWARF/")
  defp wanted?(_type, _n), do: true

  @doc false
  def auto_type(name) do
    n = String.downcase(name)

    cond do
      String.contains?(n, ".dsym/contents/resources/dwarf/") -> "dsym"
      String.ends_with?(n, "mapping.txt") -> "proguard"
      String.ends_with?(n, ".sym") -> "breakpad"
      String.ends_with?(n, ".pdb") -> "pdb"
      String.ends_with?(n, [".so", ".debug"]) -> "elf"
      String.ends_with?(n, ".wasm") -> "wasm"
      String.ends_with?(n, ".dylib") -> "macho"
      true -> nil
    end
  end

  defp zip?(<<"PK", 3, 4, _::binary>>), do: true
  defp zip?(_), do: false

  # the 06 bundle limits: ≤ 10 000 entries, ≤ 2 GiB unpacked, checked from the central directory first
  # the central directory is checked against the entry and size limits before anything is extracted
  # sobelow_skip ["DOS.Zip"]
  defp unzip(bytes) do
    with {:ok, [_comment | entries]} <- :zip.list_dir(bytes),
         files =
           for({:zip_file, _n, info, _c, _o, _s} = e <- entries, elem(info, 2) == :regular, do: e),
         :ok <- within_limits(files),
         {:ok, list} <- :zip.unzip(bytes, [:memory]) do
      {:ok, Enum.reject(list, fn {n, _} -> unsafe?(to_string(n)) end)}
    else
      {:error, code} when is_binary(code) -> {:error, code}
      _ -> {:error, "invalid_zip"}
    end
  end

  defp within_limits(files) do
    total = files |> Enum.map(fn {:zip_file, _, info, _, _, _} -> elem(info, 1) end) |> Enum.sum()

    cond do
      length(files) > @max_entries -> {:error, "archive_too_many_entries"}
      total > @max_unpacked -> {:error, "artifact_too_large"}
      true -> :ok
    end
  end

  defp unsafe?(n), do: String.starts_with?(n, "/") or ".." in Path.split(n)

  defp upload(s, a, name, type, data) do
    sha = sha256(a, type, data)

    if duplicate?(s.project_id, sha, type, a["release"]) do
      :deduped
    else
      target = %{org_id: org_id(s), project_id: s.project_id, env_id: nil}

      attrs = %{
        type: type,
        name: Path.basename(name),
        release: a["release"],
        dist: a["dist"],
        size_bytes: byte_size(data),
        sha256: sha,
        source: "forge"
      }

      with {:ok, %{upload: u}} <- CrashArtifacts.create_upload(target, attrs, created_by(s)),
           {:ok, _} <- Storage.put(u.storage_key, data),
           {:ok, _} <- CrashArtifacts.finalize(s.project_id, u.id) do
        :uploaded
      else
        error ->
          Logger.warning("forge artifact #{a["key"]} not uploaded: #{inspect(error)}")
          :failed
      end
    end
  end

  # the forge's digest covers the file it served: it names the upload only when that file is uploaded whole
  defp sha256(%{"digest" => d, "unzip" => u, "type" => t}, type, _data)
       when is_binary(d) and u != true and t == type,
       do: d

  defp sha256(_a, _type, data), do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)

  # native files match crashes by debug id whatever the release; JS bundles by release too
  defp duplicate?(project_id, sha, type, release) do
    q =
      from u in DebugArtifactUpload,
        where: u.project_id == ^project_id and u.sha256 == ^sha and u.status != "failed"

    q =
      if type in ["bundle", "sourcemap"],
        do:
          if(release,
            do: from(u in q, where: u.release == ^release),
            else: from(u in q, where: is_nil(u.release))
          ),
        else: q

    Repo.exists?(q)
  end

  defp org_id(s), do: Ket.Tenancy.get_project(s.project_id).org_id

  defp skipped(s, code, name) do
    stats = s.stats || %{}
    warnings = Enum.take([%{"code" => code, "file" => name} | stats["warnings"] || []], 20)

    from(x in Source, where: x.id == ^s.id)
    |> Repo.update_all(set: [stats: Map.put(stats, "warnings", warnings)])

    :ok
  end

  # --- preview --------------------------------------------------------------------------------------------------------

  @doc """
  A dry run of `rules` (default: the source's) on the last 5 releases and the recent CI runs (`forges.preview_rules`):
  the files that would be fetched, with their type and release, and the ones a cap would skip. Nothing is fetched.
  """
  @spec preview(Source.t() | map(), map(), module(), [map()]) ::
          {:ok, [map()]} | {:error, String.t()}
  def preview(s, inst, mod, rules) do
    with {:ok, files, _} <- candidates(%{s | cursor: %{}}, inst, mod, rules, releases: 5) do
      {:ok,
       Enum.map(files, fn f ->
         status =
           cond do
             f.expired -> "expired"
             is_integer(f.size) and f.size > cap(f) -> "too_large"
             true -> "fetch"
           end

         Map.take(f, [:key, :source, :name, :size, :type, :release, :dist, :unzip, :rule])
         |> Map.put(:status, status)
       end)}
    end
  end
end
