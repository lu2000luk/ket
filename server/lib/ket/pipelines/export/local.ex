defmodule Ket.Pipelines.Export.Local do
  @moduledoc """
  Exports on a backend that writes export files on the Ket node (`Ket.Analytics.copies_exports?/0`: DuckDB
  `COPY (…) TO`, 11 §4.4), driven by `Ket.Pipelines.Export`:

    * `query/3`: each table's SELECT in that dialect. Rollups are one merged row per key there, so the merge
      functions read `<col>__k` keys; user ids are canonicalized in a subquery before grouping, and HAVING repeats
      the aggregates (DuckDB resolves a bare name to the column, not the select alias).
    * `describe/3`: the SELECT's columns, typed with the ClickHouse names the filters, manifests and schema hash
      use on every backend (`ch_type/1`).
    * `write/5`: the file goes to a temp path and Ket uploads it (S3/GCS SigV4 `PUT`, Azure Shared Key `PUT`,
      `http` `POST`, through `Ket.Egress`), or, for a `file` destination, to a temp name beside its path under
      `config :ket, Ket.Pipelines, file_root:` (default `user_files/` beside the DuckDB file, as ClickHouse's
      `file()` writes under its `user_files`), renamed on success. No `httpfs`: a query never downloads an
      extension.

  shortcut: an upload holds one file (one window of one table) in memory, so a file above
  `config :ket, Ket.Pipelines, max_upload_bytes:` (default 256 MB) fails the run instead of the node; switch to a
  multipart upload when windows outgrow it.
  """
  alias Ket.Pipelines.{Export, Sign}

  @scalars %{
    "DOUBLE" => "Float64",
    "FLOAT" => "Float64",
    "BOOLEAN" => "Bool",
    "DATE" => "Date",
    "UUID" => "UUID",
    "JSON" => "JSON",
    "TINYINT" => "Int8",
    "SMALLINT" => "Int16",
    "INTEGER" => "Int32",
    "BIGINT" => "Int64",
    "HUGEINT" => "Int128",
    "UTINYINT" => "UInt8",
    "USMALLINT" => "UInt16",
    "UINTEGER" => "UInt32",
    "UBIGINT" => "UInt64",
    "UHUGEINT" => "UInt128"
  }

  defp d, do: Ket.Analytics.dialect()
  defp from, do: d().from_unix_ms("{from:Int64}")
  defp to, do: d().from_unix_ms("{to:Int64}")
  defp window(expr), do: "#{expr} >= #{from()} AND #{expr} < #{to()}"
  defp sum(col), do: "CAST(sum(#{col}) AS UBIGINT) AS #{col}"
  defp merge(kind, col), do: "#{d().merge(kind, col)} AS #{col}"

  # the rows of the env with canonical user ids, for grouping by them
  defp canonical(src, canon),
    do:
      "(SELECT #{d().star_except(["user_id"])}, #{canon}(user_id) AS user_id FROM #{src} " <>
        "WHERE env_id = {env:UUID}) AS c"

  @doc "`{SELECT, watermark column}` of `table` (see `Ket.Pipelines.Export`) in the active dialect."
  @spec query(String.t(), String.t(), String.t()) :: {String.t(), String.t()}
  def query("heatmap_points", src, canon) do
    {"""
     SELECT #{d().star_except(["user_id"])}, #{canon}(user_id) AS user_id
     FROM #{src} WHERE env_id = {env:UUID} AND #{window("ts")}
     """, "ts"}
  end

  def query("users", src, canon) do
    {"""
     SELECT env_id, user_id, min(first_seen) AS first_seen, max(last_seen) AS last_seen, #{sum("event_count")},
       #{merge(:arg_max_if, "app_user_id")}, #{merge(:arg_max, "last_country")}, #{merge(:arg_max, "last_os")},
       #{merge(:arg_max, "last_app_version")}, #{merge(:arg_min, "initial_referring_domain")},
       #{merge(:arg_min, "initial_utm_source")}
     FROM #{canonical(src, canon)}
     GROUP BY env_id, user_id
     HAVING #{window("max(last_seen)")}
     """, "last_seen"}
  end

  def query("sessions", src, canon) do
    mins =
      ~w(entry_url entry_pathname referring_domain utm_source utm_medium utm_campaign country_code
              device_type os browser)

    {"""
     SELECT env_id, session_id, #{canon}(any_value(user_id)) AS user_id, min(start_ts) AS start_ts,
       max(end_ts) AS end_ts, #{Enum.map_join(~w(event_count pageview_count screen_count autocapture_count rageclick_count), ", ", &sum/1)},
       #{Enum.map_join(mins, ", ", &merge(:arg_min, &1))}, #{merge(:arg_max, "exit_url")},
       #{merge(:arg_max, "app_version")}, any_value(client_id) AS client_id, max(is_bot) AS is_bot
     FROM #{src} WHERE env_id = {env:UUID}
     GROUP BY env_id, session_id
     HAVING #{window("max(end_ts)")}
     """, "end_ts"}
  end

  def query("user_properties_latest", src, canon) do
    {"""
     SELECT env_id, user_id, key, #{d().arg_max("value", "version", nil)} AS value,
       #{d().str(d().arg_max("value_type", "version", nil))} AS value_type, max(ts) AS ts
     FROM #{canonical(src, canon)}
     GROUP BY env_id, user_id, key
     HAVING #{d().arg_max("is_deleted", "version", nil)} = 0 AND #{window("max(ts)")}
     """, "ts"}
  end

  def query("group_properties_latest", src, _canon) do
    {"""
     SELECT env_id, group_type_index, group_key, key, #{d().arg_max("value", "version", nil)} AS value,
       #{d().str(d().arg_max("value_type", "version", nil))} AS value_type, max(ts) AS ts
     FROM #{src} WHERE env_id = {env:UUID}
     GROUP BY env_id, group_type_index, group_key, key
     HAVING #{d().arg_max("is_deleted", "version", nil)} = 0 AND #{window("max(ts)")}
     """, "ts"}
  end

  def query("flag_exposures", src, canon) do
    anys = Enum.map_join(~w(flag_id experiment_id), ", ", &"any_value(#{&1}) AS #{&1}")

    {"""
     SELECT env_id, flag_key, day, user_id, variant, #{anys}, min(first_ts) AS first_ts,
       max(last_ts) AS last_ts, #{sum("exposures")}, any_value(distinct_id) AS distinct_id,
       any_value(rule_id) AS rule_id, max(flag_version) AS flag_version
     FROM #{canonical(src, canon)}
     GROUP BY env_id, flag_key, day, user_id, variant
     HAVING #{window("max(last_ts)")}
     """, "last_ts"}
  end

  # the raw tables (events, feedback, ai_requests, crash_occurrences): rows received in the window
  def query(_raw, src, canon) do
    {"""
     SELECT #{d().star_except(["user_id"])}, #{canon}(user_id) AS user_id
     FROM #{src} WHERE env_id = {env:UUID} AND #{window("received_at")}
     """, "received_at"}
  end

  @doc "The columns of `select` as `{name, ClickHouse type}` (a `DESCRIBE` with the parameters inlined)."
  @spec describe(term, String.t(), map) :: {:ok, [{String.t(), String.t()}]} | {:error, term}
  def describe(conn, select, params) do
    case Ket.Analytics.query({"DESCRIBE (#{select})", params},
           conn: conn,
           inline: true,
           read_only: true
         ) do
      {:ok, %{rows: rows}} -> {:ok, for([name, type | _] <- rows, do: {name, ch_type(type)})}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "A DuckDB type as the ClickHouse type name `Ket.Pipelines.Export` reasons about."
  @spec ch_type(String.t()) :: String.t()
  def ch_type(type) do
    cond do
      String.ends_with?(type, "[]") -> "Array(#{ch_type(String.slice(type, 0..-3//1))})"
      scalar = @scalars[type] -> scalar
      String.starts_with?(type, "DECIMAL") -> "Decimal"
      String.starts_with?(type, "TIMESTAMP") -> "DateTime64(3, 'UTC')"
      true -> "String"
    end
  end

  @doc """
  Writes the rows of `{select, params}` to `path` (relative to the destination) in the destination's format:
  in place for a `file` destination, else to a temp file that is uploaded and removed.
  """
  @spec write(map, String.t(), {String.t(), map}, term, non_neg_integer) :: :ok | {:error, term}
  # a COPY that outlives its timeout keeps writing its own temp name, never the final file a retry writes
  # the path is checked by `Destination.check_target` and a random suffix, never raw input
  # sobelow_skip ["Traversal.FileModule"]
  def write(%{kind: :file} = dest, path, stmt, conn, timeout) do
    final = file_path(dest, path)
    part = final <> ".part-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    case copy(stmt, part, dest, conn, timeout) do
      :ok ->
        File.rename(part, final)

      error ->
        File.rm(part)
        error
    end
  end

  # the temp file is Ket's own (a random name under the system temp dir), never input
  # sobelow_skip ["Traversal.FileModule"]
  def write(dest, path, stmt, conn, timeout) do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "ket_export_#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}"
      )

    try do
      with :ok <- copy(stmt, tmp, dest, conn, timeout),
           :ok <- check_size(tmp),
           do: upload(dest, path, File.read!(tmp), timeout)
    after
      File.rm(tmp)
    end
  end

  @max_upload 256 * 1024 * 1024

  # sobelow_skip ["Traversal.FileModule"]
  defp check_size(tmp) do
    max = Application.get_env(:ket, Ket.Pipelines, [])[:max_upload_bytes] || @max_upload
    %{size: size} = File.stat!(tmp)

    if size <= max,
      do: :ok,
      else: {:error, "export file is #{size} bytes, above the #{max}-byte upload limit"}
  end

  defp copy(stmt, file, dest, conn, timeout) do
    case Ket.Analytics.export(stmt, file, {dest.format, dest.compression},
           conn: conn,
           timeout: timeout
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Puts `body` at `path` under the destination (an `http` destination gets it POSTed to its URL)."
  @spec upload(map, String.t(), binary, non_neg_integer) :: :ok | {:error, String.t()}
  def upload(dest, path, body, timeout \\ 60_000)

  def upload(%{kind: kind} = dest, path, body, timeout) when kind in [:s3, :gcs] do
    url = Export.object_url(dest, path)
    creds = %{key: dest.access_key_id, secret: dest.secret_access_key, region: dest.region}
    send_body("PUT", url, Sign.sigv4("PUT", url, creds, body: body), body, timeout)
  end

  def upload(%{kind: :azure} = dest, path, body, timeout) do
    url = azure_url(dest, path)
    creds = %{account: dest.access_key_id, key: dest.secret_access_key}

    headers =
      Sign.azure("PUT", url, creds, body: body, headers: [{"x-ms-blob-type", "BlockBlob"}])

    send_body("PUT", url, headers, body, timeout)
  end

  def upload(%{kind: :http, access_key_id: nil} = dest, _path, body, timeout),
    do: send_body("POST", dest.url, [], body, timeout)

  def upload(%{kind: :http} = dest, _path, body, timeout) do
    auth = Base.encode64(dest.access_key_id <> ":" <> dest.secret_access_key)
    send_body("POST", dest.url, [{"authorization", "Basic " <> auth}], body, timeout)
  end

  # the path is the destination's checked relative path (`Destination.check_target/1`) under the install's root
  # sobelow_skip ["Traversal.FileModule"]
  def upload(%{kind: :file} = dest, path, body, _timeout) do
    target = file_path(dest, path)

    with :ok <- File.mkdir_p(Path.dirname(target)),
         :ok <- File.write(target, body) do
      :ok
    else
      {:error, reason} -> {:error, "could not write #{path} (#{reason})"}
    end
  end

  @doc false
  def azure_url(dest, path) do
    %{account_url: base, container: c, prefix: prefix} = Export.azure(dest.url)
    Enum.join([base, c | Enum.reject([prefix, path], &(&1 == ""))], "/")
  end

  @doc "Where a `file` destination's `path` lives on this node."
  @spec file_path(map, String.t()) :: String.t()
  def file_path(dest, path), do: Path.join([file_root(), dest.url, path])

  defp file_root do
    Application.get_env(:ket, Ket.Pipelines, [])[:file_root] ||
      Path.join(
        Path.dirname(
          Application.get_env(:ket, :boot, [])[:duckdb_path] || "/var/lib/ket/analytics.duckdb"
        ),
        "user_files"
      )
  end

  defp send_body(method, url, headers, body, timeout) do
    opts = Ket.Pipelines.egress_opts() ++ [timeout: timeout]

    case Ket.Egress.request(method, url, headers, body, opts) do
      {:ok, %{status: s}} when s in 200..299 -> :ok
      {:ok, %{status: s}} -> {:error, "upload answered HTTP #{s}"}
      {:error, {:blocked, reason}} -> {:error, "upload blocked (#{reason})"}
      {:error, _} -> {:error, "upload failed (unreachable)"}
    end
  end
end
