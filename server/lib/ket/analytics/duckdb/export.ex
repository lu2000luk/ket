defmodule Ket.Analytics.DuckDB.Export do
  @moduledoc """
  Export files on DuckDB (11 §4.4, capability `server_export: [:file]`): `COPY (<select>) TO '<path>'` writes a
  Parquet, CSV (with a header) or newline-delimited JSON file on the Ket node. The caller (`Ket.Pipelines.Export`)
  uploads it to the destination; DuckDB never loads `httpfs`, so a query downloads no extension.

  The statement's parameters are inlined as literals (`Ket.Analytics.Dialect.DuckDB.inline/2`): `COPY` is not a
  prepared statement.
  """
  alias Ket.Analytics.Dialect.DuckDB, as: Dialect
  alias Ket.Analytics.DuckDB.Conn

  @doc "Writes the rows of `{sql, params}` to `path` as `{format, compression}`; `{:ok, %{path, bytes}}`."
  @spec copy(reference, {iodata, map}, String.t(), {atom, atom}) ::
          {:ok, map} | {:error, term}
  # the path is the export's own file under the data volume or a temp dir (`Ket.Pipelines.Export`), never input
  # sobelow_skip ["Traversal.FileModule"]
  def copy(conn, {sql, params}, path, {format, compression}) do
    File.mkdir_p!(Path.dirname(path))

    stmt =
      "COPY (#{Dialect.inline(sql, params)}) TO #{Dialect.lit(path)} (#{options(format, compression)})"

    with {:ok, _} <- Conn.query(conn, stmt, [], :read),
         do: {:ok, %{path: path, bytes: File.stat!(path).size}}
  end

  @doc false
  def options(:parquet, c), do: "FORMAT parquet, COMPRESSION #{parquet(c)}"
  def options(:csv, c), do: "FORMAT csv, HEADER true, COMPRESSION #{file(c)}"
  def options(:jsonl, c), do: "FORMAT json, COMPRESSION #{file(c)}"

  defp parquet(c) when c in [nil, :none], do: "uncompressed"
  defp parquet(c) when c in [:gzip, :zstd, :snappy], do: Atom.to_string(c)

  defp file(c) when c in [nil, :none], do: "none"
  defp file(c) when c in [:gzip, :zstd], do: Atom.to_string(c)
end
