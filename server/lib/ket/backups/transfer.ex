defmodule Ket.Backups.Transfer do
  @moduledoc """
  Backup files in and out over presigned URLs (13 §6.6).

    * **Download** (`backups.download`): a presigned `GET /api/v1/objects/<token>` (`Ket.Storage.presign_get/3`,
      key `_backups/<bkp_id>.ketbak`, 1 h) that `KetWeb.Objects` serves from `source/1`: the staged or local file,
      or the remote object streamed from its destination; `Range` resumes a broken download.
    * **Upload for restore** (`backups.upload_url`): a presigned `PUT /api/v1/uploads/<token>` (key
      `_backups/uploads/<upl_id>`, 24 h) that `KetWeb.Uploads` writes in `Content-Range` chunks of at most 64 MiB
      into a staging file; `bytes */<total>` asks how much arrived, so an interrupted upload resumes there. The last
      chunk checks the file (magic, version, header, `processedHash` streaming) and registers it in the catalog as
      `source: upload` (status ok, staged until deleted).
  """
  alias Ket.Backups.{Backup, Destination, Format}
  alias Ket.ObjectStore.S3

  @ok ~w(ok ok_with_warnings)
  @download_ttl 3_600
  @upload_ttl 86_400
  @max_chunk 64 * 1_048_576
  @max_upload 1_099_511_627_776
  @upload_id ~r/\Aupl_[0-9a-f]{24}\z/
  @backup_file ~r/\A(bkp_[0-9a-z]{26})\.ketbak\z/

  @doc "The largest chunk one `PUT` may carry."
  @spec max_chunk() :: pos_integer()
  def max_chunk, do: @max_chunk

  # --- download ---------------------------------------------------------------------------------------------------

  @doc "A presigned download URL of a finished catalog row: `%{url, expires_at, filename, size}`."
  @spec download_url(Backup.t(), keyword()) :: {:ok, map()} | {:error, Ket.Error.t()}
  def download_url(row, opts \\ [])

  def download_url(%Backup{status: s} = row, opts) when s in @ok do
    with :ok <- present(row, opts) do
      name = row.id <> ".ketbak"
      {:ok, url} = Ket.Storage.presign_get("_backups/" <> name, @download_ttl, filename: name)

      {:ok,
       %{
         url: url,
         filename: name,
         size: size(row),
         expires_at:
           DateTime.utc_now() |> DateTime.add(@download_ttl) |> DateTime.truncate(:second)
       }}
    end
  end

  def download_url(%Backup{}, _opts),
    do: {:error, Ket.Error.new(:conflict, "only finished backups can be downloaded")}

  # sobelow_skip ["Traversal.FileModule"]
  defp present(row, opts) do
    if Destination.local?(row.destination) and
         not File.regular?(Destination.local_path(row, opts)),
       do: {:error, Ket.Error.new(:gone, "the backup file is no longer on the node")},
       else: :ok
  end

  defp size(%Backup{processed_bytes: n}) when is_integer(n), do: n + Format.region_size()
  defp size(_), do: nil

  @doc """
  What a download token's key names (`KetWeb.Objects`): `{:file, path}` for a file on the node, `{:remote, s3, key}`
  for one at an integration destination, or `{:error, :not_found}`.
  """
  @spec source(String.t(), keyword()) ::
          {:file, Path.t()} | {:remote, term(), String.t()} | {:error, :not_found}
  def source("_backups/" <> name, opts \\ []) do
    with [_, id] <- Regex.run(@backup_file, name),
         %Backup{status: s} = row when s in @ok <- Ket.Repo.get(Backup, id) do
      located(row, opts)
    else
      _ -> {:error, :not_found}
    end
  end

  defp located(row, opts) do
    with false <- Destination.local?(row.destination),
         {:ok, s3} <- Destination.store(Destination.target(row), row.destination) do
      {:remote, s3, row.location}
    else
      true -> {:file, Destination.local_path(row, opts)}
      _ -> {:error, :not_found}
    end
  end

  @doc "The size of a remote backup file (`HeadObject`)."
  @spec remote_size(term(), String.t()) :: {:ok, non_neg_integer()} | {:error, Ket.Error.t()}
  def remote_size(s3, key) do
    with {:ok, %{size: n}} when is_integer(n) <- S3.head(s3, key), do: {:ok, n}
  end

  @doc "Streams bytes `first..last` of a remote backup file: `fun.(chunk, acc)` per chunk; `{:ok, acc}`."
  @spec stream_remote(term(), String.t(), {non_neg_integer(), non_neg_integer()}, acc, (binary(),
                                                                                        acc ->
                                                                                          acc)) ::
          {:ok, acc} | {:error, Ket.Error.t()}
        when acc: term()
  def stream_remote(s3, key, range, acc, fun) do
    with {:ok, acc, _} <- S3.stream(s3, key, acc, fun, range: range),
         do: {:ok, acc}
  end

  @doc "True for a storage key a backup download or upload token names."
  @spec key?(String.t()) :: boolean()
  def key?(key), do: String.starts_with?(key, "_backups/")

  # --- upload -----------------------------------------------------------------------------------------------------

  @doc """
  A presigned chunked upload URL for org `org_id` (`backups.upload_url`): `%{url, upload_id, expires_at,
  max_chunk_bytes}`. Opts: `staging_dir`.
  """
  @spec upload_url(String.t(), String.t(), keyword()) :: {:ok, map()}
  # sobelow_skip ["Traversal.FileModule"]
  def upload_url(org_id, created_by, opts \\ []) do
    id = "upl_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    dir = uploads_dir(opts)
    File.mkdir_p!(dir)

    meta = %{
      "org_id" => org_id,
      "created_by" => created_by,
      "created_at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    File.write!(Path.join(dir, id <> ".json"), Jason.encode!(meta))
    File.write!(Path.join(dir, id <> ".partial"), "")
    {:ok, url} = Ket.Storage.presign_put("_backups/uploads/" <> id, @upload_ttl, @max_upload)

    {:ok,
     %{
       url: url,
       upload_id: id,
       max_chunk_bytes: @max_chunk,
       expires_at: DateTime.utc_now() |> DateTime.add(@upload_ttl) |> DateTime.truncate(:second)
     }}
  end

  defp uploads_dir(opts), do: Path.join(Ket.Backups.staging_dir(opts), "uploads")

  @doc "Deletes the files of uploads whose token expired by `now` (the minute tick); returns how many."
  @spec expire_uploads(DateTime.t(), keyword()) :: non_neg_integer()
  # sobelow_skip ["Traversal.FileModule"]
  # the paths are the upload directory's own listing, filtered by the upload id pattern
  def expire_uploads(now, opts \\ []) do
    dir = uploads_dir(opts)
    cutoff = DateTime.add(now, -@upload_ttl)

    for file <- ls(dir),
        id = Path.rootname(file),
        Path.extname(file) == ".json" and id =~ @upload_id,
        expired_upload?(Path.join(dir, file), cutoff),
        reduce: 0 do
      n ->
        File.rm(Path.join(dir, id <> ".partial"))
        File.rm(Path.join(dir, file))
        n + 1
    end
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, files} -> files
      {:error, _} -> []
    end
  end

  # path is a file listed in the staging uploads dir whose name matched @upload_id, not user input
  # sobelow_skip ["Traversal.FileModule"]
  defp expired_upload?(path, cutoff) do
    with {:ok, json} <- File.read(path),
         {:ok, %{"created_at" => at}} <- Jason.decode(json),
         {:ok, t, _} <- DateTime.from_iso8601(at) do
      DateTime.compare(t, cutoff) != :gt
    else
      _ -> false
    end
  end

  @doc "The state of the upload a token's key names: `{:ok, %{id, path, meta, received}}` or `{:error, :not_found}`."
  @spec upload_state(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found}
  # sobelow_skip ["Traversal.FileModule"]
  def upload_state("_backups/uploads/" <> id, opts \\ []) do
    dir = uploads_dir(opts)
    path = Path.join(dir, id <> ".partial")

    with true <- id =~ @upload_id,
         {:ok, json} <- File.read(Path.join(dir, id <> ".json")),
         {:ok, meta} <- Jason.decode(json),
         {:ok, %File.Stat{size: size}} <- File.stat(path) do
      {:ok, %{id: id, path: path, meta: meta, received: size, dir: dir}}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Writes `data` (an enumerable of binaries, consumed here) at `offset` of the upload, which must be the bytes
  received so far (a resent or skipped range is `{:error, {:offset, received}}`); at most `limit` bytes. Returns
  the new size.
  """
  @spec write(map(), non_neg_integer(), Enumerable.t(), pos_integer()) ::
          {:ok, non_neg_integer()} | {:error, {:offset, non_neg_integer()} | :too_large}
  # sobelow_skip ["Traversal.FileModule"]
  def write(%{received: received}, offset, _data, _limit) when offset != received,
    do: {:error, {:offset, received}}

  def write(%{path: path}, offset, data, limit) do
    {:ok, fd} = :file.open(path, [:raw, :binary, :read, :write])

    try do
      {:ok, _} = :file.position(fd, offset)

      n =
        Enum.reduce(data, 0, fn chunk, n ->
          n = n + byte_size(chunk)
          if n > limit, do: throw(:too_large)
          :ok = :file.write(fd, chunk)
          n
        end)

      {:ok, offset + n}
    catch
      :too_large ->
        {:ok, _} = :file.position(fd, offset)
        :ok = :file.truncate(fd)
        {:error, :too_large}
    after
      :file.close(fd)
    end
  end

  @doc """
  Finishes an upload: checks the file (`Ket.Backups.Format.verify/2` without a key: header and `processedHash`),
  moves it into the staging directory and registers it (`source: upload`, status ok) under the uploading org with
  the file's scope. A file that does not check out is deleted.
  """
  @spec finish(map(), keyword()) :: {:ok, Backup.t()} | {:error, Ket.Error.t()}
  # sobelow_skip ["Traversal.FileModule"]
  def finish(%{id: id, path: path, meta: meta, dir: dir}, opts \\ []) do
    case Format.verify(path) do
      {:ok, report} ->
        row = register(report.header, meta)
        File.rename!(path, Destination.local_path(row, opts))
        File.rm(Path.join(dir, id <> ".json"))
        {:ok, row}

      {:error, e} ->
        File.rm(path)
        File.rm(Path.join(dir, id <> ".json"))
        {:error, e}
    end
  end

  defp register(h, meta) do
    scope = h["scope"] || %{}
    now = DateTime.utc_now()
    id = Ket.ID.generate("bkp")

    Ket.Repo.insert!(%Backup{
      id: id,
      org_id: meta["org_id"],
      project_id: scope["projectId"],
      env_id: scope["envId"],
      scope: scope["kind"] || "instance",
      source: "upload",
      status: "ok",
      destination: %{"kind" => "staging"},
      location: id <> ".ketbak",
      processed_bytes: h["processedSize"],
      raw_bytes: h["rawSize"],
      processed_sha256: sha(h["processedHash"]),
      raw_sha256: sha(h["rawHash"]),
      header: h,
      consistency: h["consistency"],
      cut_at: time(h["cutAt"]),
      started_at: now,
      finished_at: now,
      created_by: meta["created_by"] || "upload"
    })
  end

  defp sha("sha256:" <> hex), do: Base.decode16!(hex, case: :lower)
  defp sha(_), do: nil

  defp time(nil), do: nil

  defp time(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> DateTime.add(t, 0, :microsecond)
      _ -> nil
    end
  end
end
