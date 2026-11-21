defmodule Ket.Insights.SQL do
  @moduledoc """
  The SQL editor (02 §10.7): a KetQL or raw ClickHouse query, translated by `Ket.Query.KetQL` and run through
  `Ket.Query.Executor` as the environment's own ClickHouse user (`Ket.Query.SQL.Users`) against its view database.

  The environment boundary is ClickHouse's: that user can read only its own views, whose definer is row-policy
  filtered to the environment. Here: the statement-shape checks, the forced outer `LIMIT #{10_000}` (full results go
  through exports), the 02 §10.5 limits and concurrency slots, a unique ClickHouse query id (killed if Ket stops
  waiting), JSON results with column types, and ClickHouse errors mapped back to source positions.

  Result: `%{columns: [%{name, type}], rows: [[value]], sql, meta: %{query_id, query_ms, rows_read, bytes_read,
  row_limit, truncated}}`. Values are ClickHouse's JSON encoding (`JSONCompact`).
  """
  alias Ket.Error
  alias Ket.Insights
  alias Ket.Query.{Compiled, Ctx, Executor, KetQL, Limits}
  alias Ket.Query.SQL.Users

  @row_limit 10_000
  @prefix "SELECT * FROM (\n"

  @doc """
  Translates without running. `input`: `query`, `dialect`, `params`, `variables`. `opts`: `:env_id` (`env_…` or UUID),
  `:database` (base), `:secret`, `:admin_conn`, plus the `Ket.Query.KetQL` resolution options.
  """
  @spec translate(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def translate(input, opts) do
    with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
         {:ok, creds} <- creds(ctx, opts),
         {:ok, t} <- KetQL.translate(input[:query], ketql_opts(input, creds, opts)) do
      {:ok, %{sql: t.sql, params: t.params, referenced_views: t.referenced_views}}
    end
  end

  @doc "Runs one query. Same as `translate/2`, plus `:conn` (the read pool, default `Ket.CH.Read`) and `:request_id`."
  @spec run(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def run(input, opts) do
    with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
         {:ok, creds} <- creds(ctx, opts),
         {:ok, t} <- KetQL.translate(input[:query], ketql_opts(input, creds, opts)) do
      id =
        "#{opts[:request_id] || "sql"}-#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}"

      comment =
        Jason.encode!(%{env_id: ctx.env_id, op: "sql.query", request_id: opts[:request_id]})

      compiled = %Compiled{
        kind: :sql,
        sql: @prefix <> t.sql <> "\n) LIMIT #{@row_limit + 1}",
        params: t.params,
        # wait_end_of_query: an error mid-stream comes back as an error, not a cut-off body
        settings:
          Limits.settings(ctx.limits, comment) ++
            [wait_end_of_query: 1, http_write_exception_in_output_format: 0]
      }

      exec = [
        conn: opts[:conn] || Ket.CH.Read,
        query_id: id,
        format: "JSONCompact",
        ch_message: true
      ]

      ctx
      |> Insights.with_slot(fn -> Executor.run(compiled, exec ++ creds) end)
      |> shape(t, id, input[:query], opts)
    end
  end

  @doc """
  The statement an ad-hoc export (02 §12.2) streams: the translated query without the editor's row cap (the
  caller sets its own `max_result_rows`), run as the environment's ClickHouse export user `ket_sqlx_<hex>` (the views
  of `run/2`, under the `ket_sql_export` caps). Same input and opts as `translate/2`. Returns `%{sql, params, settings, creds}`.
  """
  @spec export_statement(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def export_statement(input, opts) do
    with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
         {:ok, creds} <- creds(ctx, opts, true),
         {:ok, t} <- KetQL.translate(input[:query], ketql_opts(input, creds, opts)) do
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

  @doc "The env's views and their columns, for editor completion (`sql.schema`)."
  @spec schema(keyword) :: {:ok, map} | {:error, Error.t()}
  def schema(opts) do
    sql =
      "SELECT table, name, type FROM system.columns WHERE database = currentDatabase() ORDER BY table, position"

    compiled = %Compiled{sql: sql, params: %{}, settings: [readonly: 2]}

    with {:ok, ctx} <- Ctx.new(env_id: opts[:env_id]),
         {:ok, creds} <- creds(ctx, opts),
         {:ok, %{rows: rows}} <-
           Executor.run(compiled, [conn: opts[:conn] || Ket.CH.Read] ++ creds) do
      views =
        rows
        |> Enum.chunk_by(&hd/1)
        |> Enum.map(fn [[t | _] | _] = cols ->
          %{name: t, columns: for([_, n, ty] <- cols, do: %{name: n, type: ty})}
        end)

      # shortcut: no property definitions exist yet (events.list_definitions); add them here when they do
      {:ok, %{views: views, properties: []}}
    end
  end

  defp creds(ctx, opts, export? \\ false) do
    Users.ensure(ctx.env_id,
      conn: opts[:admin_conn] || Ket.CH.Write,
      database: opts[:database],
      secret: opts[:secret],
      export: export?
    )
  end

  defp ketql_opts(input, creds, opts) do
    [
      dialect: input[:dialect] || "ketql",
      database: creds[:database],
      params: input[:params] || %{},
      variables: input[:variables] || %{}
    ] ++ Keyword.take(opts, [:prop_types, :group_types, :cohorts])
  end

  defp shape({:ok, res}, t, id, _src, _opts) do
    %{"meta" => cols, "data" => rows} = res.rows |> IO.iodata_to_binary() |> Jason.decode!()
    truncated = length(rows) > @row_limit

    {:ok,
     %{
       columns: for(c <- cols, do: %{name: c["name"], type: c["type"]}),
       rows: Enum.take(rows, @row_limit),
       sql: t.sql,
       meta: Map.merge(res.meta, %{query_id: id, row_limit: @row_limit, truncated: truncated})
     }}
  end

  # Ket stopped waiting (timeout, disconnect): make sure ClickHouse stops too
  defp shape({:error, %Error{code: :unavailable}} = e, _t, id, _src, opts) do
    conn = opts[:admin_conn] || Ket.CH.Write

    Task.start(fn ->
      Ch.query(conn, "KILL QUERY WHERE query_id = {id:String} ASYNC", %{"id" => id})
    end)

    e
  end

  # a query error is the caller's: 400 with ClickHouse's message, its position mapped back to the source
  defp shape({:error, %Error{code: :query_failed, details: d} = e}, t, _id, src, _opts) do
    msg = d[:message] || e.message

    where =
      case Regex.run(~r/position (\d+)/, msg) do
        [_, n] ->
          off = String.to_integer(n) - 1 - byte_size(@prefix)
          if off >= 0, do: KetQL.location(src, KetQL.source_offset(t.source_map, off)), else: %{}

        nil ->
          %{}
      end

    {:error,
     %{Error.new(:query_failed, msg, Map.merge(%{ch_code: d[:ch_code]}, where)) | status: 400}}
  end

  defp shape(error, _, _, _, _), do: error
end
