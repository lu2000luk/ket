defmodule Ket.Pipelines.Export do
  @moduledoc """
  Writes one window of one table to a destination, executed in ClickHouse (02 §12.1): `INSERT INTO FUNCTION
  s3(url, key, secret, 'Parquet') SELECT …` on `Ket.CH.Batch`, so rows never pass through Elixir. Every value
  (env, window, url, credentials, paths) is a bound query parameter; the only interpolated text is the database
  and function identifiers, checked against `@ident`, and the constant per-table SQL below.

  Files: `<prefix>/<table>/dt=YYYY-MM-DD/hour=HH/<run_id>-0.parquet` and `_manifest.json` beside it (rows,
  min/max watermark, schema hash). Writes truncate, so a retry of the same run overwrites its files.
  """

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/

  @raw ~w(events feedback ai_requests crash_occurrences)
  @tables @raw ++ ~w(users sessions user_properties_latest)

  @doc "The tables a destination may export (02 §12.1)."
  def tables, do: @tables

  @from "fromUnixTimestamp64Milli({from:Int64}, 'UTC')"
  @to "fromUnixTimestamp64Milli({to:Int64}, 'UTC')"

  # {SELECT, watermark column}. Raw tables: rows received in the window with the canonical user id. Aggregates:
  # merged rows whose last activity falls in the window, so a row that changes again is exported again later.
  # The outer SELECT (`outer/2`) turns UUID and JSON columns into strings.
  defp query(table, db, canon) when table in @raw do
    {"""
     SELECT * EXCEPT (user_id), #{canon}(user_id) AS user_id
     FROM #{db}.#{table}
     WHERE env_id = {env:UUID} AND received_at >= #{@from} AND received_at < #{@to}
     """, "received_at"}
  end

  defp query("users", db, canon) do
    {"""
     SELECT env_id, #{canon}(user_id) AS user_id, min(first_seen) AS first_seen, max(last_seen) AS last_seen,
       sum(event_count) AS event_count, argMaxIfMerge(app_user_id) AS app_user_id,
       argMaxMerge(last_country) AS last_country, argMaxMerge(last_os) AS last_os,
       argMaxMerge(last_app_version) AS last_app_version,
       argMinMerge(initial_referring_domain) AS initial_referring_domain,
       argMinMerge(initial_utm_source) AS initial_utm_source
     FROM #{db}.users WHERE env_id = {env:UUID}
     GROUP BY env_id, user_id
     HAVING last_seen >= #{@from} AND last_seen < #{@to}
     """, "last_seen"}
  end

  defp query("sessions", db, canon) do
    {"""
     SELECT env_id, session_id, #{canon}(any(user_id)) AS user_id, min(start_ts) AS start_ts,
       max(end_ts) AS end_ts, sum(event_count) AS event_count, sum(pageview_count) AS pageview_count,
       sum(screen_count) AS screen_count, sum(autocapture_count) AS autocapture_count,
       sum(rageclick_count) AS rageclick_count, argMinMerge(entry_url) AS entry_url,
       argMaxMerge(exit_url) AS exit_url, argMinMerge(entry_pathname) AS entry_pathname,
       argMinMerge(referring_domain) AS referring_domain, argMinMerge(utm_source) AS utm_source,
       argMinMerge(utm_medium) AS utm_medium, argMinMerge(utm_campaign) AS utm_campaign,
       argMinMerge(country_code) AS country_code, argMinMerge(device_type) AS device_type,
       argMinMerge(os) AS os, argMinMerge(browser) AS browser, argMaxMerge(app_version) AS app_version,
       any(client_id) AS client_id, max(is_bot) AS is_bot
     FROM #{db}.sessions WHERE env_id = {env:UUID}
     GROUP BY env_id, session_id
     HAVING end_ts >= #{@from} AND end_ts < #{@to}
     """, "end_ts"}
  end

  defp query("user_properties_latest", db, canon) do
    {"""
     SELECT env_id, #{canon}(user_id) AS user_id, key, argMax(value, version) AS value,
       toString(argMax(value_type, version)) AS value_type, max(ts) AS ts
     FROM #{db}.user_properties WHERE env_id = {env:UUID}
     GROUP BY env_id, user_id, key
     HAVING argMax(is_deleted, version) = 0 AND ts >= #{@from} AND ts < #{@to}
     """, "ts"}
  end

  @doc """
  Exports `table` for `run` to `dest`. `ctx`: `conn`, `database`, `canon_fn`, `env` (UUID string). Returns the
  manifest it wrote.
  """
  @spec table(String.t(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def table(table, dest, run, ctx) when table in @tables do
    with :ok <- ident(ctx.database),
         :ok <- ident(ctx.canon_fn) do
      {inner, watermark} = query(table, ctx.database, ctx.canon_fn)
      dir = dir(table, run.window_start)
      file = "#{run.id}-0.parquet"

      params = %{
        "env" => ctx.env,
        "from" => DateTime.to_unix(run.window_start, :millisecond),
        "to" => DateTime.to_unix(run.window_end, :millisecond)
      }

      with {:ok, columns} <- describe(ctx.conn, inner, params),
           {:ok, select} <- outer(inner, columns),
           {:ok, stats} <- stats(ctx.conn, inner, watermark, params, columns),
           :ok <- write(ctx.conn, sink(dest, "#{dir}/#{file}", "Parquet"), select, params, stats),
           manifest = manifest(table, run, stats, select, [file]),
           :ok <-
             write_manifest(ctx.conn, sink(dest, "#{dir}/_manifest.json", "RawBLOB"), manifest) do
        {:ok, manifest}
      end
    end
  end

  defp ident(v),
    do: if(is_binary(v) and v =~ @ident, do: :ok, else: {:error, :invalid_identifier})

  # `dt=` / `hour=` of the window start (UTC)
  defp dir(table, %DateTime{} = at) do
    hour = at.hour |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{table}/dt=#{Date.to_iso8601(DateTime.to_date(at))}/hour=#{hour}"
  end

  # shortcut: the stats scan reads the window a second time; take written_rows from the insert summary and
  # min/max from the minmax index when exports of large windows get slow
  defp stats(conn, select, watermark, params, columns) do
    sql = """
    SELECT count(), toUnixTimestamp64Milli(min(#{watermark})), toUnixTimestamp64Milli(max(#{watermark}))
    FROM (#{select})
    """

    case Ch.query(conn, sql, params, settings: settings(), timeout: timeout()) do
      {:ok, %{rows: [[n, min, max]]}} ->
        hash = columns |> Enum.map(fn {n, t} -> [n, " ", t, "\n"] end) |> sha256()
        {:ok, %{rows: n, min: n > 0 && min, max: n > 0 && max, columns_hash: hash}}

      {:error, reason} ->
        {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  # the result columns of the inner SELECT, as ClickHouse types them
  defp describe(conn, select, params) do
    case Ch.query(conn, "DESCRIBE TABLE (#{select})", params, settings: settings()) do
      {:ok, %{rows: rows}} -> {:ok, for([name, type | _] <- rows, do: {name, type})}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  # Parquet has no UUID type in ClickHouse 25.8 (and JSON goes out as text): those columns become strings
  defp outer(inner, columns) do
    if Enum.all?(columns, fn {name, _} -> name =~ @ident end) do
      exprs =
        Enum.map_join(columns, ", ", fn
          {n, "JSON" <> _} -> "toJSONString(`#{n}`) AS `#{n}`"
          {n, t} when t in ["UUID", "Nullable(UUID)"] -> "toString(`#{n}`) AS `#{n}`"
          {n, _} -> "`#{n}`"
        end)

      {:ok, "SELECT #{exprs} FROM (#{inner})"}
    else
      {:error, :invalid_identifier}
    end
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  # an empty window writes only its manifest
  defp write(_conn, _sink, _select, _params, %{rows: 0}), do: :ok

  defp write(conn, {sink, sink_params}, select, params, _stats),
    do: exec(conn, "INSERT INTO FUNCTION #{sink} #{select}", Map.merge(params, sink_params))

  defp write_manifest(conn, {sink, sink_params}, manifest) do
    sql = "INSERT INTO FUNCTION #{sink} SELECT {manifest:String}"
    exec(conn, sql, Map.put(sink_params, "manifest", Jason.encode!(manifest)))
  end

  defp exec(conn, sql, params) do
    case Ch.query(conn, sql, params, settings: settings(), timeout: timeout()) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp manifest(table, run, stats, select, files) do
    %{
      run_id: run.id,
      table: table,
      window_start: run.window_start,
      window_end: run.window_end,
      rows: stats.rows,
      min_received_at: ms_time(stats.min),
      max_received_at: ms_time(stats.max),
      schema_hash: sha256([select, stats.columns_hash]),
      format: "parquet",
      files: if(stats.rows > 0, do: files, else: [])
    }
  end

  defp ms_time(ms) when is_integer(ms), do: DateTime.from_unix!(ms, :millisecond)
  defp ms_time(_), do: nil

  # the table function and its bound parameters; `format` is one of the two constants above
  defp sink(%{kind: :s3} = d, path, format) do
    {"s3({url:String}, {key:String}, {secret:String}, '#{format}')",
     %{
       "url" => String.trim_trailing(d.url, "/") <> "/" <> path,
       "key" => d.access_key_id,
       "secret" => d.secret_access_key
     }}
  end

  defp sink(%{kind: :file} = d, path, format),
    do: {"file({url:String}, '#{format}')", %{"url" => d.url <> "/" <> path}}

  defp settings do
    [
      s3_truncate_on_insert: 1,
      engine_file_truncate_on_insert: 1,
      # the dt=/hour= directories are plain names, not hive partition columns
      use_hive_partitioning: 0,
      output_format_parquet_compression_method: "zstd",
      # exports share the batch pool with rollups and cohorts (02 §12.1 risk): fewer threads, a longer limit
      max_threads: 2,
      max_execution_time: 3_600
    ]
  end

  defp timeout, do: 3_700_000
end
