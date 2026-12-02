defmodule Ket.Analytics.DuckDB.Migrator do
  @moduledoc """
  Forward-only DuckDB migrator over `priv/duckdb/migrations/NNNN_<name>.sql` (11 §6.2): the same versions and
  names as `priv/ch/migrations`; a version with nothing to do on DuckDB is a file of `-- ket:noop <reason>`.

  One transaction per version (DuckDB DDL is transactional): its statements and its `schema_migrations` row
  commit together, so a failure leaves the version pending and nothing half-applied. Template variable:
  `{database}` (the Ket schema). Statements are separated by `;` at a line end.

  After the versions, `priv/duckdb/compat.sql` (the ClickHouse function shim the query compilers rely on) is
  re-applied on every run.
  """

  alias Ket.Analytics.DuckDB.Conn

  @ident ~r/^[A-Za-z_][A-Za-z0-9_]*$/

  @doc """
  Applies pending migrations through `conn` (a duckdbex connection) and returns the applied versions. Options:
  `:database` (the schema, required), `:path` (default `priv/duckdb/migrations`).
  """
  @spec run(reference, keyword) :: [pos_integer]
  # reads migration files from the compiled-in priv dir; no request input reaches `path`
  # sobelow_skip ["Traversal.FileModule"]
  def run(conn, opts) do
    db = Keyword.fetch!(opts, :database)
    if not Regex.match?(@ident, db), do: raise(ArgumentError, "bad identifier #{inspect(db)}")

    Conn.exec!(conn, "CREATE SCHEMA IF NOT EXISTS #{db}")

    Conn.exec!(conn, """
    CREATE TABLE IF NOT EXISTS #{db}.schema_migrations
    (version UINTEGER PRIMARY KEY, name VARCHAR, applied_at TIMESTAMP DEFAULT current_timestamp)
    """)

    applied =
      for {version, name, file} <- pending_migrations(conn, db, path(opts)),
          do: apply!(conn, db, version, name, file)

    compat!(conn, db, opts)
    applied
  end

  # the ClickHouse function shim (`priv/duckdb/compat.sql`): replaced on every run, so a release's macros win
  # sobelow_skip ["Traversal.FileModule"]
  defp compat!(conn, db, opts) do
    file = opts[:compat] || Application.app_dir(:ket, "priv/duckdb/compat.sql")

    # the macros call each other unqualified; a handle outside the owner (boot, `ket migrate`) has no search_path yet
    Conn.exec!(conn, "SET search_path = '#{db}'")
    Conn.exec!(conn, "BEGIN TRANSACTION")

    try do
      for sql <- file |> File.read!() |> statements(), do: Conn.exec!(conn, render(sql, db))
      Conn.exec!(conn, "COMMIT")
    rescue
      e ->
        Duckdbex.query(conn, "ROLLBACK")
        reraise e, __STACKTRACE__
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp apply!(conn, db, version, name, file) do
    Conn.exec!(conn, "BEGIN TRANSACTION")

    try do
      for sql <- file |> File.read!() |> statements(), do: Conn.exec!(conn, render(sql, db))

      Conn.exec!(conn, "INSERT INTO #{db}.schema_migrations (version, name) VALUES ($1, $2)", [
        version,
        name
      ])

      Conn.exec!(conn, "COMMIT")
    rescue
      e ->
        Duckdbex.query(conn, "ROLLBACK")

        reraise RuntimeError,
                [
                  message: "DuckDB migration #{version}_#{name} failed: " <> Exception.message(e)
                ],
                __STACKTRACE__
    end

    version
  end

  @doc "Versions not yet applied (every version when the schema or bookkeeping table is missing)."
  @spec pending(reference, keyword) :: [pos_integer]
  def pending(conn, opts) do
    for {v, _, _} <- pending_migrations(conn, Keyword.fetch!(opts, :database), path(opts)), do: v
  end

  defp pending_migrations(conn, db, path) do
    applied =
      case Duckdbex.query(conn, "SELECT version FROM #{db}.schema_migrations") do
        {:ok, r} -> r |> Duckdbex.fetch_all() |> List.flatten()
        {:error, _} -> []
      end

    for {version, _, _} = m <- migrations(path), version not in applied, do: m
  end

  defp path(opts), do: opts[:path] || path()

  @doc "The directory of the shipped migration files."
  @spec path() :: String.t()
  def path, do: Application.app_dir(:ket, "priv/duckdb/migrations")

  @doc "The `{version, name, file}` of every migration file, in order."
  @spec migrations(String.t()) :: [{pos_integer, String.t(), String.t()}]
  def migrations(path) do
    path
    |> Path.join("*.sql")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.map(fn file ->
      [version, name] = file |> Path.basename(".sql") |> String.split("_", parts: 2)
      {String.to_integer(version), name, file}
    end)
  end

  @doc "Expands `{database}`; any other `{name}` raises."
  @spec render(String.t(), String.t()) :: String.t()
  def render(sql, db) do
    Regex.replace(~r/\{(\w+)\}/, sql, fn
      _, "database" -> db
      _, k -> raise ArgumentError, "unknown migration variable {#{k}}"
    end)
  end

  # shortcut: splits on `;` at a line end, so a literal with that sequence breaks; upgrade if a migration needs one.
  @doc false
  def statements(sql) do
    sql
    |> String.split(~r/;[ \t]*(?:\r?\n|$)/)
    |> Enum.reject(&(&1 |> String.replace(~r/--.*$/m, "") |> String.trim() == ""))
  end
end
