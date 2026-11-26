defmodule Ket.Analytics.Doris.Export do
  @moduledoc """
  Batch exports on Doris (11 §4.4, capability `server_export: [:s3]`), for `Ket.Pipelines.Export.Local`:

    * `outfile/4`: a Parquet export to an S3 (or S3-compatible, GCS interop) destination is
      `SELECT … INTO OUTFILE 's3://<bucket>/<key>_' FORMAT AS PARQUET PROPERTIES (…)`: Doris BEs write the object,
      rows never pass through Ket. Doris names the file (`<prefix><query id>_<n>.parquet`); the result row's `URL`
      and `FileNumber` give the names, which go into the manifest.
    * `file/5`: every other export pages the rows through Ket (`LIMIT 50000 OFFSET n`, ordered by `:order`, the
      table's key columns among the selected ones) into a local CSV (with a header) or JSON-lines file, compressed
      with gzip or zstd at the end; the caller uploads it. Parquet cannot be written by Ket, so a Parquet export to
      another destination kind fails with a setting error.

  shortcut: a retried OUTFILE writes new `<query id>` files beside the earlier attempt's; the run's
  `_manifest.json` is authoritative (it names only the files of the attempt that finished). Upgrade by deleting
  the run's earlier objects first once Ket lists S3 prefixes.
  The S3 keys are OUTFILE properties, so they sit in the statement text (the FE audit log unless the release masks
  them); Ket never logs the statement and scrubs them from errors (`Ket.Pipelines.scrub/2`).
  shortcut: a file is compressed in one piece (one window of one table in memory), like the upload that follows it.
  shortcut: OFFSET pages over the key columns, as the DSR export pages; rows arriving mid-export can shift a page.
  """
  alias Ket.Analytics.Dialect.Doris, as: Dialect
  alias Ket.Analytics.Error

  @page 50_000

  @doc """
  `SELECT … INTO OUTFILE` of `{sql, params}` to object `url` (`https://…`, virtual-hosted or path style) with the
  destination's credentials (`:key`, `:secret`, `:region`) and Parquet `compression`. Returns the statement.
  """
  @spec outfile_sql(iodata, String.t(), map, atom) :: String.t()
  def outfile_sql(sql, url, creds, compression) do
    {bucket, key, endpoint, path_style} = s3(url)

    props =
      [
        {"s3.endpoint", endpoint},
        {"s3.region", creds[:region] || "us-east-1"},
        {"s3.access_key", creds.key},
        {"s3.secret_key", creds.secret},
        {"use_path_style", to_string(path_style)},
        {"compress_type", parquet(compression)},
        {"max_file_size", "2048MB"}
      ]
      |> Enum.map_join(", ", fn {k, v} -> "#{Dialect.lit(k)} = #{Dialect.lit(v)}" end)

    IO.iodata_to_binary([
      sql,
      " INTO OUTFILE ",
      Dialect.lit("s3://#{bucket}/#{key}_"),
      " FORMAT AS PARQUET PROPERTIES (",
      props,
      ")"
    ])
  end

  @doc "The file names (basenames) an OUTFILE result row reports: `URL` prefix + `<n>.parquet` per file."
  @spec files(map) :: [String.t()]
  def files(%{columns: cols, rows: [row | _]}) do
    r = cols |> Enum.zip(row) |> Map.new()
    n = to_int(r["FileNumber"] || 1)
    prefix = Path.basename(to_string(r["URL"] || ""))
    for i <- 0..(n - 1)//1, do: "#{prefix}#{i}.parquet"
  end

  def files(_), do: []

  defp to_int(n) when is_integer(n), do: n
  defp to_int(s) when is_binary(s), do: String.to_integer(s)

  defp parquet(c) when c in [nil, :none], do: "PLAIN"
  defp parquet(c), do: c |> Atom.to_string() |> String.upcase()

  # {bucket, key, endpoint URL, path style?}: `https://<bucket>.s3.<region>.amazonaws.com/<key>` or
  # `https://<host>/<bucket>/<key>` (MinIO, GCS interop)
  defp s3(url) do
    uri = URI.parse(url)
    path = String.trim_leading(uri.path || "", "/")
    port = if uri.port in [nil, 80, 443], do: "", else: ":#{uri.port}"

    case Regex.run(~r/\A([^.]+)\.(s3[.-].+)\z/, uri.host || "") do
      [_, bucket, host] ->
        {bucket, path, "#{uri.scheme}://#{host}#{port}", false}

      nil ->
        [bucket | key] = String.split(path, "/", parts: 2)
        {bucket, Enum.join(key, ""), "#{uri.scheme}://#{uri.host}#{port}", true}
    end
  end

  @doc """
  Pages the rows of `{sql, params}` (through `query`, the backend's) into `path` as `{format, compression}`;
  `{:ok, %{path, bytes}}`. `order`: the columns that order the pages (none: one read).
  """
  @spec file((term -> {:ok, map} | {:error, term}), {iodata, map}, String.t(), {atom, atom}, [
          String.t()
        ]) :: {:ok, map} | {:error, term}
  def file(_query, _stmt, _path, {:parquet, _}, _order),
    do:
      {:error,
       %Error{
         kind: :failed,
         message: "parquet exports on doris need an s3 or gcs destination; use csv or jsonl"
       }}

  # the path is the export's own file under a temp dir or the file root (`Ket.Pipelines.Export.Local`)
  # sobelow_skip ["Traversal.FileModule"]
  def file(query, {sql, params}, path, {format, compression}, order) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "")

    with :ok <- pages(query, {sql, params}, path, format, order, 0) do
      body = File.read!(path)
      File.write!(path, compress(body, compression))
      {:ok, %{path: path, bytes: File.stat!(path).size}}
    end
  end

  # the same file
  # sobelow_skip ["Traversal.FileModule"]
  defp pages(query, {sql, params}, path, format, order, off) do
    by = Enum.map_join(order, ", ", &Dialect.quote_ident/1)

    paged =
      if order == [],
        do: sql,
        else: [
          "SELECT * FROM (",
          sql,
          ") AS ket_p ORDER BY ",
          by,
          " LIMIT #{@page} OFFSET #{off}"
        ]

    with {:ok, %{columns: cols, rows: rows}} <- query.({paged, params}) do
      head = if off == 0 and format == :csv, do: [line(:csv, cols, cols)], else: []
      File.write!(path, [head | Enum.map(rows, &line(format, cols, &1))], [:append])

      if order != [] and length(rows) == @page,
        do: pages(query, {sql, params}, path, format, order, off + @page),
        else: :ok
    end
  end

  @doc false
  def line(:jsonl, cols, row),
    do: [Jason.encode_to_iodata!(Map.new(Enum.zip(cols, Enum.map(row, &plain/1)))), "\n"]

  def line(:csv, _cols, values),
    do: [Enum.map_join(values, ",", &(&1 |> plain() |> csv())), "\n"]

  defp csv(nil), do: ""

  defp csv(v) do
    s = to_string(v)

    if String.contains?(s, [",", "\"", "\n", "\r"]),
      do: ~s(") <> String.replace(s, ~s("), ~s("")) <> ~s("),
      else: s
  end

  defp plain(%NaiveDateTime{} = t), do: NaiveDateTime.to_string(t)
  defp plain(%Date{} = d), do: Date.to_iso8601(d)
  defp plain(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp plain(v), do: v

  defp compress(body, :gzip), do: :zlib.gzip(body)
  defp compress(body, :zstd), do: IO.iodata_to_binary(:zstd.compress(body))
  defp compress(body, _), do: body
end
