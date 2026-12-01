defmodule Ket.Analytics.DuckDB.Compact do
  @moduledoc """
  The DuckDB physical purge (11 §4.4, 06 §5.6.3; capability `physical_purge: :rewrite`): a DELETE only marks rows
  in a row group's deletion vector, so their bytes stay in the file until the row group is rewritten. A table a
  DELETE marked (`ket_purge_pending`) is rewritten in one transaction on the writer: its live rows are copied to a
  temp table, every row is deleted, the copy is inserted back, the mark goes. The following `CHECKPOINT` drops the
  row groups that are now fully deleted, so no erased value is left in the database file.

  As built (#195): a delete-and-reinsert instead of `CREATE TABLE t__new AS …` plus a swap, so the table keeps its
  primary key, defaults and the views and the `ket_canon` macro over it. O(table) in time and temp space (spilled
  to `temp_directory`), acceptable at DuckDB's single-node scale.
  """
  alias Ket.Analytics.DuckDB.{Conn, Writer}

  @doc "Rewrites `table` when a DELETE marked it: `{:ok, true}`, or `{:ok, false}` when it had nothing to purge."
  @spec run(reference, String.t()) :: {:ok, boolean}
  def run(conn, table) do
    %{rows: rows} =
      Conn.exec!(conn, "SELECT 1 FROM ket_purge_pending WHERE table_name = $1", [table])

    if rows == [], do: {:ok, false}, else: rewrite(conn, table)
  end

  defp rewrite(conn, table) do
    t = Writer.q(table)
    Conn.exec!(conn, "BEGIN TRANSACTION")
    Conn.exec!(conn, "CREATE OR REPLACE TEMP TABLE ket_compact AS SELECT * FROM #{t}")
    Conn.exec!(conn, "DELETE FROM #{t}")
    Conn.exec!(conn, "INSERT INTO #{t} SELECT * FROM temp.ket_compact")
    Conn.exec!(conn, "DROP TABLE temp.ket_compact")
    Conn.exec!(conn, "DELETE FROM ket_purge_pending WHERE table_name = $1", [table])
    Conn.exec!(conn, "COMMIT")
    {:ok, true}
  end
end
