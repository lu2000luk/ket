defmodule Ket.Analytics.DuckDB.Editor do
  @moduledoc """
  The SQL editor's environment boundary on DuckDB (11 §4.4, `editor_isolation: :parse_tree`). DuckDB has no users,
  grants or row policies, so the boundary is Ket's own:

    * per environment a schema `ket_sql_<hex>` of views over the Ket tables, each filtering `env_id` literally,
      with the names and columns of the ClickHouse views (`priv/duckdb/sql_views/env.sql`);
    * every editor statement is checked on DuckDB's own parse tree (`json_serialize_sql`) before it runs: one
      statement, a SELECT (DuckDB serializes nothing else, so INSERT, COPY, ATTACH, PRAGMA, SET, INSTALL, LOAD,
      EXPORT, CALL and DDL are refused); every table reference is one of the environment's views (bare or
      `ket_sql_<hex>.`) or a CTE of the statement, never another schema, catalog or a file name (a replacement
      scan); table functions only `range`, `generate_series`, `unnest`; no function that reads tables, files,
      settings or the process environment (`ket_canon`, `query`, `json_execute_serialized_sql`, `read_*`,
      `duckdb_*`, `getenv`, ...).

  The statement then runs on a read connection whose search path is the env schema, then the Ket schema (the
  ClickHouse function shim, for KetQL). Members are trusted (R-1): the check keeps a query inside its environment
  and stops mistakes; DuckDB cannot express a sandbox against a hostile database user, and none exists here.
  """

  alias Ket.Analytics.DuckDB.Conn
  alias Ket.Analytics.Result
  alias Ket.Analytics.Scope
  alias Ket.Error

  @path Path.expand("../../../../priv/duckdb/sql_views/env.sql", __DIR__)
  @external_resource @path
  @env_sql File.read!(@path)
  @version :crypto.hash(:sha256, @env_sql) |> Base.encode16(case: :lower) |> binary_part(0, 16)
  @views ~r/CREATE OR REPLACE VIEW ket_sql_\{env_hex\}\.(\w+)/
         |> Regex.scan(@env_sql, capture: :all_but_first)
         |> List.flatten()

  @table_functions ~w(range generate_series unnest)
  # functions that read tables, files, settings or the process (`ket_canon` reads every env's merges)
  @denied ~w(ket_canon query query_table json_execute_serialized_sql getenv current_setting getvariable
             sql_auto_complete glob nextval currval checkpoint force_checkpoint)
  @denied_prefixes ~w(read_ duckdb_ pragma_ parquet_ sniff_ iceberg_ delta_ json_execute)
  # an environment's views, or the ones a share gives of it (`Ket.Analytics.DuckDB.Scope`)
  @schema_re ~r/\Aket_(?:sql|shr)_[0-9a-f]{32}\z/

  @doc "The view names (the ClickHouse editor's)."
  @spec views() :: [String.t()]
  def views, do: @views

  @doc "The template version (its hash)."
  def version, do: @version

  @doc "The env schema of an environment UUID."
  @spec schema(String.t()) :: String.t()
  def schema(env), do: "ket_sql_" <> String.replace(String.downcase(env), "-", "")

  @doc "True for an env schema name (a `database:` the editor passes)."
  @spec schema?(term) :: boolean
  def schema?(name), do: is_binary(name) and Regex.match?(@schema_re, name)

  @doc "The DDL creating (or replacing) the env's schema and views, as statements."
  @spec ddl(String.t(), String.t()) :: [String.t()]
  def ddl(env, database) do
    vars = %{
      "database" => database,
      "env_id" => String.downcase(env),
      "env_hex" => String.replace(String.downcase(env), "-", ""),
      "version" => @version
    }

    @env_sql
    |> String.split(~r/;[ \t]*\r?\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 |> String.replace(~r/--.*$/m, "") |> String.trim() == ""))
    |> Enum.map(fn sql ->
      Regex.replace(~r/\{(\w+)\}/, sql, fn whole, k -> Map.get(vars, k, whole) end)
    end)
  end

  @doc """
  Checks one statement for the env schema `schema` on `conn` (any DuckDB connection: `json_serialize_sql` only
  parses). `:ok`, `{:error, %Ket.Error{code: :invalid_input}}` for a refused statement, or `{:error,
  %Ket.Analytics.Error{}}` for one DuckDB cannot parse (its message, like any query error).
  """
  @spec check(reference, String.t(), String.t()) :: :ok | {:error, term}
  def check(conn, sql, schema) do
    case Conn.query(conn, "SELECT CAST(json_serialize_sql($1) AS VARCHAR)", [sql], :read) do
      {:ok, %Result{rows: [[json]]}} ->
        json |> Jason.decode!() |> tree(schema, views_of(conn, schema))

      {:error, _} = e ->
        e
    end
  end

  # a share has only some of the views, and never the merged ids alone
  defp views_of(conn, "ket_shr_" <> _ = schema) do
    sql = "SELECT view_name FROM duckdb_views() WHERE schema_name = $1"
    {:ok, %Result{rows: rows}} = Conn.query(conn, sql, [schema], :read)
    List.flatten(rows) -- Scope.overrides()
  end

  defp views_of(_conn, _schema), do: @views

  defp tree(%{"error" => true, "error_message" => msg}, _schema, _views) do
    if msg =~ "Only SELECT",
      do: refuse("only a single SELECT (or WITH … SELECT) query is allowed"),
      else: {:error, %Ket.Analytics.Error{kind: :failed, message: msg}}
  end

  defp tree(%{"statements" => [stmt]}, schema, views) do
    ctes = stmt |> collect_ctes([]) |> MapSet.new()
    walk(stmt, %{schema: schema, ctes: ctes, views: views})
  end

  defp tree(%{"statements" => _}, _schema, _views), do: refuse("only one statement is allowed")

  defp collect_ctes(%{"cte_map" => %{"map" => entries}} = node, acc) do
    names = for %{"key" => k} <- entries, do: String.downcase(k)
    node |> Map.delete("cte_map") |> collect_ctes(names ++ acc ++ collect_ctes(entries, []))
  end

  defp collect_ctes(%{} = node, acc), do: Enum.reduce(Map.values(node), acc, &collect_ctes/2)
  defp collect_ctes(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect_ctes/2)
  defp collect_ctes(_, acc), do: acc

  defp walk(%{"type" => "BASE_TABLE"} = t, st) do
    with :ok <- table(t, st), do: walk_children(t, st)
  end

  # DESCRIBE / SHOW of a table
  defp walk(%{"type" => "SHOW_REF"}, _st), do: refuse("only the environment's views can be read")

  defp walk(%{"type" => "TABLE_FUNCTION", "function" => f} = t, st) do
    name = String.downcase(f["function_name"] || "")

    if name in @table_functions and (f["schema"] || "") == "" and (f["catalog"] || "") == "",
      do: walk_children(t, st),
      else: refuse("table functions are not allowed (#{name})")
  end

  defp walk(%{"class" => "FUNCTION", "function_name" => f} = node, st) do
    name = String.downcase(f)

    cond do
      name in @denied or String.starts_with?(name, @denied_prefixes) ->
        refuse("function #{f} is not allowed in the SQL editor")

      (node["schema"] || "") not in ["", "ket", "main"] or (node["catalog"] || "") != "" ->
        refuse("function #{f} is not allowed in the SQL editor")

      true ->
        walk_children(node, st)
    end
  end

  defp walk(node, st) when is_map(node) or is_list(node), do: walk_children(node, st)
  defp walk(_leaf, _st), do: :ok

  defp walk_children(node, st) when is_map(node), do: walk_children(Map.values(node), st)

  defp walk_children(list, st) when is_list(list),
    do: Enum.reduce_while(list, :ok, fn x, :ok -> halt(walk(x, st)) end)

  defp halt(:ok), do: {:cont, :ok}
  defp halt(error), do: {:halt, error}

  defp table(t, st) do
    if (t["catalog_name"] || "") == "" and
         readable?(lower(t["schema_name"]), lower(t["table_name"]), st),
       do: :ok,
       else: refuse(t)
  end

  defp lower(nil), do: ""
  defp lower(s), do: String.downcase(s)

  defp readable?("", name, st), do: name in st.views or MapSet.member?(st.ctes, name)
  defp readable?(schema, name, %{schema: schema} = st), do: name in st.views
  defp readable?(_, _, _), do: false

  # the refused name is not echoed: it may name another environment's schema
  defp refuse(%{} = _table), do: refuse("only the environment's views can be read")

  defp refuse(msg) when is_binary(msg), do: {:error, Error.new(:invalid_input, msg)}
end
