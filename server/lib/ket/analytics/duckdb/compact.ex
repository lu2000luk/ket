defmodule Ket.Analytics.DuckDB.Compact do
  @moduledoc """
  The DuckDB physical purge (11 §4.4, 06 §5.6.3; capability `physical_purge: :rewrite`). A DSR delete or
  pseudonymization (`mark: true`) marks its table in `ket_purge_pending` before it runs. DuckDB frees the blocks
  of deleted or overwritten rows without zeroing them (neither `CHECKPOINT` nor `VACUUM` does), so while any mark
  is pending the purge rebuilds the whole database into a fresh file (`Owner.rebuild/3`: `COPY FROM DATABASE`,
  which keeps keys, defaults, views and macros) with the marks cleared in the copy, and swaps it in. No erased
  value is left in the database file; the copies in `backups/` (`Ket.Analytics.DuckDB.Backup`) keep it until
  they rotate out.

  O(database) in time and disk, on the writer (ingest waits); it only runs in the weekly purge window when a DSR
  erased something.
  """
  alias Ket.Analytics.DuckDB.{Conn, Owner}

  @doc "Rebuilds the database when a mark is pending: `{:ok, true}`, `{:ok, false}` when nothing was, or an error."
  @spec run(GenServer.server()) :: {:ok, boolean} | {:error, term}
  def run(owner) do
    case Owner.write(
           owner,
           &Conn.query(&1, "SELECT 1 FROM ket_purge_pending LIMIT 1", [], :write)
         ) do
      {:ok, %{rows: []}} ->
        {:ok, false}

      {:ok, _} ->
        prepare = &Conn.exec!(&1, "DELETE FROM #{&2}.ket_purge_pending")
        with :ok <- Owner.rebuild(owner, prepare), do: {:ok, true}

      error ->
        error
    end
  end
end
