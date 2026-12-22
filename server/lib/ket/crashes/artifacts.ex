defmodule Ket.Crashes.Artifacts do
  @moduledoc """
  Debug artifacts (06 §2.5.4): uploads, processing into symbolication caches, the project-scoped lookup index.

    * Upload: `create_upload/3` makes a `pending` `Ket.Crashes.DebugArtifactUpload` and a presigned `PUT` link
      (`Ket.Storage.presign_put/4`, 1 h) to `<org>/<prj>/project/debug-uploads/<yyyy>/<mm>/aup_….<ext>`;
      `finalize/2` checks the bytes arrived and queues `Ket.Crashes.Jobs.ProcessArtifact`. Caps: a bundle or a
      source map ≤ 500 MiB, a debug file ≤ 2 GiB.
    * Processing (`process/1`, on a `jobs` node): the sidecar (`Ket.Crashes.Symbolicator.process_artifact/1`)
      builds a SourceMapCache per source map of a bundle (paired with its minified file by the manifest's
      `sourcemap` header, a shared debug id, or `<file>.map`), a SymCache per object of a native debug file (a fat
      Mach-O gives one per arch) or a ProguardCache of a mapping. Each cache is stored at
      `…/project/debug-artifacts/<yyyy>/<mm>/art_….smc|.symc|.pgc` with a `Ket.Crashes.DebugArtifact` row. Bad
      input fails the upload with its error; an unavailable sidecar retries the job.
    * Bundle (`type: "bundle"`): a zip with `manifest.json` `{files: {<zip path>: {type: "minified_source" |
      "source_map", url?, debug_id?, headers?: {"debug-id", "sourcemap"}}}, release?, dist?}` (the Sentry
      artifact bundle shape; `ket sourcemaps upload` writes it). At most 10,000 entries and 2 GiB unpacked.
    * Lookup (`lookup/2`): by debug id, or by `release` + `dist` + path (`~/<path>`, the URL path of the minified
      file). Cached per `jobs` node in ETS (owned by `Ket.Crashes.Symbolizer`): 10 min, misses 60 s; `changed/1`
      (finalize, delete) clears the project's entries on every node over PubSub.
    * Retention: `prune/1` (daily, `Ket.Crashes.Jobs.PruneArtifacts`) removes artifacts unused for 180 days, their
      uploads once no artifact is left, and uploads never finalized after a day. `touch/1` sets `last_used_at` at
      most hourly per artifact and node.

  shortcut: processing and lookups read objects through `Ket.Storage.local_path/1` (the FS backend, shared by
  `jobs` nodes); the per-node cache download (`ensure_local`, 06 §2.5.2) lands with `Ket.Storage.S3`.
  """
  import Ecto.Query

  alias Ket.Crashes.{DebugArtifact, DebugArtifactUpload, Symbolicator, Symbolizer}
  alias Ket.Crashes.Jobs.ProcessArtifact
  alias Ket.{Error, Repo, Storage}

  require Logger

  @mib 1_048_576
  @bundle_max 500 * @mib
  @file_max 2048 * @mib
  @native ~w(dsym macho elf pe pdb breakpad wasm)
  @types ~w(bundle sourcemap proguard) ++ @native
  @url_ttl_s 3600
  @topic "ket:artifacts"
  @idx :ket_art_idx
  @ttl_ms 600_000
  @miss_ttl_ms 60_000
  @touch_ms 3_600_000
  @idx_max 100_000
  @max_entries 10_000
  @ext %{"sourcemapcache" => "smc", "symcache" => "symc", "proguard" => "pgc"}

  @doc "The upload types."
  def types, do: @types

  @doc "The native debug file types."
  def native_types, do: @native

  @doc "The byte cap of an upload of `type`."
  def max_bytes(type) when type in ["bundle", "sourcemap"], do: @bundle_max
  def max_bytes(_type), do: @file_max

  @doc false
  def topic, do: @topic

  # -- uploads

  @doc """
  Starts an upload in `target` (`org_id`, `project_id`): `attrs` `type` (required), `name` (the file name, or the
  URL of a lone source map's minified file), `release`, `dist`, `size_bytes` (when given, the link takes exactly
  that many bytes at most), and from the forge import (14 §6) `sha256` and `source`. Returns the upload, the `PUT` URL and its expiry.
  """
  @spec create_upload(map(), map(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def create_upload(target, attrs, created_by) do
    type = attrs[:type]
    max = max_bytes(type)

    cond do
      type not in @types ->
        {:error, Error.new(:invalid_input, "type must be one of #{Enum.join(@types, ", ")}")}

      is_integer(attrs[:size_bytes]) and attrs[:size_bytes] > max ->
        {:error, Error.new(:payload_too_large, "a #{type} upload is at most #{max} bytes")}

      true ->
        now = DateTime.utc_now()
        id = Ket.ID.generate("aup")
        key = Storage.key(scope(target), "debug-uploads", id, ext(type), now)
        cap = attrs[:size_bytes] || max

        upload =
          Repo.insert!(%DebugArtifactUpload{
            id: id,
            project_id: target.project_id,
            type: type,
            name: attrs[:name],
            release: attrs[:release],
            dist: attrs[:dist],
            sha256: attrs[:sha256],
            source: attrs[:source] || "api",
            storage_key: key,
            max_bytes: cap,
            created_by: created_by
          })

        {:ok, url} = Storage.presign_put(key, @url_ttl_s, max(cap, 1))
        {:ok, %{upload: upload, url: url, expires_at: DateTime.add(now, @url_ttl_s)}}
    end
  end

  @doc "One upload of the project."
  @spec get_upload(String.t(), String.t()) :: {:ok, DebugArtifactUpload.t()} | {:error, Error.t()}
  def get_upload(project_id, id) do
    case Repo.one(
           from(u in DebugArtifactUpload, where: u.project_id == ^project_id and u.id == ^id)
         ) do
      nil -> {:error, Error.new(:not_found, "no upload #{inspect(id)} in this project")}
      u -> {:ok, u}
    end
  end

  @doc """
  Queues a `pending` upload for processing once its bytes arrived (`conflict` before); an upload already queued or
  processed is returned as it is.
  """
  @spec finalize(String.t(), String.t()) :: {:ok, DebugArtifactUpload.t()} | {:error, Error.t()}
  def finalize(project_id, id) do
    with {:ok, u} <- get_upload(project_id, id) do
      if u.status == "pending", do: queue(u), else: {:ok, u}
    end
  end

  defp queue(u) do
    with {:ok, path} <- uploaded(u),
         %{size: size} <- File.stat!(path),
         {1, _} <-
           Repo.update_all(
             from(x in DebugArtifactUpload, where: x.id == ^u.id and x.status == "pending"),
             set: [status: "queued", size_bytes: size, updated_at: DateTime.utc_now()]
           ) do
      {:ok, _} = Oban.insert(ProcessArtifact.new(%{"upload_id" => u.id}))
      get_upload(u.project_id, u.id)
    else
      {0, _} -> get_upload(u.project_id, u.id)
      {:error, %Error{}} = e -> e
    end
  end

  defp uploaded(u) do
    case Storage.local_path(u.storage_key) do
      {:ok, path} -> {:ok, path}
      _ -> {:error, Error.new(:conflict, "nothing was uploaded to this upload's link yet")}
    end
  end

  # -- processing

  @doc """
  Builds the caches of a queued upload (the job). `:ok` when done or failed for good (bad input: the upload is
  `failed` with the error), `{:error, error}` to retry (the sidecar is unavailable).
  """
  @spec process(String.t()) :: :ok | {:error, Error.t()}
  # the work dir is KET_SYMCACHE_DIR joined with an aup_ id from our own row
  # sobelow_skip ["Traversal.FileModule"]
  def process(upload_id) do
    case Repo.get(DebugArtifactUpload, upload_id) do
      %DebugArtifactUpload{status: s} = u when s in ["queued", "processing"] ->
        u = set_status(u, "processing", nil)
        dir = Path.join([Symbolizer.work_dir(), "work", u.id])
        File.rm_rf(dir)

        try do
          u |> build(dir) |> finish(u)
        after
          File.rm_rf(dir)
        end

      _ ->
        :ok
    end
  end

  @doc "Marks an upload `failed` (the job's last attempt)."
  @spec fail(String.t(), String.t()) :: :ok
  def fail(upload_id, message) do
    case Repo.get(DebugArtifactUpload, upload_id) do
      nil -> :ok
      u -> set_status(u, "failed", message) && :ok
    end
  end

  defp finish({:ok, rows}, u) do
    replaced = from(a in DebugArtifact, where: a.upload_id == ^u.id)
    old_keys = Repo.all(from(a in replaced, where: not is_nil(a.cache_key), select: a.cache_key))

    Repo.transaction(fn ->
      Repo.delete_all(replaced)
      Repo.insert_all(DebugArtifact, rows)
      set_status(u, "done", nil, length(rows))
    end)

    # a reprocessed upload's previous caches are referenced by nothing now
    Enum.each(old_keys, &Storage.delete/1)
    changed(u.project_id)
    :ok
  end

  defp finish({:error, %Error{code: :unavailable} = e}, u) do
    set_status(u, "queued", e.message)
    {:error, e}
  end

  defp finish({:error, %Error{} = e}, u) do
    set_status(u, "failed", e.message)
    :ok
  end

  defp set_status(u, status, error, count \\ nil) do
    u
    |> Ecto.Changeset.change(
      status: status,
      error: error,
      artifact_count: count || u.artifact_count
    )
    |> Repo.update!()
  end

  # dir: see process/1
  # sobelow_skip ["Traversal.FileModule"]
  defp build(u, dir) do
    with {:ok, input} <- uploaded(u),
         :ok <- File.mkdir_p(dir) do
      case u.type do
        "bundle" -> bundle(u, input, dir)
        "sourcemap" -> sourcemap(u, input, nil, dir, %{url: u.name})
        type -> debug_file(u, type, input, dir)
      end
    else
      {:error, %Error{}} = e -> e
      {:error, reason} -> {:error, Error.new(:unavailable, "work dir: #{inspect(reason)}")}
    end
  end

  defp debug_file(u, type, input, dir) do
    with {:ok, %{"outputs" => outs} = res} <-
           Symbolicator.process_artifact(%{type: type, input: input, output_dir: dir}) do
      rows =
        Enum.map(outs, fn out ->
          row(u, out, res, %{kind: type, code_file: u.name, size: u.size_bytes})
        end)

      if Enum.any?(rows, &is_nil/1),
        do: drop_caches(Enum.reject(rows, &is_nil/1), storage_error()),
        else: {:ok, rows}
    end
  end

  defp sourcemap(u, map_path, js_path, dir, meta) do
    req = %{type: "sourcemap", input: map_path, output_dir: dir}
    req = if js_path, do: Map.put(req, :minified, js_path), else: req

    with {:ok, %{"outputs" => [out]} = res} <- Symbolicator.process_artifact(req) do
      url = meta[:url]

      case row(u, out, res, %{
             kind: "sourcemap",
             debug_id: meta[:debug_id],
             release: meta[:release] || u.release,
             dist: meta[:dist] || u.dist,
             path: url && normalize_path(url),
             code_file: url,
             size: File.stat!(map_path).size
           }) do
        nil -> storage_error()
        row -> {:ok, [row]}
      end
    end
  end

  # caches stored before a later step failed: no row will ever reference them
  defp drop_caches(rows, result) do
    Enum.each(rows, &Storage.delete(&1.cache_key))
    result
  end

  defp storage_error, do: {:error, Error.new(:unavailable, "a cache could not be stored")}

  # out["path"] is a cache the sidecar wrote under the work dir (its --allow check)
  # sobelow_skip ["Traversal.FileModule"]
  defp row(u, out, res, meta) do
    id = Ket.ID.generate("art")
    ext = Map.fetch!(@ext, out["type"])
    key = Storage.key(scope(u), "debug-artifacts", id, ext, DateTime.utc_now())

    case Storage.put(key, File.stream!(out["path"], 65_536)) do
      {:ok, _} ->
        %{
          id: id,
          project_id: u.project_id,
          upload_id: u.id,
          kind: meta.kind,
          debug_id: normalize_debug_id(meta[:debug_id] || out["debug_id"]),
          code_id: out["code_id"],
          arch: out["arch"],
          release: Map.get(meta, :release, u.release),
          dist: Map.get(meta, :dist, u.dist),
          path: meta[:path],
          code_file: meta[:code_file],
          storage_key: u.storage_key,
          cache_key: key,
          cache_format: res["cache_format"],
          size_bytes: meta[:size] || 0,
          features: out["features"] || [],
          inserted_at: DateTime.utc_now()
        }

      {:error, reason} ->
        Logger.error("debug artifact cache #{key} could not be stored: #{inspect(reason)}")
        nil
    end
  end

  # -- bundles

  # sobelow_skip ["Traversal.FileModule"]
  defp bundle(u, input, dir) do
    with {:ok, entries} <- zip_entries(input),
         xdir = Path.join(dir, "unzip"),
         :ok <- File.mkdir_p(xdir),
         # entries are inflated in chunks straight to xdir, never whole into this process's heap
         {:ok, handle} <-
           :zip.zip_open(String.to_charlist(input), [{:cwd, String.to_charlist(xdir)}]) do
      try do
        with {:ok, manifest} <- manifest(handle, entries) do
          meta = %{release: str(manifest["release"]), dist: str(manifest["dist"])}
          files = manifest_files(manifest, entries)
          maps = for {name, %{type: "source_map"} = f} <- files, do: {name, f}

          if maps == [],
            do: {:error, Error.new(:invalid_input, "the bundle has no source_map file")},
            else: bundle_maps(u, handle, maps, files, dir, meta)
        end
      after
        :zip.zip_close(handle)
      end
    else
      {:error, %Error{}} = e -> e
      {:error, _} -> {:error, Error.new(:invalid_input, "the bundle is not a zip file")}
    end
  end

  defp bundle_maps(u, handle, maps, files, dir, meta) do
    maps
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {{name, f}, i}, {:ok, acc} ->
      js = minified_for(name, f, files)

      with {:ok, map_path} <- extract(handle, name, Path.join(dir, "#{i}.map")),
           {:ok, js_path} <- maybe_extract(handle, js, Path.join(dir, "#{i}.js")),
           {:ok, rows} <-
             sourcemap(u, map_path, js_path, dir, %{
               release: meta.release,
               dist: meta.dist,
               debug_id: f.debug_id || (js && elem(js, 1).debug_id),
               url: (js && elem(js, 1).url) || String.replace_suffix(f.url, ".map", "")
             }) do
        {:cont, {:ok, rows ++ acc}}
      else
        {:error, %Error{} = e} ->
          {:halt, drop_caches(acc, {:error, %{e | message: "#{name}: #{e.message}"}})}
      end
    end)
  end

  # the minified file whose `sourcemap` header names this map, else one with the same debug id, else `<map>` - `.map`
  defp minified_for(map_name, map, files) do
    sources = for {n, %{type: "minified_source"} = f} <- files, do: {n, f}

    Enum.find(sources, fn {n, f} -> f.sourcemap && resolve(n, f.sourcemap) == map_name end) ||
      Enum.find(sources, fn {_, f} -> map.debug_id && f.debug_id == map.debug_id end) ||
      Enum.find(sources, fn {n, _} -> n <> ".map" == map_name end)
  end

  defp resolve(js_name, ref) do
    ref = String.trim_leading(ref, "./")

    case Path.dirname(js_name) do
      "." -> ref
      dir -> Path.join(dir, ref)
    end
  end

  defp zip_entries(input) do
    case :zip.list_dir(String.to_charlist(input)) do
      {:ok, list} ->
        entries =
          for {:zip_file, name, info, _comment, _offset, _comp} <- list,
              do: {List.to_string(name), elem(info, 1)}

        total = entries |> Enum.map(&elem(&1, 1)) |> Enum.sum()

        cond do
          length(entries) > @max_entries ->
            {:error, Error.new(:invalid_input, "the bundle has more than #{@max_entries} files")}

          total > @file_max ->
            {:error,
             Error.new(:invalid_input, "the bundle unpacks to more than #{@file_max} bytes")}

          true ->
            {:ok, Map.new(entries)}
        end

      {:error, _} ->
        {:error, Error.new(:invalid_input, "the bundle is not a zip file")}
    end
  end

  # a bundle comes from a trusted artifacts:write caller; zip_entries/1 caps the entry count and unpacked size first;
  # the manifest is unzipped under the work dir (bundle/3)
  # sobelow_skip ["DOS.Zip", "Traversal.FileModule"]
  defp manifest(handle, entries) do
    with true <- Map.has_key?(entries, "manifest.json"),
         {:ok, path} <- :zip.zip_get(~c"manifest.json", handle),
         {:ok, json} <- File.read(path),
         {:ok, %{"files" => %{}} = m} <- Jason.decode(json) do
      {:ok, m}
    else
      _ ->
        {:error,
         Error.new(:invalid_input, "the bundle needs a manifest.json with a files object")}
    end
  end

  # entries the manifest lists that exist in the zip, with safe names (no absolute paths, no "..")
  defp manifest_files(manifest, entries) do
    for {name, %{} = f} <- manifest["files"],
        Map.has_key?(entries, name),
        safe_name?(name),
        into: %{} do
      headers =
        for {k, v} <- map_or_empty(f["headers"]),
            is_binary(k),
            into: %{},
            do: {String.downcase(k), v}

      {name,
       %{
         type: f["type"],
         url: str(f["url"]) || "~/" <> name,
         debug_id: normalize_debug_id(f["debug_id"] || f["debugId"] || headers["debug-id"]),
         sourcemap: str(headers["sourcemap"] || f["sourcemap"])
       }}
    end
  end

  defp map_or_empty(%{} = m), do: m
  defp map_or_empty(_), do: %{}

  defp safe_name?(name),
    do: byte_size(name) <= 1024 and Path.type(name) == :relative and ".." not in Path.split(name)

  defp maybe_extract(_handle, nil, _to), do: {:ok, nil}
  defp maybe_extract(handle, {name, _f}, to), do: extract(handle, name, to)

  # `to` is under the work dir; names are checked by safe_name?/1; sizes as for manifest/2
  # sobelow_skip ["Traversal.FileModule", "DOS.Zip"]
  defp extract(handle, name, to) do
    case :zip.zip_get(String.to_charlist(name), handle) do
      {:ok, path} ->
        File.rename!(path, to)
        {:ok, to}

      _ ->
        {:error, Error.new(:invalid_input, "#{name} cannot be read from the bundle")}
    end
  end

  # -- reads

  @doc "A page of the project's live artifacts, newest first. Filters: `kind`, `release`, `debug_id`, `upload_id`."
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[DebugArtifact.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, filters, page) do
    filters
    |> Enum.reduce(live(project_id), fn
      {:kind, v}, q when is_binary(v) -> where(q, [a], a.kind == ^v)
      {:release, v}, q when is_binary(v) -> where(q, [a], a.release == ^v)
      {:debug_id, v}, q when is_binary(v) -> where(q, [a], a.debug_id == ^normalize_debug_id(v))
      {:upload_id, v}, q when is_binary(v) -> where(q, [a], a.upload_id == ^v)
      _, q -> q
    end)
    |> Repo.Page.query([desc: :inserted_at, desc: :id], page[:limit], page[:after])
  end

  @doc """
  A page of the project's uploads, newest first (the dashboard's upload status, #103). Filters: `status`, `type`,
  `release`.
  """
  @spec list_uploads(String.t(), map(), keyword()) ::
          {:ok, {[DebugArtifactUpload.t()], String.t() | nil}} | {:error, Error.t()}
  def list_uploads(project_id, filters, page) do
    filters
    |> Enum.reduce(from(u in DebugArtifactUpload, where: u.project_id == ^project_id), fn
      {:status, v}, q when is_binary(v) -> where(q, [u], u.status == ^v)
      {:type, v}, q when is_binary(v) -> where(q, [u], u.type == ^v)
      {:release, v}, q when is_binary(v) -> where(q, [u], u.release == ^v)
      _, q -> q
    end)
    |> Repo.Page.query([desc: :inserted_at, desc: :id], page[:limit], page[:after])
  end

  @doc "One live artifact of the project."
  @spec get(String.t(), String.t()) :: {:ok, DebugArtifact.t()} | {:error, Error.t()}
  def get(project_id, id) do
    case Repo.one(from(a in live(project_id), where: a.id == ^id)) do
      nil -> {:error, Error.new(:not_found, "no debug artifact #{inspect(id)} in this project")}
      a -> {:ok, a}
    end
  end

  @doc "Deletes an artifact: its cache object at once, the row soft-deleted (pruned later)."
  @spec delete(String.t(), String.t()) :: {:ok, DebugArtifact.t()} | {:error, Error.t()}
  def delete(project_id, id) do
    with {:ok, a} <- get(project_id, id) do
      a = a |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update!()
      if a.cache_key, do: Storage.delete(a.cache_key)
      changed(project_id)
      {:ok, a}
    end
  end

  defp live(project_id),
    do: from(a in DebugArtifact, where: a.project_id == ^project_id and is_nil(a.deleted_at))

  @doc """
  The newest live artifact for `key` in the project, or nil: `{:debug_id, id}` or `{:path, release, dist, path}`
  (`dist` nil matches rows without one). Cached per node (see the moduledoc).
  """
  @spec lookup(String.t(), tuple()) :: DebugArtifact.t() | nil
  def lookup(project_id, key) do
    now = System.monotonic_time(:millisecond)

    case cached(project_id, key, now) do
      {:hit, value} ->
        value

      :miss ->
        value = query(project_id, key)
        remember(project_id, key, value, now)
        value
    end
  end

  defp query(project_id, {:debug_id, id}) do
    case normalize_debug_id(id) do
      nil ->
        nil

      id ->
        Repo.one(
          from(a in live(project_id),
            where: a.debug_id == ^id,
            order_by: [desc: a.inserted_at],
            limit: 1
          )
        )
    end
  end

  defp query(project_id, {:path, release, dist, path})
       when is_binary(release) and is_binary(path) do
    q = from(a in live(project_id), where: a.release == ^release and a.path == ^path)
    q = if dist, do: where(q, [a], a.dist == ^dist), else: where(q, [a], is_nil(a.dist))
    Repo.one(from(a in q, order_by: [desc: a.inserted_at], limit: 1))
  end

  defp query(_project_id, _key), do: nil

  defp cached(project_id, key, now) do
    case :ets.lookup(@idx, {project_id, key}) do
      [{_, value, expires}] when expires > now -> {:hit, value}
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp remember(project_id, key, value, now) do
    if :ets.info(@idx, :size) > @idx_max, do: :ets.match_delete(@idx, {{:_, :_}, :_, :_})
    ttl = if value, do: @ttl_ms, else: @miss_ttl_ms
    :ets.insert(@idx, {{project_id, key}, value, now + ttl})
  rescue
    ArgumentError -> :ok
  end

  @doc "Clears the project's cached lookups on every node (an artifact was added or deleted)."
  @spec changed(String.t()) :: :ok
  def changed(project_id) do
    Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:art_changed, project_id})
  end

  @doc "Marks artifacts used (`last_used_at`), at most once an hour per artifact on this node."
  @spec touch([String.t()]) :: :ok
  def touch([]), do: :ok

  def touch(ids) do
    now = System.monotonic_time(:millisecond)
    due = Enum.filter(ids, &due?(&1, now))

    if due != [] do
      cutoff = DateTime.add(DateTime.utc_now(), -@touch_ms, :millisecond)

      Repo.update_all(
        from(a in DebugArtifact,
          where: a.id in ^due and (is_nil(a.last_used_at) or a.last_used_at < ^cutoff)
        ),
        set: [last_used_at: DateTime.utc_now()]
      )
    end

    :ok
  end

  defp due?(id, now) do
    case :ets.lookup(@idx, {:touch, id}) do
      [{_, _, until}] when until > now -> false
      _ -> :ets.insert(@idx, {{:touch, id}, true, now + @touch_ms})
    end
  rescue
    ArgumentError -> true
  end

  @doc """
  Retention: deletes artifacts unused for `days` (default `KET_DEBUG_ARTIFACT_RETENTION_DAYS`, 180) with their caches, soft-deleted rows older than a
  day, uploads left without artifacts (and their originals) and uploads never finalized after a day. Returns how
  many artifacts and uploads it removed.
  """
  @spec prune(pos_integer()) :: {:ok, %{artifacts: non_neg_integer(), uploads: non_neg_integer()}}
  def prune(days \\ Ket.Config.setting(:debug_artifact_retention_days)) do
    now = DateTime.utc_now()
    stale = prune_artifacts(DateTime.add(now, -days * 86_400), DateTime.add(now, -86_400))
    orphans = prune_uploads(DateTime.add(now, -86_400))
    for p <- Enum.uniq(Enum.map(stale, & &1.project_id)), do: changed(p)
    {:ok, %{artifacts: length(stale), uploads: length(orphans)}}
  end

  defp prune_artifacts(cutoff, day_ago) do
    stale =
      Repo.all(
        from(a in DebugArtifact,
          where:
            (is_nil(a.deleted_at) and
               ((is_nil(a.last_used_at) and a.inserted_at < ^cutoff) or a.last_used_at < ^cutoff)) or
              a.deleted_at < ^day_ago,
          limit: 5_000
        )
      )

    for a <- stale, is_nil(a.deleted_at) and a.cache_key, do: Storage.delete(a.cache_key)
    Repo.delete_all(from(a in DebugArtifact, where: a.id in ^Enum.map(stale, & &1.id)))
    stale
  end

  defp prune_uploads(day_ago) do
    # far past the job's last retry: a queued/processing upload this old is stuck
    stuck_ago = DateTime.add(day_ago, -2 * 86_400)

    orphans =
      Repo.all(
        from(u in DebugArtifactUpload,
          left_join: a in DebugArtifact,
          on: a.upload_id == u.id,
          where:
            is_nil(a.id) and
              ((u.status in ["done", "failed"] and u.updated_at < ^day_ago) or
                 (u.status == "pending" and u.inserted_at < ^day_ago) or
                 (u.status in ["queued", "processing"] and u.updated_at < ^stuck_ago)),
          limit: 5_000
        )
      )

    for u <- orphans, do: Storage.delete(u.storage_key)
    Repo.delete_all(from(u in DebugArtifactUpload, where: u.id in ^Enum.map(orphans, & &1.id)))
    orphans
  end

  # -- helpers

  @doc """
  The lookup path of a URL or file path: `~/<path>` without scheme, host, query or fragment
  (`https://app.example.com/assets/app.js?v=2` → `~/assets/app.js`); a `~/` path is kept.
  """
  @spec normalize_path(String.t()) :: String.t()
  def normalize_path("~/" <> _ = path), do: path

  def normalize_path(url) when is_binary(url) do
    path =
      case URI.parse(url) do
        %URI{scheme: s, path: p} when is_binary(s) and byte_size(s) > 1 -> p || "/"
        _ -> url |> String.split(["?", "#"], parts: 2) |> hd()
      end

    "~/" <> String.trim_leading(path, "/")
  end

  @doc "A debug id as a lowercase dashed UUID (plus `-<age>` when present), or nil."
  @spec normalize_debug_id(term()) :: String.t() | nil
  def normalize_debug_id(id) when is_binary(id) do
    with <<uuid::binary-32, age::binary>> <- id |> String.downcase() |> String.replace("-", ""),
         {:ok, _} <- Base.decode16(uuid, case: :lower),
         true <- age == "" or age =~ ~r/^[0-9a-f]{1,8}$/ do
      <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> = uuid
      base = Enum.join([a, b, c, d, e], "-")

      case String.trim_leading(age, "0") do
        "" -> base
        age -> base <> "-" <> age
      end
    else
      _ -> nil
    end
  end

  def normalize_debug_id(_), do: nil

  defp scope(%{storage_key: key}) do
    [org, prj | _] = String.split(key, "/")
    %{org_id: org, project_id: prj, env_id: "project"}
  end

  defp scope(%{org_id: org, project_id: prj}),
    do: %{org_id: org, project_id: prj, env_id: "project"}

  defp ext("bundle"), do: "zip"
  defp ext("sourcemap"), do: "map"
  defp ext("proguard"), do: "txt"
  defp ext(_), do: "bin"

  defp str(v) when is_binary(v) and v != "", do: v
  defp str(_), do: nil
end
