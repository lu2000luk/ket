defmodule Ket.Crashes.Spool do
  @moduledoc """
  The WAL blob spool (06 §2.3): attachment items are streamed to `<KET_WAL_DIR>/blobs/<att_id>` and fsynced
  before the crash's WAL record is appended (`sync/0` makes the new names durable), so an acked crash keeps its
  attachments across a node crash. The `Ket.Crashes.Envelope` sink.

  The spool is capped at `KET_CRASH_SPOOL_MAX_BYTES` (default 5 GiB): an attachment whose declared length does
  not fit is dropped as one item (`attachment_dropped`), the crash is still accepted. The byte count is a node
  `:atomics` counter, seeded from the directory on first use.

  shortcut: until #89 uploads spooled files to object storage and deletes them, nothing frees the spool: past the
  cap every attachment is dropped. #89 calls `release/1` for each file it removes.
  """

  @default_max 5 * 1024 * 1024 * 1024
  @key {__MODULE__, :bytes}

  @doc "The spool directory."
  @spec dir() :: String.t()
  def dir do
    Path.join(Application.get_env(:ket, :ingest, [])[:wal_dir] || "wal", "blobs")
  end

  @doc false
  def open(headers) do
    size = headers["length"]

    with :ok <- reserve(size),
         id = Ket.ID.generate("att"),
         path = Path.join(dir(), id),
         {:ok, fd} <- open_file(path, size) do
      {:ok, %{fd: fd, id: id, path: path, size: size}}
    else
      _ -> :drop
    end
  end

  defp open_file(path, size) do
    File.mkdir_p!(Path.dirname(path))

    case :file.open(path, [:write, :raw, :binary, :exclusive]) do
      {:ok, fd} ->
        {:ok, fd}

      error ->
        release(size)
        error
    end
  rescue
    _ ->
      release(size)
      :error
  end

  @doc false
  def write(h, data) do
    case :file.write(h.fd, data) do
      :ok ->
        {:ok, h}

      _ ->
        abort(h)
        :drop
    end
  end

  @doc false
  def close(h) do
    with :ok <- :file.datasync(h.fd), :ok <- :file.close(h.fd) do
      {:ok, %{id: h.id, path: h.path, size: h.size}}
    else
      _ ->
        abort(h)
        :drop
    end
  end

  @doc false
  def abort(h) do
    :file.close(h.fd)
    delete(h)
  end

  @doc "Removes a spooled file and gives its bytes back to the cap."
  @spec delete(%{path: String.t(), size: non_neg_integer()}) :: :ok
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

  defp reserve(size) do
    max = Application.get_env(:ket, :ingest, [])[:crash_spool_max_bytes] || @default_max
    ref = counter()

    if :atomics.add_get(ref, 1, size) > max do
      :atomics.sub(ref, 1, size)
      :full
    else
      :ok
    end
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

  @doc false
  # tests: forget the counter so the next use re-seeds it from the directory
  def reset, do: :persistent_term.erase(@key)
end
