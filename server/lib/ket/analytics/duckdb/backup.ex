defmodule Ket.Analytics.DuckDB.Backup do
  @moduledoc """
  Backups of the DuckDB file (11 §4.1, §7.2): `CHECKPOINT` (the WAL is folded into the file), then a copy of the
  file under the writer lock (no write runs meanwhile, so the copy is consistent), written as `.part` and renamed.
  Kept in `backups/` next to the database file (`:dir` overrides), the newest `:keep` (default 2) copies stay.
  An open read transaction delays the checkpoint (`:checkpoint_retries`, default 5, 2 s apart), then
  `FORCE CHECKPOINT` aborts it. Restore: stop Ket, replace the database file with a copy, start Ket.
  """

  alias Ket.Analytics.DuckDB.{Conn, Owner}

  @doc "Writes one backup through `owner`; `{:ok, path}`."
  @spec run(GenServer.server(), keyword) :: {:ok, String.t()} | {:error, term}
  def run(owner, opts \\ []) do
    case Owner.path(owner) do
      nil -> {:error, :analytics_not_running}
      path -> Owner.write(owner, &copy(&1, path, opts), :infinity)
    end
  end

  # the database file and the backups dir are operator config (KET_DUCKDB_PATH), not request input
  # sobelow_skip ["Traversal.FileModule"]
  defp copy(conn, path, opts) do
    dir = opts[:dir] || Path.join(Path.dirname(path), "backups")
    stamp = DateTime.utc_now() |> DateTime.to_iso8601(:basic) |> String.replace(~r/[^0-9TZ]/, "")
    dest = Path.join(dir, "#{Path.basename(path, ".duckdb")}-#{stamp}.duckdb")

    checkpoint!(conn, Keyword.get(opts, :checkpoint_retries, 5))
    File.mkdir_p!(dir)

    try do
      File.cp!(path, dest <> ".part")
      File.rename!(dest <> ".part", dest)
    rescue
      e ->
        # a failed copy (disk full) leaves no database-sized orphan
        File.rm(dest <> ".part")
        reraise e, __STACKTRACE__
    end

    prune(dir, Path.basename(path, ".duckdb"), Keyword.get(opts, :keep, 2))
    {:ok, dest}
  end

  # a read transaction open on another connection refuses a plain CHECKPOINT: retry 2 s apart (the writer lock
  # holds new writes off meanwhile), then FORCE, which aborts those reads, so the copy has every committed row
  defp checkpoint!(conn, retries) do
    case Conn.query(conn, "CHECKPOINT", [], :write) do
      {:ok, _} ->
        :ok

      {:error, %{message: m} = e} ->
        cond do
          not (m =~ "other transactions") ->
            raise e

          retries > 0 ->
            Process.sleep(2_000)
            checkpoint!(conn, retries - 1)

          true ->
            Conn.exec!(conn, "FORCE CHECKPOINT")
            :ok
        end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp prune(dir, base, keep) do
    dir
    |> Path.join("#{base}-*.duckdb")
    |> Path.wildcard()
    |> Enum.sort(:desc)
    |> Enum.drop(keep)
    |> Enum.each(&File.rm/1)
  end
end
