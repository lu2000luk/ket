defmodule Ket.Pipelines.Export do
  @moduledoc """
  Writes one window of one table to a destination, executed in ClickHouse (02 §12.1): `INSERT INTO FUNCTION
  s3(...) | azureBlobStorage(...) | url(...) | file(...) SELECT …` on `Ket.CH.Batch`, so rows never pass through
  Elixir. Every value (env, window, url, credentials, paths, filter values) is a bound query parameter; the only
  interpolated text is the database and function identifiers (checked against `@ident`), column names (checked
  against `@ident` and the columns ClickHouse reports for the export's SELECT), fixed type names and the constant
  per-table SQL below.

  Files: `<prefix>/<path_template>/<run_id>-0.<ext>` (default template `{table}/dt=YYYY-MM-DD/hour=HH`) and
  `_manifest.json` beside it (rows, min/max watermark, schema hash, format, columns). Writes truncate, so a retry
  of the same run overwrites its files. An `http` destination gets the data file POSTed to its URL and no
  manifest. Every statement carries the query id `<run_id>-<table>-<step>`, so `cancel/2` can kill it.
  """

  alias Ket.Pipelines.{Destination, Sign}

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/

  @raw ~w(events feedback ai_requests crash_occurrences)
  @tables @raw ++
            ~w(users sessions user_properties_latest group_properties_latest flag_exposures heatmap_points)

  @doc "The tables a destination may export (02 §12.1, plus group properties, flag exposures and heatmaps)."
  def tables, do: @tables

  @from "fromUnixTimestamp64Milli({from:Int64}, 'UTC')"
  @to "fromUnixTimestamp64Milli({to:Int64}, 'UTC')"

  # {SELECT, watermark column}. Raw tables: rows received in the window with the canonical user id. Aggregates:
  # merged rows whose last activity falls in the window, so a row that changes again is exported again later.
  # Heatmap points have no received_at: their click time is the watermark (points arriving later than the
  # 10 min lateness are not exported). The outer SELECT (`outer/4`) turns UUID and JSON columns into strings.
  defp query(table, db, canon) when table in @raw do
    {"""
     SELECT * EXCEPT (user_id), #{canon}(user_id) AS user_id
     FROM #{db}.#{table}
     WHERE env_id = {env:UUID} AND received_at >= #{@from} AND received_at < #{@to}
     """, "received_at"}
  end

  defp query("heatmap_points", db, canon) do
    {"""
     SELECT * EXCEPT (user_id), #{canon}(user_id) AS user_id
     FROM #{db}.heatmap_points
     WHERE env_id = {env:UUID} AND ts >= #{@from} AND ts < #{@to}
     """, "ts"}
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

  defp query("group_properties_latest", db, _canon) do
    {"""
     SELECT env_id, group_type_index, group_key, key, argMax(value, version) AS value,
       toString(argMax(value_type, version)) AS value_type, max(ts) AS ts
     FROM #{db}.group_properties WHERE env_id = {env:UUID}
     GROUP BY env_id, group_type_index, group_key, key
     HAVING argMax(is_deleted, version) = 0 AND ts >= #{@from} AND ts < #{@to}
     """, "ts"}
  end

  defp query("flag_exposures", db, canon) do
    {"""
     SELECT env_id, flag_key, day, #{canon}(user_id) AS user_id, variant, any(flag_id) AS flag_id,
       any(experiment_id) AS experiment_id, min(first_ts) AS first_ts, max(last_ts) AS last_ts,
       sum(exposures) AS exposures, any(distinct_id) AS distinct_id, any(rule_id) AS rule_id,
       max(flag_version) AS flag_version
     FROM #{db}.flag_exposures WHERE env_id = {env:UUID}
     GROUP BY env_id, flag_key, day, user_id, variant
     HAVING last_ts >= #{@from} AND last_ts < #{@to}
     """, "last_ts"}
  end

  @doc """
  Exports `table` for `run` to `dest`. `ctx`: `conn`, `database`, `canon_fn`, `env` (UUID string). Returns the
  manifest it wrote. `{:error, {:config, message}}` is a destination setting that cannot work (a column the
  table does not have): retrying does not help.
  """
  @spec table(String.t(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def table(table, dest, run, ctx) when table in @tables do
    with :ok <- ident(ctx.database),
         :ok <- ident(ctx.canon_fn) do
      {inner, watermark} = query(table, ctx.database, ctx.canon_fn)
      dir = dir(dest, table, run)
      file = "#{run.id}-0.#{ext(dest)}"
      qid = &"#{run.id}-#{table}-#{&1}"

      params = %{
        "env" => ctx.env,
        "from" => DateTime.to_unix(run.window_start, :millisecond),
        "to" => DateTime.to_unix(run.window_end, :millisecond)
      }

      with {:ok, columns} <- describe(ctx.conn, inner, params, qid.("describe")),
           {:ok, filtered, fparams} <- filtered(inner, columns, rules(dest.filters, table)),
           params = Map.merge(params, fparams),
           {:ok, select, out_cols} <- outer(filtered, columns, rules(dest.columns, table), dest),
           {:ok, stats} <- stats(ctx.conn, filtered, watermark, params, out_cols, qid.("stats")),
           :ok <-
             write(
               ctx.conn,
               sink(dest, join(dir, file), format(dest)),
               select,
               params,
               stats,
               dest,
               qid.("data")
             ),
           manifest = manifest(table, run, stats, select, [file], dest, out_cols),
           :ok <- write_manifest(ctx.conn, dest, join(dir, "_manifest.json"), manifest, qid) do
        {:ok, manifest}
      end
    end
  end

  defp ident(v),
    do: if(is_binary(v) and v =~ @ident, do: :ok, else: {:error, :invalid_identifier})

  defp rules(nil, _table), do: nil
  defp rules(map, table) when is_map(map), do: Map.get(map, table)

  @doc false
  # the directory of a table's files for a run, from the destination's path template
  def dir(dest, table, run) do
    at = run.window_start
    pad = &(&1 |> Integer.to_string() |> String.pad_leading(2, "0"))

    values = %{
      "table" => table,
      "date" => Date.to_iso8601(DateTime.to_date(at)),
      "year" => Integer.to_string(at.year),
      "month" => pad.(at.month),
      "day" => pad.(at.day),
      "hour" => pad.(at.hour),
      "env_id" => dest.env_id,
      "interval" => to_string(dest.interval)
    }

    Regex.replace(
      ~r/\{([a-z_]+)\}/,
      dest.path_template || Destination.default_template(),
      fn _, k ->
        Map.fetch!(values, k)
      end
    )
  end

  defp join(dir, name), do: dir <> "/" <> name

  @doc false
  def ext(%{format: :parquet}), do: "parquet"
  def ext(%{format: f, compression: c}), do: "#{if f == :csv, do: "csv", else: "jsonl"}#{cext(c)}"

  defp cext(:gzip), do: ".gz"
  defp cext(:zstd), do: ".zst"
  defp cext(_), do: ""

  defp format(%{format: :parquet}), do: "Parquet"
  defp format(%{format: :csv}), do: "CSVWithNames"
  defp format(%{format: :jsonl}), do: "JSONEachRow"

  # the export's rows: the table's SELECT, then the destination's row filters as bound parameters
  defp filtered(inner, _columns, nil), do: {:ok, inner, %{}}
  defp filtered(inner, _columns, []), do: {:ok, inner, %{}}

  defp filtered(inner, columns, filters) do
    types = Map.new(columns)

    filters
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], %{}}, fn {f, i}, {:ok, conds, params} ->
      case Map.fetch(types, f["column"]) do
        {:ok, type} ->
          {cond, p} = condition(f["column"], base_type(type), f["op"], f["value"], "f#{i}")
          {:cont, {:ok, [cond | conds], Map.merge(params, p)}}

        :error ->
          {:halt,
           {:error, {:config, "filter column #{f["column"]} is not a column of this table"}}}
      end
    end)
    |> case do
      {:ok, conds, params} ->
        {:ok, "SELECT * FROM (#{inner}) WHERE " <> Enum.join(Enum.reverse(conds), " AND "),
         params}

      error ->
        error
    end
  end

  @doc false
  # Nullable(...) / LowCardinality(...) stripped: :number, :time or :string comparison
  def base_type(type) do
    t = Regex.replace(~r/\A(?:Nullable|LowCardinality)\((.*)\)\z/, type, "\\1")
    t = Regex.replace(~r/\A(?:Nullable|LowCardinality)\((.*)\)\z/, t, "\\1")

    cond do
      t =~ ~r/\A(U?Int\d+|Float\d+|Decimal|Bool)/ -> :number
      t =~ ~r/\A(Date|DateTime)/ -> :time
      true -> :string
    end
  end

  # one filter as SQL with its parameter; only fixed SQL and the checked column name are interpolated
  defp condition(col, kind, op, value, name) when op in ~w(in not_in) do
    {expr, type, values} = typed(col, kind, value)
    sql_op = if op == "in", do: "IN", else: "NOT IN"
    {"#{expr} #{sql_op} {#{name}:Array(#{type})}", %{name => values}}
  end

  defp condition(col, _kind, "contains", value, name),
    do: {"position(toString(`#{col}`), {#{name}:String}) > 0", %{name => to_string(value)}}

  defp condition(col, kind, op, value, name) do
    {expr, type, v} = typed(col, kind, value)

    sql_op =
      Map.fetch!(
        %{"eq" => "=", "neq" => "!=", "gt" => ">", "gte" => ">=", "lt" => "<", "lte" => "<="},
        op
      )

    {"#{expr} #{sql_op} {#{name}:#{type}}", %{name => v}}
  end

  defp typed(col, :number, value), do: {"toFloat64(`#{col}`)", "Float64", num(value)}

  defp typed(col, :time, value),
    do: {"toUnixTimestamp64Milli(toDateTime64(`#{col}`, 3, 'UTC'))", "Int64", time(value)}

  defp typed(col, :string, value), do: {"toString(`#{col}`)", "String", str(value)}

  defp num(l) when is_list(l), do: Enum.map(l, &num/1)
  defp num(true), do: 1.0
  defp num(false), do: 0.0
  defp num(n) when is_number(n), do: n / 1

  defp num(s) when is_binary(s) do
    case Float.parse(s) do
      {f, ""} -> f
      _ -> 0.0
    end
  end

  defp time(l) when is_list(l), do: Enum.map(l, &time/1)
  defp time(n) when is_integer(n), do: n

  defp time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, at, _} ->
        DateTime.to_unix(at, :millisecond)

      _ ->
        case Date.from_iso8601(s) do
          {:ok, d} -> DateTime.to_unix(DateTime.new!(d, ~T[00:00:00]), :millisecond)
          _ -> 0
        end
    end
  end

  defp time(_), do: 0

  defp str(l) when is_list(l), do: Enum.map(l, &str/1)
  defp str(v), do: to_string(v)

  # shortcut: the stats scan reads the window a second time; take written_rows from the insert summary and
  # min/max from the minmax index when exports of large windows get slow
  defp stats(conn, select, watermark, params, out_cols, qid) do
    sql = """
    SELECT count(), toUnixTimestamp64Milli(min(#{watermark})), toUnixTimestamp64Milli(max(#{watermark}))
    FROM (#{select})
    """

    case Ch.query(conn, sql, params,
           settings: [query_id: qid] ++ settings(nil),
           timeout: timeout()
         ) do
      {:ok, %{rows: [[n, min, max]]}} ->
        hash = out_cols |> Enum.map(fn {n, t} -> [n, " ", t, "\n"] end) |> sha256()
        {:ok, %{rows: n, min: n > 0 && min, max: n > 0 && max, columns_hash: hash}}

      {:error, reason} ->
        {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  # the result columns of the inner SELECT, as ClickHouse types them
  defp describe(conn, select, params, qid) do
    case Ch.query(conn, "DESCRIBE TABLE (#{select})", params,
           settings: [query_id: qid] ++ settings(nil)
         ) do
      {:ok, %{rows: rows}} -> {:ok, for([name, type | _] <- rows, do: {name, type})}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  # the selected columns (all by default); Parquet has no UUID type in ClickHouse 25.8, and JSON goes out as text
  # except in JSONEachRow
  defp outer(inner, columns, selected, dest) do
    known = Enum.map(columns, &elem(&1, 0))

    cols =
      if selected,
        do: for(name <- selected, t = List.keyfind(columns, name, 0), do: t),
        else: columns

    cond do
      selected && Enum.any?(selected, &(&1 not in known)) ->
        missing = Enum.find(selected, &(&1 not in known))
        {:error, {:config, "column #{missing} is not a column of this table"}}

      not Enum.all?(cols, fn {name, _} -> name =~ @ident end) ->
        {:error, :invalid_identifier}

      true ->
        jsonl? = dest.format == :jsonl

        exprs =
          Enum.map_join(cols, ", ", fn
            {n, "JSON" <> _} when jsonl? -> "`#{n}`"
            {n, "JSON" <> _} -> "toJSONString(`#{n}`) AS `#{n}`"
            {n, t} when t in ["UUID", "Nullable(UUID)"] -> "toString(`#{n}`) AS `#{n}`"
            {n, _} -> "`#{n}`"
          end)

        {:ok, "SELECT #{exprs} FROM (#{inner})", cols}
    end
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  # an empty window writes only its manifest
  defp write(_conn, _sink, _select, _params, %{rows: 0}, _dest, _qid), do: :ok

  defp write(conn, {sink, sink_params}, select, params, _stats, dest, qid),
    do:
      exec(
        conn,
        "INSERT INTO FUNCTION #{sink} #{select}",
        Map.merge(params, sink_params),
        settings(dest),
        qid
      )

  defp write_manifest(_conn, %{kind: :http}, _path, _manifest, _qid), do: :ok

  defp write_manifest(conn, dest, path, manifest, qid) do
    {sink, sink_params} = sink(dest, path, "RawBLOB")
    sql = "INSERT INTO FUNCTION #{sink} SELECT {manifest:String}"

    exec(
      conn,
      sql,
      Map.put(sink_params, "manifest", Jason.encode!(manifest)),
      settings(dest),
      qid.("manifest")
    )
  end

  defp exec(conn, sql, params, settings, qid) do
    case Ch.query(conn, sql, params, settings: [query_id: qid] ++ settings, timeout: timeout()) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp manifest(table, run, stats, select, files, dest, cols) do
    %{
      run_id: run.id,
      table: table,
      window_start: run.window_start,
      window_end: run.window_end,
      rows: stats.rows,
      min_received_at: ms_time(stats.min),
      max_received_at: ms_time(stats.max),
      schema_hash: sha256([select, stats.columns_hash]),
      format: to_string(dest.format),
      compression: to_string(dest.compression),
      columns: Enum.map(cols, fn {n, t} -> %{name: n, type: t} end),
      files: if(stats.rows > 0, do: files, else: [])
    }
  end

  defp ms_time(ms) when is_integer(ms), do: DateTime.from_unix!(ms, :millisecond)
  defp ms_time(_), do: nil

  @doc """
  The table function and its bound parameters for `path` under the destination; `format` is one of the
  constants above (never user input).
  """
  def sink(%{kind: kind} = d, path, format) when kind in [:s3, :gcs] do
    {"s3({url:String}, {key:String}, {secret:String}, '#{format}')",
     %{"url" => object_url(d, path), "key" => d.access_key_id, "secret" => d.secret_access_key}}
  end

  def sink(%{kind: :azure} = d, path, format) do
    %{account_url: url, container: container, prefix: prefix} = azure(d.url)

    {"azureBlobStorage({acct_url:String}, {container:String}, {blob:String}, {account:String}, {akey:String}, '#{format}')",
     %{
       "acct_url" => url,
       "container" => container,
       "blob" => Enum.join(Enum.reject([prefix, path], &(&1 == "")), "/"),
       "account" => d.access_key_id,
       "akey" => d.secret_access_key
     }}
  end

  def sink(%{kind: :http, access_key_id: nil} = d, _path, format),
    do: {"url({url:String}, '#{format}')", %{"url" => d.url}}

  # url() ignores URL userinfo: the Basic credentials go in an Authorization header
  def sink(%{kind: :http} = d, _path, format),
    do:
      {"url({url:String}, '#{format}', headers('Authorization' = {auth:String}))",
       %{"url" => d.url, "auth" => "Basic " <> basic(d)}}

  def sink(%{kind: :file} = d, path, format),
    do: {"file({url:String}, '#{format}')", %{"url" => d.url <> "/" <> path}}

  @doc false
  def object_url(d, path), do: String.trim_trailing(d.url, "/") <> "/" <> path

  @doc false
  # `https://<account>.blob.core.windows.net/<container>[/prefix]` split for azureBlobStorage
  def azure(url) do
    %URI{scheme: scheme, host: host, path: path} = URI.parse(url)
    [container | rest] = path |> String.trim("/") |> String.split("/")
    %{account_url: "#{scheme}://#{host}", container: container, prefix: Enum.join(rest, "/")}
  end

  # Basic credentials in the URL userinfo (url() sends them as Authorization: Basic)
  defp basic(d), do: Base.encode64(d.access_key_id <> ":" <> d.secret_access_key)

  @doc false
  # a ClickHouse error text can quote a request or an object store response
  def secrets(d) do
    raw = Enum.reject([d.secret_access_key, d.access_key_id], &(&1 in [nil, ""]))
    basic = if d.access_key_id && d.secret_access_key, do: [basic(d)], else: []
    raw ++ basic ++ Enum.map(raw, &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))
  end

  @doc false
  def settings(dest) do
    [
      # the dt=/hour= directories are plain names, not hive partition columns
      use_hive_partitioning: 0,
      # exports share the batch pool with rollups and cohorts (02 §12.1 risk): fewer threads, a longer limit
      max_threads: 2,
      max_execution_time: 3_600
    ] ++ sink_settings(dest)
  end

  defp sink_settings(nil), do: []

  defp sink_settings(%{kind: kind} = d) when kind in [:s3, :gcs],
    do: [s3_truncate_on_insert: 1] ++ pq(d)

  defp sink_settings(%{kind: :azure} = d), do: [azure_truncate_on_insert: 1] ++ pq(d)
  defp sink_settings(%{kind: :file} = d), do: [engine_file_truncate_on_insert: 1] ++ pq(d)
  defp sink_settings(d), do: pq(d)

  defp pq(%{format: :parquet, compression: c}),
    do: [output_format_parquet_compression_method: to_string(c)]

  defp pq(_), do: []

  @doc false
  def timeout, do: 3_700_000

  # --- probe (export_destinations.test) ----------------------------------------------------------------------------

  @doc """
  Writes a tiny probe object (`<prefix>/_ket_probe/<random>.json`; for `http` one JSONEachRow line POSTed to the
  URL) through ClickHouse, then removes it where Ket can: S3/GCS (SigV4 DELETE) and Azure (Shared Key DELETE)
  through `Ket.Egress`. ClickHouse cannot delete files, so a `file` probe stays (`removed: false`).
  """
  @spec probe(map(), map()) :: map()
  def probe(dest, ctx) do
    t0 = System.monotonic_time(:millisecond)
    path = "_ket_probe/" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower) <> ".json"
    qid = "probe-" <> Path.basename(path, ".json")

    body = Jason.encode!(%{ket_probe: true, destination_id: dest.id, at: DateTime.utc_now()})

    write =
      case dest.kind do
        :http ->
          {sink, p} = sink(dest, path, "JSONEachRow")

          exec(
            ctx.conn,
            "INSERT INTO FUNCTION #{sink} SELECT 1 AS ket_probe",
            p,
            settings(dest),
            qid
          )

        _ ->
          {sink, p} = sink(dest, path, "RawBLOB")

          exec(
            ctx.conn,
            "INSERT INTO FUNCTION #{sink} SELECT {probe:String}",
            Map.put(p, "probe", body),
            settings(dest),
            qid
          )
      end

    result =
      case write do
        :ok ->
          {removed, rm_error} = remove(dest, path)
          %{ok: true, path: probe_path(dest, path), removed: removed, error: rm_error}

        {:error, reason} ->
          %{ok: false, path: probe_path(dest, path), removed: false, error: reason}
      end

    Map.put(result, :latency_ms, System.monotonic_time(:millisecond) - t0)
  end

  defp probe_path(%{kind: :http}, _path), do: nil
  defp probe_path(_d, path), do: path

  defp remove(%{kind: kind} = d, path) when kind in [:s3, :gcs] do
    url = object_url(d, path)
    creds = %{key: d.access_key_id, secret: d.secret_access_key, region: d.region}
    delete(url, Sign.sigv4("DELETE", url, creds))
  end

  defp remove(%{kind: :azure} = d, path) do
    %{account_url: base, container: c, prefix: prefix} = azure(d.url)
    url = Enum.join([base, c | Enum.reject([prefix, path], &(&1 == ""))], "/")
    delete(url, Sign.azure("DELETE", url, %{account: d.access_key_id, key: d.secret_access_key}))
  end

  defp remove(_d, _path), do: {false, nil}

  defp delete(url, headers) do
    case Ket.Egress.request("DELETE", url, headers, "", Ket.Pipelines.egress_opts()) do
      {:ok, %{status: s}} when s in 200..299 -> {true, nil}
      {:ok, %{status: s}} -> {false, "delete answered HTTP #{s}"}
      {:error, {:blocked, reason}} -> {false, "delete blocked (#{reason})"}
      {:error, _} -> {false, "delete failed (unreachable)"}
    end
  end
end
