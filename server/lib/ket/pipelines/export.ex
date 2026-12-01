defmodule Ket.Pipelines.Export do
  @moduledoc """
  Writes one window of one table to a destination, executed in ClickHouse (02 §12.1): `INSERT INTO FUNCTION
  s3(...) | azureBlobStorage(...) | url(...) | file(...) SELECT …` on `:batch`, so rows never pass through
  Elixir. Every value (env, window, url, credentials, paths, filter values) is a bound query parameter; the only
  interpolated text is the database and function identifiers (checked against `@ident`), column names (checked
  against `@ident` and the columns ClickHouse reports for the export's SELECT), fixed type names and the constant
  per-table SQL below.

  Files: `<prefix>/<path_template>/<run_id>-0.<ext>` (default template `{table}/dt=YYYY-MM-DD/hour=HH`) and
  `_manifest.json` beside it (rows, min/max watermark, schema hash, format, columns). Writes truncate, so a retry
  of the same run overwrites its files. An `http` destination gets the data file POSTed to its URL and no
  manifest. Every statement carries the query id `<run_id>-<table>-<step>`, so `cancel/2` can kill it.

  Cluster mode (`KET_CH_CLUSTER`): `events` is read through `events_dist` and every other table through
  `cluster('<name>', db.table)`, so a run covers every shard.

  Statements go as `multipart/form-data` POSTs, so the bound credentials never sit in the request URI (which
  ClickHouse logs at trace level and proxies log too).

  Late data: a raw table's window is closed `received_at`-wise 10 min after it ends; a row that reaches ClickHouse
  later (an edge or batcher stuck behind the WAL for longer) is in no file, and aggregate tables are windowed by
  event time, so an offline batch flushed hours late does not re-export its merged user, session or exposure row.
  Re-run such windows with `exports.backfill` (`rerun: true`).

  A backend where Ket drives exports instead (`Ket.Analytics.copies_exports?/0`, DuckDB and Doris; 11 §4.4) runs
  the same steps through `Ket.Pipelines.Export.Local`: its SELECTs, a file the database writes (DuckDB `COPY`) or
  Ket pages (Doris) and Ket uploads, or the destination the database writes itself (Doris Parquet to S3 with
  `INTO OUTFILE`, whose file names go into the manifest). Filters, column selection and stats are built with the
  active dialect, so ClickHouse runs the statements it always did.
  shortcut: no ingest watermark gates the window yet; hold windows on the batchers' checkpoints when one exists.
  """

  alias Ket.Pipelines.{Destination, Sign}
  alias Ket.Pipelines.Export.Local

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/

  @raw ~w(events feedback ai_requests crash_occurrences)
  @tables @raw ++
            ~w(users sessions user_properties_latest group_properties_latest flag_exposures heatmap_points)

  @doc "The tables a destination may export (02 §12.1, plus group properties, flag exposures and heatmaps)."
  def tables, do: @tables

  @from "fromUnixTimestamp64Milli({from:Int64}, 'UTC')"
  @to "fromUnixTimestamp64Milli({to:Int64}, 'UTC')"

  # {SELECT, watermark column}. Raw tables: rows received in the window with the canonical user id. Aggregates:
  # merged rows whose last activity falls in the window, so a row with newer activity is exported again later.
  # Heatmap points have no received_at: their click time is the watermark (points arriving later than the
  # 10 min lateness are not exported). The outer SELECT (`outer/4`) turns UUID and JSON columns into strings.
  defp query(table, src, canon) when table in @raw do
    {"""
     SELECT * EXCEPT (user_id), #{canon}(user_id) AS user_id
     FROM #{src}
     WHERE env_id = {env:UUID} AND received_at >= #{@from} AND received_at < #{@to}
     """, "received_at"}
  end

  defp query("heatmap_points", src, canon) do
    {"""
     SELECT * EXCEPT (user_id), #{canon}(user_id) AS user_id
     FROM #{src}
     WHERE env_id = {env:UUID} AND ts >= #{@from} AND ts < #{@to}
     """, "ts"}
  end

  defp query("users", src, canon) do
    {"""
     SELECT env_id, #{canon}(user_id) AS user_id, min(first_seen) AS first_seen, max(last_seen) AS last_seen,
       sum(event_count) AS event_count, argMaxIfMerge(app_user_id) AS app_user_id,
       argMaxMerge(last_country) AS last_country, argMaxMerge(last_os) AS last_os,
       argMaxMerge(last_app_version) AS last_app_version,
       argMinMerge(initial_referring_domain) AS initial_referring_domain,
       argMinMerge(initial_utm_source) AS initial_utm_source
     FROM #{src} WHERE env_id = {env:UUID}
     GROUP BY env_id, user_id
     HAVING last_seen >= #{@from} AND last_seen < #{@to}
     """, "last_seen"}
  end

  defp query("sessions", src, canon) do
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
     FROM #{src} WHERE env_id = {env:UUID}
     GROUP BY env_id, session_id
     HAVING end_ts >= #{@from} AND end_ts < #{@to}
     """, "end_ts"}
  end

  defp query("user_properties_latest", src, canon) do
    {"""
     SELECT env_id, #{canon}(user_id) AS user_id, key, argMax(value, version) AS value,
       toString(argMax(value_type, version)) AS value_type, max(ts) AS ts
     FROM #{src} WHERE env_id = {env:UUID}
     GROUP BY env_id, user_id, key
     HAVING argMax(is_deleted, version) = 0 AND ts >= #{@from} AND ts < #{@to}
     """, "ts"}
  end

  defp query("group_properties_latest", src, _canon) do
    {"""
     SELECT env_id, group_type_index, group_key, key, argMax(value, version) AS value,
       toString(argMax(value_type, version)) AS value_type, max(ts) AS ts
     FROM #{src} WHERE env_id = {env:UUID}
     GROUP BY env_id, group_type_index, group_key, key
     HAVING argMax(is_deleted, version) = 0 AND ts >= #{@from} AND ts < #{@to}
     """, "ts"}
  end

  defp query("flag_exposures", src, canon) do
    {"""
     SELECT env_id, flag_key, day, #{canon}(user_id) AS user_id, variant, any(flag_id) AS flag_id,
       any(experiment_id) AS experiment_id, min(first_ts) AS first_ts, max(last_ts) AS last_ts,
       sum(exposures) AS exposures, any(distinct_id) AS distinct_id, any(rule_id) AS rule_id,
       max(flag_version) AS flag_version
     FROM #{src} WHERE env_id = {env:UUID}
     GROUP BY env_id, flag_key, day, user_id, variant
     HAVING last_ts >= #{@from} AND last_ts < #{@to}
     """, "last_ts"}
  end

  @doc """
  Exports `table` for `run` to `dest`. `ctx`: `conn`, `database`, `canon_fn`, `env` (UUID string), optional
  `cluster` (the ClickHouse cluster name) and `deadline` (monotonic ms the run's statements must end by). Returns
  the manifest it wrote. `{:error, {:config, message}}` is a destination setting that cannot work (a column the
  table does not have): retrying does not help.
  """
  @spec table(String.t(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def table(table, dest, run, ctx) when table in @tables do
    with :ok <- ident(ctx.database),
         :ok <- ident(ctx.canon_fn),
         {:ok, src} <- source(ctx.database, table, ctx[:cluster]) do
      {inner, watermark} =
        if local?(),
          do: Local.query(table, src, ctx.canon_fn),
          else: query(table, src, ctx.canon_fn)

      dir = dir(dest, table, run)
      file = "#{run.id}-0.#{ext(dest)}"
      qid = &"#{run.id}-#{table}-#{&1}"
      lim = fn -> limits(ctx[:deadline]) end

      params = %{
        "env" => ctx.env,
        "from" => DateTime.to_unix(run.window_start, :millisecond),
        "to" => DateTime.to_unix(run.window_end, :millisecond)
      }

      with {:ok, columns} <- describe(ctx.conn, inner, params, qid.("describe"), table),
           {:ok, filtered, fparams} <- filtered(inner, columns, rules(dest.filters, table)),
           params = Map.merge(params, fparams),
           {:ok, select, out_cols} <- outer(filtered, columns, rules(dest.columns, table), dest),
           {:ok, stats} <-
             stats(ctx.conn, filtered, watermark, params, out_cols, qid.("stats"), lim.()),
           {:ok, files} <-
             written(
               write(
                 ctx.conn,
                 {dir, file},
                 select,
                 params,
                 stats,
                 dest,
                 {qid.("data"), lim.()},
                 order(table, out_cols)
               ),
               file
             ),
           manifest = manifest(table, run, stats, select, files, dest, out_cols),
           :ok <-
             write_manifest(ctx.conn, dest, join(dir, "_manifest.json"), manifest, qid, lim.()) do
        {:ok, manifest}
      end
    end
  end

  @doc false
  # the table a run reads: in cluster mode the Distributed `events_dist`, or every shard through cluster()
  def source(db, table, nil), do: {:ok, "#{db}.#{base_table(table)}"}
  def source(db, "events", _cluster), do: {:ok, "#{db}.events_dist"}

  def source(db, table, cluster) do
    with :ok <- ident(cluster), do: {:ok, "cluster('#{cluster}', #{db}.#{base_table(table)})"}
  end

  defp base_table("user_properties_latest"), do: "user_properties"
  defp base_table("group_properties_latest"), do: "group_properties"
  defp base_table(t), do: t

  @doc false
  # {max_execution_time s, client timeout ms} for one statement: at most 3,600 s, and never past the run's
  # deadline, so a run of many tables ends before its Oban job times out
  def limits(nil), do: {3_600, timeout()}

  def limits(deadline) do
    s = (deadline - System.monotonic_time(:millisecond)) |> div(1000) |> min(3_600) |> max(1)
    {s, s * 1000 + 100_000}
  end

  # exports Ket drives (DuckDB files, Doris pages or INTO OUTFILE)
  defp local?, do: Ket.Analytics.copies_exports?()

  # a derived table's alias: ClickHouse takes none (its statements stay as they were), Doris requires one
  defp as, do: if(local?(), do: " AS ket_s", else: "")

  # the data file names: the one Ket names, or the ones the database chose (Doris INTO OUTFILE)
  defp written(:ok, file), do: {:ok, [file]}
  defp written({:ok, files}, _file) when is_list(files), do: {:ok, files}
  defp written(error, _file), do: error

  # the columns a paging backend orders an export by: the table's key among the selected columns
  @order %{
    "users" => ~w(env_id user_id),
    "sessions" => ~w(env_id session_id),
    "user_properties_latest" => ~w(env_id user_id key),
    "group_properties_latest" => ~w(env_id group_type_index group_key key),
    "flag_exposures" => ~w(env_id flag_key day user_id variant),
    "heatmap_points" => ~w(env_id ts uuid)
  }
  # (a selection that drops a key column leaves ties, so every other orderable selected column breaks them: OFFSET
  # pages then neither overlap nor skip)
  defp order(table, out_cols) do
    names = Enum.map(out_cols, &elem(&1, 0))
    key = Map.get(@order, table, ~w(env_id received_at uuid))
    picked = Enum.filter(key, &(&1 in names))

    if picked == key do
      picked
    else
      picked ++
        for {n, t} <- out_cols,
            n not in picked,
            not (t =~ ~r/\A(Nullable\()?(JSON|Array|Map|Tuple)/),
            do: n
    end
  end

  # reads on a local-file backend stay off its writer (`:batch` is a writer pool there)
  defp read_opts(opts), do: if(local?(), do: [{:read_only, true} | opts], else: opts)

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
      with {:ok, type} <- column_type(types, f["column"]),
           {:ok, cond, p} <- condition(f["column"], base_type(type), f["op"], f["value"], "f#{i}") do
        {:cont, {:ok, [cond | conds], Map.merge(params, p)}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, conds, params} ->
        {:ok, "SELECT * FROM (#{inner})#{as()} WHERE " <> Enum.join(Enum.reverse(conds), " AND "),
         params}

      error ->
        error
    end
  end

  defp column_type(types, col) do
    case Map.fetch(types, col) do
      {:ok, type} -> {:ok, type}
      :error -> {:error, {:config, "filter column #{col} is not a column of this table"}}
    end
  end

  @doc false
  # Nullable(...) / LowCardinality(...) stripped: {:integer, bound type}, :number, :time or :string comparison;
  # integers compare as themselves (bound as at least 64 bits), since Float64 loses precision past 2^53
  def base_type(type) do
    t = Regex.replace(~r/\A(?:Nullable|LowCardinality)\((.*)\)\z/, type, "\\1")
    t = Regex.replace(~r/\A(?:Nullable|LowCardinality)\((.*)\)\z/, t, "\\1")
    int = Regex.run(~r/\A(U?)Int(\d+)\z/, t, capture: :all_but_first)

    cond do
      int -> {:integer, "#{hd(int)}Int#{max(String.to_integer(List.last(int)), 64)}"}
      t =~ ~r/\A(Float\d+|Decimal|Bool)/ -> :number
      t =~ ~r/\A(Date|DateTime)/ -> :time
      true -> :string
    end
  end

  # one filter as SQL with its parameter; only fixed SQL and the checked column name are interpolated
  defp condition(col, kind, op, value, name) when op in ~w(in not_in) do
    with {:ok, expr, type, values} <- typed(col, kind, value) do
      in_list = Ket.Analytics.dialect().in_list(expr, "{#{name}:Array(#{type})}")
      {:ok, if(op == "in", do: in_list, else: "NOT (#{in_list})"), %{name => values}}
    end
  end

  defp condition(col, _kind, "contains", value, name) do
    d = Ket.Analytics.dialect()
    pos = d.position(d.str(d.quote_ident(col)), "{#{name}:String}")
    {:ok, "#{pos} > 0", %{name => to_string(value)}}
  end

  defp condition(col, kind, op, value, name) do
    with {:ok, expr, type, v} <- typed(col, kind, value) do
      sql_op =
        Map.fetch!(
          %{"eq" => "=", "neq" => "!=", "gt" => ">", "gte" => ">=", "lt" => "<", "lte" => "<="},
          op
        )

      {:ok, "#{expr} #{sql_op} {#{name}:#{type}}", %{name => v}}
    end
  end

  # a value that is not a number / time fails the run as a setting error, never a silent 0
  defp typed(col, kind, value), do: typed(col, kind, value, Ket.Analytics.dialect())

  defp typed(col, :number, value, d),
    do: convert(col, value, &num/1, "a number", {d.to_float(d.quote_ident(col)), "Float64"})

  defp typed(col, :time, value, d),
    do:
      convert(
        col,
        value,
        &time/1,
        "an RFC 3339 time, a date or epoch milliseconds",
        {d.time_ms(d.quote_ident(col)), "Int64"}
      )

  defp typed(col, {:integer, type}, value, d),
    do: convert(col, value, &int(&1, type), "an integer of #{type}", {d.quote_ident(col), type})

  defp typed(col, :string, value, d), do: {:ok, d.str(d.quote_ident(col)), "String", str(value)}

  defp convert(col, value, fun, what, {expr, type}) do
    converted = value |> List.wrap() |> Enum.map(fun)

    cond do
      :error in converted -> {:error, {:config, "filter value for #{col} is not #{what}"}}
      is_list(value) -> {:ok, expr, type, Enum.map(converted, &elem(&1, 1))}
      true -> {:ok, expr, type, elem(hd(converted), 1)}
    end
  end

  defp num(true), do: {:ok, 1.0}
  defp num(false), do: {:ok, 0.0}
  defp num(n) when is_number(n), do: {:ok, n / 1}

  defp num(s) when is_binary(s) do
    case Float.parse(s) do
      {f, ""} -> {:ok, f}
      _ -> :error
    end
  end

  defp num(_), do: :error

  defp int(true, _type), do: {:ok, 1}
  defp int(false, _type), do: {:ok, 0}
  defp int(n, type) when is_integer(n), do: int_range(n, type)
  defp int(f, type) when is_float(f) and f == trunc(f), do: int_range(trunc(f), type)

  defp int(s, type) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> int_range(n, type)
      _ -> :error
    end
  end

  defp int(_, _type), do: :error

  defp int_range(n, "UInt" <> bits), do: in_range(n, 0, 2 ** String.to_integer(bits))

  defp int_range(n, "Int" <> bits) do
    half = 2 ** (String.to_integer(bits) - 1)
    in_range(n, -half, half)
  end

  defp in_range(n, lo, hi) when n >= lo and n < hi, do: {:ok, n}
  defp in_range(_n, _lo, _hi), do: :error

  defp time(n) when is_integer(n), do: {:ok, n}
  defp time(f) when is_float(f), do: {:ok, trunc(f)}

  defp time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, at, _} ->
        {:ok, DateTime.to_unix(at, :millisecond)}

      _ ->
        case Date.from_iso8601(s) do
          {:ok, d} -> {:ok, DateTime.to_unix(DateTime.new!(d, ~T[00:00:00]), :millisecond)}
          _ -> :error
        end
    end
  end

  defp time(_), do: :error

  defp str(l) when is_list(l), do: Enum.map(l, &str/1)
  defp str(v), do: to_string(v)

  # shortcut: the stats scan reads the window a second time; take written_rows from the insert summary and
  # min/max from the minmax index when exports of large windows get slow
  defp stats(conn, select, watermark, params, out_cols, qid, {max_s, timeout}) do
    d = Ket.Analytics.dialect()

    count = if local?(), do: "count(*)", else: "count()"

    sql = """
    SELECT #{count}, #{d.to_unix_ms("min(#{watermark})")}, #{d.to_unix_ms("max(#{watermark})")}
    FROM (#{select})#{as()}
    """

    case Ket.Analytics.query(
           {sql, params},
           read_opts(
             conn: conn,
             settings: [query_id: qid] ++ settings(nil, max_s),
             timeout: timeout,
             multipart: true
           )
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
  defp describe(conn, select, params, qid, table) do
    if local?(),
      do: Local.describe(conn, select, params, table),
      else: ch_describe(conn, select, params, qid)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp ch_describe(conn, select, params, qid) do
    case Ket.Analytics.query({"DESCRIBE TABLE (#{select})", params},
           conn: conn,
           settings: [query_id: qid] ++ settings(nil),
           multipart: true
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
        d = Ket.Analytics.dialect()
        json_text = if local?(), do: &d.str/1, else: &"toJSONString(#{&1})"
        exprs = Enum.map_join(cols, ", ", &column_expr(&1, d, jsonl?, json_text))

        {:ok, "SELECT #{exprs} FROM (#{inner})#{as()}", cols}
    end
  end

  defp column_expr({n, t}, d, jsonl?, json_text) do
    q = d.quote_ident(n)

    case t do
      "JSON" <> _ when jsonl? -> q
      "JSON" <> _ -> "#{json_text.(q)} AS #{q}"
      t when t in ["UUID", "Nullable(UUID)"] -> "#{d.str(q)} AS #{q}"
      _ -> q
    end
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  # an empty window writes only its manifest
  defp write(_conn, _sink, _select, _params, %{rows: 0}, _dest, _qid, _order), do: :ok

  defp write(conn, {dir, file}, select, params, _stats, dest, {qid, {max_s, timeout}}, order) do
    if local?() do
      Local.write(dest, join(dir, file), {select, params}, conn, timeout, order)
    else
      {sink, sink_params} = sink(dest, join(dir, file), format(dest))

      exec(
        conn,
        "INSERT INTO FUNCTION #{sink} #{select}",
        Map.merge(params, sink_params),
        settings(dest, max_s),
        qid,
        timeout
      )
    end
  end

  defp write_manifest(_conn, %{kind: :http}, _path, _manifest, _qid, _lim), do: :ok

  defp write_manifest(conn, dest, path, manifest, qid, {max_s, timeout}) do
    if local?(),
      do: Local.upload(dest, path, Jason.encode!(manifest), timeout),
      else: ch_manifest(conn, dest, path, manifest, qid, {max_s, timeout})
  end

  defp ch_manifest(conn, dest, path, manifest, qid, {max_s, timeout}) do
    {sink, sink_params} = sink(dest, path, "RawBLOB")
    sql = "INSERT INTO FUNCTION #{sink} SELECT {manifest:String}"

    exec(
      conn,
      sql,
      Map.put(sink_params, "manifest", Jason.encode!(manifest)),
      settings(dest, max_s),
      qid.("manifest"),
      timeout
    )
  end

  # multipart: the bound parameters (credentials among them) go in the POST body, not the request URI
  defp exec(conn, sql, params, settings, qid, timeout \\ timeout()) do
    case Ket.Analytics.query({sql, params},
           conn: conn,
           settings: [query_id: qid] ++ settings,
           timeout: timeout,
           multipart: true
         ) do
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
    %URI{path: path} = uri = URI.parse(url)
    [container | rest] = path |> String.trim("/") |> String.split("/")
    # a non-default port stays (an emulator such as Azurite)
    account = URI.to_string(%URI{uri | path: nil, query: nil, fragment: nil, userinfo: nil})
    %{account_url: account, container: container, prefix: Enum.join(rest, "/")}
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
  def settings(dest, max_s \\ 3_600) do
    [
      # the dt=/hour= directories are plain names, not hive partition columns
      use_hive_partitioning: 0,
      # exports share the batch pool with rollups and cohorts (02 §12.1 risk): fewer threads, a longer limit
      max_threads: 2,
      max_execution_time: max_s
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
  through `Ket.Egress`. ClickHouse cannot delete files, so a `file` probe stays (`removed: false`); on a
  local-file backend (DuckDB) Ket uploads the probe itself (`Ket.Pipelines.Export.Local.upload/4`) and removes a
  `file` probe too.
  """
  @spec probe(map(), map()) :: map()
  def probe(dest, ctx) do
    t0 = System.monotonic_time(:millisecond)
    path = "_ket_probe/" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower) <> ".json"

    body = Jason.encode!(%{ket_probe: true, destination_id: dest.id, at: DateTime.utc_now()})

    write = if local?(), do: Local.upload(dest, path, body), else: ch_probe(dest, path, body, ctx)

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

  defp ch_probe(dest, path, body, ctx) do
    qid = "probe-" <> Path.basename(path, ".json")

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
        sql = "INSERT INTO FUNCTION #{sink} SELECT {probe:String}"
        exec(ctx.conn, sql, Map.put(p, "probe", body), settings(dest), qid)
    end
  end

  defp probe_path(%{kind: :http}, _path), do: nil
  defp probe_path(_d, path), do: path

  defp remove(%{kind: kind} = d, path) when kind in [:s3, :gcs] do
    url = object_url(d, path)
    creds = %{key: d.access_key_id, secret: d.secret_access_key, region: d.region}
    delete(url, Sign.sigv4("DELETE", url, creds))
  end

  defp remove(%{kind: :azure} = d, path) do
    url = Local.azure_url(d, path)
    delete(url, Sign.azure("DELETE", url, %{account: d.access_key_id, key: d.secret_access_key}))
  end

  # a local-file backend wrote the probe itself (`Ket.Pipelines.Export.Local`), so it can remove it; the path is
  # the destination's checked relative path under the install's root
  # sobelow_skip ["Traversal.FileModule"]
  defp remove(%{kind: :file} = d, path) do
    if local?(), do: {File.rm(Local.file_path(d, path)) == :ok, nil}, else: {false, nil}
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
