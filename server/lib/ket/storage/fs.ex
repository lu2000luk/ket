defmodule Ket.Storage.FS do
  @moduledoc """
  Local filesystem backend of `Ket.Storage` (01 §7.6): the object of `key` is the file `<root>/<key>`. `put/3`
  writes `<file>.tmp-<random>`, fsyncs and renames it into place, so a reader sees the old or the new object,
  never a partial one.
  """
  @behaviour Ket.Storage

  # the sobelow skips below: every path is `root` joined with a key contained/2 accepted
  @impl true
  # sobelow_skip ["Traversal.FileModule"]
  def put(root, key, data) do
    with {:ok, path} <- contained(root, key),
         tmp = path <> ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false),
         :ok <- File.mkdir_p(Path.dirname(path)),
         {:ok, fd} <- :file.open(tmp, [:write, :raw, :binary, :exclusive]) do
      fd |> write(data) |> commit(tmp, path)
    end
  end

  defp commit({:ok, bytes}, tmp, path), do: with(:ok <- File.rename(tmp, path), do: {:ok, bytes})

  # sobelow_skip ["Traversal.FileModule"]
  defp commit(error, tmp, _path) do
    File.rm(tmp)
    error
  end

  defp write(fd, data) do
    bytes = write_all(fd, data)
    with :ok <- :file.sync(fd), do: {:ok, bytes}
  rescue
    e -> {:error, e}
  catch
    kind, reason -> {:error, {kind, reason}}
  after
    :file.close(fd)
  end

  defp write_all(fd, data) when is_binary(data) or is_list(data) do
    :ok = :file.write(fd, data)
    IO.iodata_length(data)
  end

  defp write_all(fd, stream) do
    Enum.reduce(stream, 0, fn chunk, n ->
      :ok = :file.write(fd, chunk)
      n + IO.iodata_length(chunk)
    end)
  end

  @impl true
  # sobelow_skip ["Traversal.FileModule"]
  def get(root, key), do: with({:ok, path} <- contained(root, key), do: File.read(path))

  @impl true
  # sobelow_skip ["Traversal.FileModule"]
  def delete(root, key) do
    with {:ok, path} <- contained(root, key) do
      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        error -> error
      end
    end
  end

  @impl true
  # `:all`: every key under the root (instance backups, 13 §3.2)
  def list(root, :all, opts), do: {:ok, keys(root, root, Keyword.get(opts, :limit, 1000))}

  def list(root, prefix, opts) do
    with {:ok, base} <- contained(root, prefix),
         do: {:ok, keys(root, base, Keyword.get(opts, :limit, 1000))}
  end

  defp keys(root, base, limit) do
    [base, Path.join(base, "**")]
    |> Enum.flat_map(&Path.wildcard/1)
    |> Enum.filter(&File.regular?/1)
    |> Enum.reject(&String.contains?(&1, ".tmp-"))
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.uniq()
    |> Enum.sort()
    |> then(&if limit == :infinity, do: &1, else: Enum.take(&1, limit))
  end

  @impl true
  # tmp comes from a wildcard under the configured root, never from request input
  # sobelow_skip ["Traversal.FileModule"]
  def sweep_partial(root, kind, older_than_s) do
    cutoff = System.os_time(:second) - older_than_s

    # <org>/<project>/<env>/<kind>/<yyyy>/<mm>/<name>.tmp-<random> (Ket.Storage.key/5)
    [root, "*", "*", "*", kind, "*", "*", "*.tmp-*"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.count(fn tmp ->
      match?({:ok, %{mtime: m}} when m < cutoff, File.stat(tmp, time: :posix)) and
        File.rm(tmp) == :ok
    end)
  end

  @impl true
  def local_path(root, key) do
    with {:ok, path} <- contained(root, key) do
      if File.regular?(path), do: {:ok, path}, else: {:error, :enoent}
    end
  end

  # defence in depth: `Ket.Storage` validates keys before calling a backend, and this backend never touches a path
  # outside `root` even when called directly
  defp contained(root, key) do
    if Ket.Storage.valid_key?(key), do: {:ok, Path.join(root, key)}, else: {:error, :invalid_key}
  end
end
