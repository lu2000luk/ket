defmodule Ket.Analytics.DuckDB.Backup do
  @moduledoc """
  Backups of the DuckDB file (11 §4.1, §7.2): `CHECKPOINT` (the WAL is folded into the file), then a copy of the
  file under the writer lock (no write runs meanwhile, so the copy is consistent), written as `.part` and renamed.
  Kept in `backups/` next to the database file (`:dir` overrides), the newest `:keep` (default 2) copies stay.
  Restore: stop Ket, replace the database file with a copy, start Ket.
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

    Conn.exec!(conn, "CHECKPOINT")
    File.mkdir_p!(dir)
    File.cp!(path, dest <> ".part")
    File.rename!(dest <> ".part", dest)
    prune(dir, Path.basename(path, ".duckdb"), Keyword.get(opts, :keep, 2))
    {:ok, dest}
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
