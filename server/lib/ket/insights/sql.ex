defmodule Ket.Insights.SQL do
  @moduledoc """
  The SQL editor (02 §10.7): a KetQL or raw ClickHouse query, translated by `Ket.Query.KetQL` and run through
  `Ket.Query.Executor` as the environment's own database user (`Ket.Analytics.editor_ensure/2`) against its view database.

  The environment boundary is ClickHouse's: that user can read only its own views, whose definer is row-policy
  filtered to the environment. On DuckDB (no database users) it is `Ket.Analytics.DuckDB.Editor`: the env's view
  schema plus a check of every statement on DuckDB's parse tree; raw queries there are `dialect: "duckdb"`. Here: the statement-shape checks, the forced outer `LIMIT #{10_000}` (full results go
  through exports and `download/3`), the 02 §10.5 limits and concurrency slots, a unique ClickHouse query id (killed
  if Ket stops waiting), JSON results with column types, and ClickHouse errors mapped back to source positions.

  Result: `%{columns: [%{name, type}], rows: [[value]], sql, meta: %{query_id, query_ms, rows_read, bytes_read,
  row_limit, truncated, cached}}`. Values are ClickHouse's JSON encoding (`JSONCompact`).

  Around `run/2` (02 §10.7–§10.9, and what the mature editors add):

    * result cache (`Ket.Insights.Cache`, `opts[:cache]`): keyed on the translated SQL and params, the env's
      `config_version` and the minute, so two KetQL spellings of one query share an entry; 60 s TTL;
    * saved views (`opts[:views]`, `[%{name, query}]` from `Ket.Insights.Saved.views/1`): a KetQL query naming a
      project's saved SQL view gets it (and the views it names, 3 levels) as a leading CTE, translated with the
      query, so it runs as the same env user;
    * typed properties (`opts[:prop_types]`, `prop_types/1`): inferred per env from recent events
      (`JSONAllPathsWithTypes`) and `user_properties_latest.value_type`, cached 10 minutes;
    * query history (`opts[:history]` `%{actor_kind, actor_id}`): the text, dialect, status, time and row count of
      every run, never the result (`Ket.Insights.SQL.History`);
    * `run_async/3` (02 §10.5 long queries), `download/3` (CSV or JSON of up to #{99_999} rows within the
      profile's byte cap), `schema/1` (views, columns, properties with types, group types, cohorts),
      `column_values/2` (sample values), `estimate/2` (`EXPLAIN ESTIMATE` totals, no table names).
  """
  require Logger

  alias Ket.Analytics.Dialect
  alias Ket.Error
  alias Ket.Insights
  alias Ket.Insights.{Async, Cache}
  alias Ket.Insights.SQL.History
  alias Ket.Query.{Compiled, Ctx, Executor, KetQL, Limits}

  @row_limit 10_000
  @download_limit 99_999
  # Ket decodes and re-encodes a download (CSV defusing), several copies of the body: well below the profile's 64 MiB
  @download_bytes 16 * 1024 * 1024
  # ClickHouse no longer knows the env user (192 UNKNOWN_USER, 516 AUTHENTICATION_FAILED): a reset, or a drop elsewhere
  @auth_lost [192, 516]
  @prefix "SELECT * FROM (\n"
  @estimate "EXPLAIN ESTIMATE "
  @ttl 60_000
  @types_ttl 600_000
  @max_view_depth 3
  @word ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @key ~r/\A[\p{L}\p{N}_$@:\/+\- .]{1,128}\z/u

  @doc """
  Translates without running. `input`: `query`, `dialect`, `params`, `variables`. `opts`: `:env_id` (`env_…` or UUID),
  `:database` (base), `:secret`, `:admin_conn`, `:views`, plus the `Ket.Query.KetQL` resolution options.
  """
  @spec translate(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def translate(input, opts) do
    with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
         {:ok, creds} <- creds(ctx, opts),
         {:ok, t, _src} <- do_translate(input, creds, opts) do
      {:ok,
       %{sql: backend_sql(input, t.sql), params: t.params, referenced_views: t.referenced_views}}
    end
  end

  # the KetQL translation as the active backend runs it (Doris rewrites the ClickHouse forms, #197)
  defp backend_sql(input, sql),
    do:
      if(raw?(input),
        do: sql,
        else: IO.iodata_to_binary(Dialect.rewrite(Ket.Analytics.dialect(), sql))
      )

  # a query in the backend's own dialect runs as written
  defp raw?(input), do: (input[:dialect] || "ketql") != "ketql"

  @doc """
  Runs one query. Same as `translate/2`, plus `:conn` (the read pool, default `:read`), `:request_id`,
  `:cache` (`true` | `:refresh`), `:config_version` and `:history`.
  """
  @spec run(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def run(input, opts) do
    t0 = System.monotonic_time(:millisecond)

    res =
      with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
           {:ok, creds} <- creds(ctx, opts),
           {:ok, t, src} <- do_translate(input, creds, opts) do
        id = query_id(opts)
        compiled = compiled(ctx, t, @row_limit, opts)

        ctx
        |> execute(compiled, id, creds, Keyword.put(opts, :raw, raw?(input)))
        |> shape(t, id, src, Keyword.put(opts, :row_limit, @row_limit))
      end

    record(input, opts, res, System.monotonic_time(:millisecond) - t0)
    res
  end

  @doc "`run/2` through the long-query path (`Ket.Insights.Async`): `{:running, query_id}` after `wait_ms`."
  @spec run_async(map, keyword, non_neg_integer) ::
          {:ok, map} | {:error, Error.t()} | {:running, String.t()}
  def run_async(input, opts, wait_ms) do
    admin = opts[:admin_conn] || :write

    with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]) do
      Async.start(ctx.env_id, :sql, &run(input, Keyword.put(opts, :request_id, &1)), wait_ms,
        progress: &Async.ch_progress(admin, &1),
        kill: &Async.ch_kill(admin, &1)
      )
    end
  end

  @doc """
  The whole result (up to #{@download_limit} rows and 16 MiB of result data) as `format` `"csv"` (header row,
  RFC 4180) or `"json"` (`{columns, rows}`): `%{format, content_type, content, rows, truncated, sql}`. Same input and
  options as `run/2`; not cached.
  """
  @spec download(map, keyword, String.t()) :: {:ok, map} | {:error, Error.t()}
  def download(input, opts, format) when format in ["csv", "json"] do
    t0 = System.monotonic_time(:millisecond)

    res =
      with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
           {:ok, creds} <- creds(ctx, opts),
           {:ok, t, src} <- do_translate(input, creds, opts) do
        id = query_id(opts)

        # limit + 1 rows tell a truncated download: exactly the `ket_sql` profile's max_result_rows (100000)
        compiled = compiled(ctx, t, @download_limit, opts)

        settings =
          compiled.settings
          |> Keyword.put(:max_result_rows, @download_limit + 1)
          |> Keyword.put(:max_result_bytes, @download_bytes)

        compiled = %{compiled | settings: settings}

        with {:ok, r} <-
               ctx
               |> execute(
                 compiled,
                 id,
                 creds,
                 opts |> Keyword.delete(:cache) |> Keyword.put(:raw, raw?(input))
               )
               |> shape(t, id, src, Keyword.put(opts, :row_limit, @download_limit)) do
          {:ok, encode(format, r)}
        end
      end

    record(input, opts, res, System.monotonic_time(:millisecond) - t0)
    res
  end

  def download(_, _, _), do: {:error, Error.new(:invalid_input, "format is csv or json")}

  @doc """
  The statement an ad-hoc export (02 §12.2) streams: the translated query (saved views expanded) without the
  editor's row cap, run as the environment's ClickHouse export user `ket_sqlx_<hex>` (the views of `run/2`, under
  the `ket_sql_export` caps; the caller sets `max_result_rows`). Same input and opts as `run/2`. Returns `%{sql,
  params, settings, creds}`.
  """
  @spec export_statement(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def export_statement(input, opts) do
    with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
         {:ok, creds} <- creds(ctx, opts, true),
         {:ok, t, _src} <- do_translate(input, creds, opts) do
      comment =
        Jason.encode!(%{env_id: ctx.env_id, op: "exports.create", request_id: opts[:request_id]})

      {:ok,
       %{
         sql: @prefix <> t.sql <> "\n)",
         params: t.params,
         settings: Limits.settings(ctx.limits, comment),
         creds: creds
       }}
    end
  end

  defp encode("json", r) do
    body = Jason.encode!(%{columns: r.columns, rows: r.rows})

    %{
      format: "json",
      content_type: "application/json",
      content: body,
      rows: length(r.rows),
      truncated: r.meta.truncated,
      sql: r.sql
    }
  end

  defp encode("csv", r) do
    lines = [
      Enum.map(r.columns, & &1.name) | Enum.map(r.rows, fn row -> Enum.map(row, &cell/1) end)
    ]

    %{
      format: "csv",
      content_type: "text/csv",
      content: Enum.map_join(lines, "", &(Enum.map_join(&1, ",", fn c -> esc(c) end) <> "\r\n")),
      rows: length(r.rows),
      truncated: r.meta.truncated,
      sql: r.sql
    }
  end

  defp cell(nil), do: ""
  defp cell(v) when is_binary(v), do: defuse(v)
  defp cell(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp cell(v), do: Jason.encode!(v)

  # end-user text a spreadsheet would run as a formula gets a leading ' (OWASP CSV injection); numbers stay
  defp defuse(v) do
    if v =~ ~r/\A[=+\-@\t\r]/ and not (v =~ ~r/\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/),
      do: "'" <> v,
      else: v
  end

  defp esc(v) do
    if String.contains?(v, [",", "\"", "\n", "\r"]),
      do: "\"" <> String.replace(v, "\"", "\"\"") <> "\"",
      else: v
  end

  # a query in the backend's own dialect runs as written (KetQL output is ClickHouse SQL, which DuckDB reads through
  # its function shim)
  defp raw?(input), do: (input[:dialect] || "ketql") != "ketql"

  defp query_id(opts),
    do:
      "#{opts[:request_id] || "sql"}-#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}"

  defp compiled(ctx, t, limit, opts) do
    comment =
      Jason.encode!(%{
        env_id: ctx.env_id,
        op: opts[:op] || "sql.query",
        request_id: opts[:request_id]
      })

    %Compiled{
      kind: :sql,
      sql: @prefix <> t.sql <> "\n) LIMIT #{limit + 1}",
      params: t.params,
      # wait_end_of_query: an error mid-stream comes back as an error, not a cut-off body
      settings:
        Limits.settings(ctx.limits, comment) ++
          [wait_end_of_query: 1, http_write_exception_in_output_format: 0]
    }
  end

  defp execute(ctx, compiled, id, creds, opts) do
    exec = [
      conn: opts[:conn] || :read,
      query_id: id,
      format: "JSONCompact",
      ch_message: true,
      raw: opts[:raw] || false
    ]

    run = fn -> Insights.with_slot(ctx, fn -> ch_run(ctx, compiled, exec ++ creds, opts) end) end

    case opts[:cache] do
      mode when mode in [true, :refresh] ->
        now_ms = System.system_time(:millisecond)

        key =
          Cache.key(ctx.env_id, compiled, %{
            config_version: opts[:config_version],
            now_bucket: {:sql, div(now_ms, @ttl)}
          })

        Cache.fetch(key, run, %{
          refresh: mode == :refresh,
          ttl: @ttl,
          now: DateTime.utc_now(),
          env_id: ctx.env_id,
          on_abandon: fn -> Async.ch_kill(opts[:admin_conn] || :write, id) end
        })

      _ ->
        run.()
    end
  end

  # ---- saved views ----

  defp do_translate(input, creds, opts) do
    src = input[:query]

    with {:ok, full, shift} <- expand_views(src, input[:dialect] || "ketql", opts[:views] || []) do
      case KetQL.translate(full, ketql_opts(input, creds, opts)) do
        {:ok, t} -> {:ok, %{t | source_map: shift_map(t.source_map, shift)}, src}
        {:error, %Error{details: %{position: p}} = e} -> {:error, relocate(e, src, p - shift)}
        error -> error
      end
    end
  end

  defp shift_map(map, 0), do: map
  defp shift_map(map, shift), do: for({o, s} <- map, do: {o, s - shift})

  defp relocate(e, src, p) when p >= 0 and is_binary(src),
    do: %{e | details: Map.merge(e.details, KetQL.location(src, p))}

  defp relocate(e, _src, _p), do: %{e | details: Map.put(e.details, :in_view, true)}

  # `WITH <view> AS (…), … <query>`; `shift` = bytes added before the user's text
  defp expand_views(src, "ketql", [_ | _] = views) when is_binary(src) do
    by_name = Map.new(views, &{&1.name, &1.query})

    case collect(src, by_name, [], MapSet.new(), 0) do
      {:ok, []} ->
        {:ok, src, 0}

      {:ok, names} ->
        # own lines: a view ending in a `--` comment must not comment out the `)`
        ctes = Enum.map_join(names, ", ", &"#{&1} AS (\n#{view_body(by_name[&1])}\n)")

        full =
          case Regex.run(~r/\A((?:\s|--[^\n]*\n|\/\*.*?\*\/)*)WITH\b/is, src, return: :index) do
            [{0, n} | _] -> "WITH " <> ctes <> ", " <> binary_part(src, n, byte_size(src) - n)
            _ -> "WITH " <> ctes <> "\n" <> src
          end

        {:ok, full, byte_size(full) - byte_size(src)}

      error ->
        error
    end
  end

  defp expand_views(src, _dialect, _views), do: {:ok, src, 0}

  defp view_body(q), do: q |> String.trim_trailing() |> String.trim_trailing(";")

  # dependencies first; a view named again is kept once; deeper than 3 or a cycle is an error
  defp collect(text, by_name, acc, path, depth) do
    # names in literals or comments, and names the text's own WITH defines, are not view references
    code = Regex.replace(~r/'(?:[^'\\]|\\.|'')*'|--[^\n]*|\/\*.*?\*\//s, text, " ")

    own =
      ~r/\b([A-Za-z_][A-Za-z0-9_]*)\s+AS\s*\(/i
      |> Regex.scan(code, capture: :all_but_first)
      |> List.flatten()

    # names (bare or quoted), not a function call or `x.name`
    refs =
      ~r/'(?:[^'\\]|\\.)*'|--[^\n]*|\/\*.*?\*\/|[`"]([A-Za-z_]\w*)[`"]|`[^`]*`|"(?:[^"\\]|\\.)*"|(?<![.\w])([A-Za-z_]\w*)\b(?!\s*\()/s
      |> Regex.scan(code)
      |> Enum.flat_map(fn [_ | names] -> Enum.reject(names, &(&1 == "")) end)
      |> Enum.uniq()
      |> Enum.filter(&(Map.has_key?(by_name, &1) and &1 not in own))

    Enum.reduce_while(refs, {:ok, acc}, fn name, {:ok, acc} ->
      case visit(name, by_name, acc, path, depth) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        error -> {:halt, error}
      end
    end)
  end

  defp visit(name, by_name, acc, path, depth) do
    cond do
      MapSet.member?(path, name) ->
        {:error, Error.new(:invalid_input, "saved view #{name} references itself")}

      name in acc ->
        {:ok, acc}

      depth >= @max_view_depth ->
        {:error, Error.new(:invalid_input, "saved views nest at most #{@max_view_depth} deep")}

      true ->
        with {:ok, acc} <-
               collect(by_name[name], by_name, acc, MapSet.put(path, name), depth + 1),
             do: {:ok, if(name in acc, do: acc, else: acc ++ [name])}
    end
  end

  # ---- schema browser ----

  @doc """
  The env's views and their columns, for editor completion (`sql.schema`): `%{views: [%{name, columns: [%{name,
  type}]}], properties: [%{scope: "event" | "user", key, type}], group_types: [%{name, index}], cohorts: [%{id,
  name}]}`. Properties come from `prop_types/1`; group types and cohorts from `opts`.
  """
  @spec schema(keyword) :: {:ok, map} | {:error, Error.t()}
  def schema(opts) do
    with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
         {:ok, creds} <- creds(ctx, opts),
         {:ok, %{rows: rows}} <-
           ch_run(
             ctx,
             columns_compiled(creds),
             [conn: opts[:conn] || :read, trusted: true] ++ creds,
             opts
           ) do
      views =
        rows
        |> Enum.chunk_by(&hd/1)
        |> Enum.map(fn [[t | _] | _] = cols ->
          %{name: t, columns: for([_, n, ty] <- cols, do: %{name: n, type: ty})}
        end)

      props =
        for {scope, keys} <- prop_types(opts) |> Enum.sort(),
            {k, ty} <- Enum.sort(keys),
            do: %{scope: scope, key: k, type: ty}

      {:ok,
       %{
         views: views,
         properties: props,
         group_types:
           for(
             {n, i} <- Enum.sort_by(opts[:group_types] || %{}, &elem(&1, 1)),
             do: %{name: n, index: i}
           ),
         cohorts: for(c <- opts[:cohorts] || [], do: %{id: c.id, name: c.name})
       }}
    end
  end

  # the env's views and columns: ClickHouse's system.columns as the env user; on DuckDB (no users) the catalog of
  # the env schema, a Ket statement the editor check does not apply to
  defp columns_compiled(creds) do
    {sql, params} =
      if Ket.Analytics.capabilities().editor_isolation == :parse_tree,
        do:
          {"SELECT table_name, column_name, data_type FROM duckdb_columns() WHERE schema_name = {db:String} " <>
             "ORDER BY table_name, column_index", %{"db" => creds[:database]}},
        else:
          {"SELECT table, name, type FROM system.columns WHERE database = currentDatabase() ORDER BY table, position",
           %{}}

    %Compiled{sql: sql, params: params, settings: [readonly: 2]}
  end

  @doc """
  The inferred property types of the env, `%{"event" => %{key => T}, "user" => %{key => T}}` with `T` one of
  KetQL's casts: event paths from the latest 10 000 events of the env's last day of events
  (`JSONAllPathsWithTypes`), user keys from `value_type`. A key seen with two types gets none (the bare `Dynamic`).
  Read as the env user, once for concurrent callers, cached 10 minutes; an error is no types and is not cached.
  """
  @spec prop_types(keyword) :: map
  def prop_types(opts) do
    with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
         {:ok, creds} <- creds(ctx, opts),
         {:ok, %{types: types}} <-
           Cache.fetch("prop_types:" <> ctx.env_id, fn -> read_types(ctx, creds, opts) end, %{
             ttl: @types_ttl,
             env_id: ctx.env_id
           }) do
      types
    else
      _ -> %{}
    end
  end

  defp read_types(ctx, creds, opts) do
    with {:ok, event} <- event_types(ctx, creds, opts),
         {:ok, user} <- user_types(ctx, creds, opts),
         do: {:ok, %{meta: %{}, types: %{"event" => event, "user" => user}}}
  end

  defp event_types(ctx, creds, opts) do
    # bounded to the env's last day of events: the sort key cannot read `ORDER BY timestamp` in order
    sql = """
    SELECT k, groupUniqArray(3)(m[k]) FROM (
      SELECT JSONAllPathsWithTypes(properties) AS m FROM (
        SELECT properties FROM events_all
        WHERE timestamp >= (SELECT max(timestamp) FROM events_all) - INTERVAL 1 DAY
        ORDER BY timestamp DESC LIMIT 10000
      )
    ) ARRAY JOIN mapKeys(m) AS k
    GROUP BY k ORDER BY k LIMIT 2000
    """

    types(sql, ctx, creds, opts, fn
      t when t in ["Int64", "UInt64", "Float64", "Int32", "UInt32"] -> "Float64"
      "Bool" -> "Bool"
      "String" -> "String"
      "DateTime64" <> _ -> "DateTime64(3)"
      "DateTime" <> _ -> "DateTime64(3)"
      _ -> nil
    end)
  end

  defp user_types(ctx, creds, opts) do
    sql = """
    SELECT key, groupUniqArray(3)(value_type) FROM (
      SELECT key, value_type FROM user_properties_latest WHERE value_type != 'null' LIMIT 100000
    ) GROUP BY key ORDER BY key LIMIT 2000
    """

    types(sql, ctx, creds, opts, fn
      t when t in ["int", "float"] -> "Float64"
      "bool" -> "Bool"
      "string" -> "String"
      "datetime" -> "DateTime64(3)"
      _ -> nil
    end)
  end

  defp types(sql, ctx, creds, opts, map) do
    compiled = %Compiled{sql: sql, params: %{}, settings: [readonly: 2, max_execution_time: 10]}

    with {:ok, %{rows: rows}} <-
           ch_run(ctx, compiled, [conn: opts[:conn] || :read] ++ creds, opts) do
      types =
        for [k, ts] <- rows,
            [t] <- [ts |> Enum.map(map) |> Enum.uniq()],
            t != nil,
            into: %{},
            do: {k, t}

      {:ok, types}
    end
  end

  @doc """
  The most frequent values of one column of one view (`sql.column_values`), run as the env user:
  `%{values: [%{value, count}]}` over the first 100 000 rows read. `params`: `view`, `column`, optional
  `property` (a key of the view's `properties` JSON column), `prefix`, `limit` (1..100, default 20).
  """
  @spec column_values(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def column_values(params, opts) do
    with :ok <- check(params[:view] in KetQL.views(), "unknown view"),
         :ok <- check(word?(params[:column]), "invalid column"),
         :ok <- check(property?(params), "property needs column properties and a valid key"),
         {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
         {:ok, creds} <- creds(ctx, opts) do
      ctx |> values_compiled(params, opts) |> run_values(ctx, creds, opts)
    end
  end

  defp word?(col), do: is_binary(col) and Regex.match?(@word, col)

  defp property?(%{property: nil}), do: true

  defp property?(%{property: k, column: "properties"}) when is_binary(k),
    do: Regex.match?(@key, k)

  defp property?(%{property: _}), do: false
  defp property?(_), do: true

  defp values_compiled(ctx, params, opts) do
    view = params[:view]
    limit = (params[:limit] || 20) |> min(100) |> max(1)

    expr =
      case params[:property] do
        nil -> "`#{params[:column]}`"
        k -> "`properties`.`#{String.replace(k, ".", "%2E")}`"
      end

    {where, qp} =
      case params[:prefix] do
        p when is_binary(p) and p != "" ->
          {"WHERE startsWith(v, {prefix:String})", %{"prefix" => p}}

        _ ->
          {"", %{}}
      end

    sql = """
      SELECT v, count() AS n FROM (
        SELECT toString(#{expr}) AS v FROM `#{view}` LIMIT 100000
      ) #{where} GROUP BY v ORDER BY n DESC, v LIMIT #{limit}
    """

    comment =
      Jason.encode!(%{env_id: ctx.env_id, op: "sql.column_values", request_id: opts[:request_id]})

    %Compiled{sql: sql, params: qp, settings: Limits.settings(ctx.limits, comment)}
  end

  defp run_values(compiled, ctx, creds, opts) do
    run = fn -> ch_run(ctx, compiled, [conn: opts[:conn] || :read] ++ creds, opts) end

    case Insights.with_slot(ctx, run) do
      {:ok, %{rows: rows}} ->
        {:ok, %{values: for([v, n] <- rows, do: %{value: v, count: n})}}

      {:error, %Error{code: :query_failed}} ->
        {:error, Error.new(:invalid_input, "no such column")}

      error ->
        error
    end
  end

  defp check(true, _), do: :ok
  defp check(_, msg), do: {:error, Error.new(:invalid_input, msg)}

  @doc """
  What a query would read (`sql.estimate`): ClickHouse's `EXPLAIN ESTIMATE` of the translated SQL, run as the env
  user, summed over the base tables, which are not named. The views filter on the env id, the first sort-key
  column of every exposed table, so the selected granules are the env's own (plus at most the boundary granule a
  part shares with a neighbouring env, the unit the estimate is in anyway). `%{rows, marks, parts, sql}`.
  """
  @spec estimate(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def estimate(input, opts) do
    with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
         {:ok, creds} <- creds(ctx, opts),
         {:ok, t, src} <- do_translate(input, creds, opts) do
      id = query_id(opts)

      comment =
        Jason.encode!(%{env_id: ctx.env_id, op: "sql.estimate", request_id: opts[:request_id]})

      # EXPLAIN ESTIMATE still runs scalar subqueries and builds IN sets: the env's slots and limits apply
      compiled = %Compiled{
        sql: @estimate <> t.sql,
        params: t.params,
        settings:
          Keyword.update!(Limits.settings(ctx.limits, comment), :max_execution_time, &min(&1, 10))
      }

      exec = [conn: opts[:conn] || :read, query_id: id, ch_message: true]
      run = fn -> ch_run(ctx, compiled, exec ++ creds, opts) end

      case Insights.with_slot(ctx, run) do
        {:ok, %{columns: cols, rows: rows}} ->
          {:ok,
           %{
             rows: sum(cols, rows, "rows"),
             marks: sum(cols, rows, "marks"),
             parts: sum(cols, rows, "parts"),
             sql: t.sql
           }}

        error ->
          shape(error, t, id, src, Keyword.put(opts, :prefix, @estimate))
      end
    end
  end

  defp sum(cols, rows, name) do
    i = Enum.find_index(cols, &(&1 == name))
    rows |> Enum.map(&Enum.at(&1, i)) |> Enum.sum()
  end

  # ---- history ----

  defp record(input, opts, res, ms) do
    with %{actor_id: actor_id} = h when is_binary(actor_id) <- opts[:history],
         {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]) do
      {status, code, rows} =
        case res do
          {:ok, %{rows: n}} when is_integer(n) -> {:ok, nil, n}
          {:ok, %{rows: rows}} -> {:ok, nil, length(rows)}
          {:error, %Error{code: c}} -> {:error, Atom.to_string(c), nil}
        end

      record_history(%{
        env_id: Ket.ID.encode("env", Ecto.UUID.dump!(ctx.env_id)),
        actor_kind: to_string(h[:actor_kind]),
        actor_id: actor_id,
        query: String.slice(input[:query] || "", 0, 65_536),
        dialect: input[:dialect] || "ketql",
        status: status,
        error_code: code,
        duration_ms: ms,
        rows: rows
      })
    end

    :ok
  end

  # best effort: a Postgres failure here must not turn a query that ran into an error
  defp record_history(attrs) do
    History.record(attrs)
  rescue
    e -> Logger.warning("ket sql: history not recorded (#{inspect(e.__struct__)})")
  end

  # ---- helpers ----

  defp creds(ctx, opts, export? \\ false) do
    Ket.Analytics.editor_ensure(ctx.env_id,
      conn: opts[:admin_conn] || :write,
      database: opts[:database],
      secret: opts[:secret],
      cluster: opts[:cluster],
      export: export?
    )
  end

  # the env user is set up again once when ClickHouse no longer knows it (this node's ready mark is stale)
  defp ch_run(ctx, compiled, exec, opts) do
    case Executor.run(compiled, exec) do
      {:error, %Error{details: %{ch_code: c}}} when c in @auth_lost ->
        Ket.Analytics.editor_forget(ctx.env_id, database: opts[:database])

        with {:ok, creds} <- creds(ctx, opts),
             do: Executor.run(compiled, Keyword.merge(exec, creds))

      other ->
        other
    end
  end

  defp ketql_opts(input, creds, opts) do
    [
      dialect: input[:dialect] || "ketql",
      database: creds[:database],
      params: input[:params] || %{},
      variables: input[:variables] || %{}
    ] ++ Keyword.take(opts, [:prop_types, :group_types, :cohorts])
  end

  defp shape({:ok, res}, t, id, _src, opts) do
    %{"meta" => cols, "data" => rows} =
      body = res.rows |> IO.iodata_to_binary() |> Jason.decode!()

    limit = opts[:row_limit] || @row_limit
    before = body["rows_before_limit_at_least"] || 0

    {:ok,
     %{
       columns: for(c <- cols, do: %{name: c["name"], type: c["type"]}),
       rows: rows,
       sql: t.sql,
       meta:
         Map.merge(res.meta, %{
           query_id: id,
           cached: res.meta[:cached] || false,
           row_limit: limit,
           truncated: length(rows) > limit or before > limit
         })
     }}
    |> truncate()
  end

  # Ket stopped waiting (timeout, disconnect): make sure ClickHouse stops too
  defp shape({:error, %Error{code: :unavailable}} = e, _t, id, _src, opts) do
    if id, do: Task.start(fn -> Async.ch_kill(opts[:admin_conn] || :write, id) end)
    e
  end

  # a query error is the caller's: 400 with ClickHouse's message, its position mapped back to the source
  defp shape({:error, %Error{code: :query_failed, details: d} = e}, t, _id, src, opts) do
    msg = d[:message] || e.message

    where =
      case Regex.run(~r/position (\d+)/, msg) do
        [_, n] ->
          off = String.to_integer(n) - 1 - byte_size(opts[:prefix] || @prefix)
          pos = if off >= 0, do: KetQL.source_offset(t.source_map, off), else: -1
          if pos >= 0 and is_binary(src), do: KetQL.location(src, pos), else: %{}

        nil ->
          %{}
      end

    {:error,
     %{Error.new(:query_failed, msg, Map.merge(%{ch_code: d[:ch_code]}, where)) | status: 400}}
  end

  defp shape(error, _, _, _, _), do: error

  # the statement asked for limit + 1 rows: one more than the limit means there were more
  defp truncate({:ok, %{rows: rows, meta: meta} = r}) do
    limit = meta.row_limit

    {:ok, %{r | rows: Enum.take(rows, limit)}}
  end
end
