defmodule Ket.Crashes.Spool do
  @moduledoc """
  The WAL blob spool (06 §2.3): attachment items are streamed to `<KET_WAL_DIR>/blobs/<att_id>` and fsynced
  before the crash's WAL record is appended (`sync/0` makes the new names durable), so an acked crash keeps its
  attachments across a node crash. The `Ket.Crashes.Envelope` sink.

  The spool is capped at `KET_CRASH_SPOOL_MAX_BYTES` (default 5 GiB): an attachment whose declared length does
  not fit is dropped as one item (`attachment_dropped`), the crash is still accepted. The byte count is a node
  `:atomics` counter, seeded from the directory on first use. Bytes are counted as they are written, not reserved
  at `open/1`, so a request killed mid-upload (the edge body deadline) leaves the counter equal to what is on disk.

  The pipeline uploads each spooled file to object storage and deletes it (`Ket.Crashes.Attachments.store/2`, via
  `delete/1`, which calls `release/1`). For files whose upload failed, `Ket.Crashes.Janitor` (edge role) runs
  `sweep/1` every 10 minutes: files older than `KET_CRASH_SPOOL_RETENTION_S` (default 7 days) are deleted and their
  bytes released, so the cap frees instead of dropping every attachment forever. A file is written within one
  request's body deadline, so a file that old is never still open.
  `status/0` is this node's usage, `cluster_status/0` every edge node's (Op `crashes.spool_status`).
  """

  @default_max 5 * 1024 * 1024 * 1024
  @default_retention_s 7 * 86_400
  @key {__MODULE__, :bytes}

  @doc "The spool directory."
  @spec dir() :: String.t()
  def dir do
    Path.join(Application.get_env(:ket, :ingest, [])[:wal_dir] || "wal", "blobs")
  end

  @doc false
  def open(headers) do
    size = headers["length"]

    with :ok <- fits(size),
         id = Ket.ID.generate("att"),
         path = Path.join(dir(), id),
         {:ok, fd} <- open_file(path) do
      {:ok, %{fd: fd, id: id, path: path, size: size, written: 0}}
    else
      _ -> :drop
    end
  end

  # path is the spool dir (under KET_WAL_DIR) plus a server-generated att_ id
  # sobelow_skip ["Traversal.FileModule"]
  defp open_file(path) do
    File.mkdir_p!(Path.dirname(path))
    :file.open(path, [:write, :raw, :binary, :exclusive])
  rescue
    _ -> :error
  end

  @doc false
  def write(h, data) do
    case :file.write(h.fd, data) do
      :ok ->
        n = IO.iodata_length(data)
        :atomics.add(counter(), 1, n)
        {:ok, %{h | written: h.written + n}}

      _ ->
        abort(h)
        :drop
    end
  end

  @doc false
  def close(h) do
    with :ok <- :file.datasync(h.fd), :ok <- :file.close(h.fd) do
      {:ok, %{id: h.id, path: h.path, size: h.written}}
    else
      _ ->
        abort(h)
        :drop
    end
  end

  @doc false
  def abort(h) do
    :file.close(h.fd)
    delete(%{path: h.path, size: h.written})
  end

  @doc "Removes a spooled file and gives its bytes back to the cap."
  @spec delete(%{path: String.t(), size: non_neg_integer()}) :: :ok
  # path comes from a ref close/1 returned (spool dir + generated id), never request data
  # sobelow_skip ["Traversal.FileModule"]
  def delete(%{path: path, size: size}) do
    if File.rm(path) == :ok, do: release(size)
    :ok
  end

  @doc "Makes the names of the files written so far durable (once per request, before the WAL append)."
  @spec sync() :: :ok | {:error, term()}
  def sync do
    if File.dir?(dir()), do: Ket.Wire.fsync_dir(dir()), else: :ok
  end

  @doc "Gives `bytes` back to the cap (a file left the spool)."
  @spec release(non_neg_integer()) :: :ok
  def release(bytes) do
    :atomics.sub(counter(), 1, bytes)
    :ok
  end

  @doc "Bytes in the spool, as counted."
  @spec used() :: integer()
  def used, do: :atomics.get(counter(), 1)

  # shortcut: concurrent uploads that each fit can together overshoot the cap by their sizes; a hard cap needs
  # reserving up front plus releasing on process death (a monitor), only if overshoot shows up in practice
  defp fits(size) do
    max = Application.get_env(:ket, :ingest, [])[:crash_spool_max_bytes] || @default_max
    if used() + size > max, do: :full, else: :ok
  end

  # shortcut: two first users racing both seed a counter and one is lost (a few in-flight bytes uncounted)
  defp counter do
    case :persistent_term.get(@key, nil) do
      nil ->
        ref = :atomics.new(1, signed: true)
        :atomics.put(ref, 1, scan(dir()))
        :persistent_term.put(@key, ref)
        ref

      ref ->
        ref
    end
  end

  defp scan(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.sum_by(names, &size(Path.join(dir, &1)))
      _ -> 0
    end
  end

  defp size(path) do
    case File.stat(path) do
      {:ok, %{size: s}} -> s
      _ -> 0
    end
  end

  @doc "The retention of a spooled file in seconds (`KET_CRASH_SPOOL_RETENTION_S`, default 7 days)."
  @spec retention_s() :: pos_integer()
  def retention_s,
    do: Application.get_env(:ket, :ingest, [])[:crash_spool_retention_s] || @default_retention_s

  @doc """
  Deletes spooled files whose mtime is more than `retention_s` seconds before `now` (unix seconds) and releases
  their bytes. Returns `%{deleted: n, bytes: n}` and emits `[:ket, :crashes, :spool]` with this node's usage.
  """
  @spec sweep(pos_integer(), integer()) :: %{deleted: non_neg_integer(), bytes: non_neg_integer()}
  # paths are listed from the spool dir itself
  # sobelow_skip ["Traversal.FileModule"]
  def sweep(retention_s \\ retention_s(), now \\ System.os_time(:second)) do
    # seed the counter before removing anything, or the seed would miss the file a release then subtracts
    used()
    cutoff = now - retention_s

    result =
      files()
      |> Enum.filter(fn {_path, _size, mtime} -> mtime < cutoff end)
      |> Enum.reduce(%{deleted: 0, bytes: 0}, fn {path, size, _}, acc ->
        if File.rm(path) == :ok do
          release(size)
          %{deleted: acc.deleted + 1, bytes: acc.bytes + size}
        else
          acc
        end
      end)

    s = status()
    :telemetry.execute([:ket, :crashes, :spool], %{bytes: s.used_bytes, files: s.files}, %{})
    result
  end

  @doc "This node's spool: counted bytes, the cap, the file count, the oldest file's mtime and the retention."
  @spec status() :: map()
  def status do
    files = files()

    oldest =
      case files do
        [] -> nil
        _ -> files |> Enum.map(&elem(&1, 2)) |> Enum.min() |> DateTime.from_unix!()
      end

    %{
      node: Atom.to_string(node()),
      used_bytes: used(),
      max_bytes: Application.get_env(:ket, :ingest, [])[:crash_spool_max_bytes] || @default_max,
      files: length(files),
      oldest_file_at: oldest,
      retention_s: retention_s()
    }
  end

  @doc "`status/0` of every edge node (5 s each); an unreachable node is `%{node, error}`."
  @spec cluster_status() :: [map()]
  def cluster_status do
    nodes = Ket.Cluster.members(:edge)

    nodes
    |> :erpc.multicall(__MODULE__, :status, [], 5_000)
    |> Enum.zip(nodes)
    |> Enum.map(fn
      {{:ok, s}, _node} -> s
      {_error, node} -> %{node: Atom.to_string(node), error: "unreachable"}
    end)
  end

  # {path, size, mtime (unix s)} of the spooled files
  defp files do
    dir = dir()

    case File.ls(dir) do
      {:ok, names} ->
        for name <- names,
            path = Path.join(dir, name),
            {:ok, %{type: :regular, size: size, mtime: mtime}} <- [File.stat(path, time: :posix)],
            do: {path, size, mtime}

      _ ->
        []
    end
  end

  @doc false
  # tests: forget the counter so the next use re-seeds it from the directory
  def reset, do: :persistent_term.erase(@key)
end
