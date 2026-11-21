defmodule Ket.CH.Migrator do
  @moduledoc """
  Forward-only ClickHouse migrator over `priv/ch/migrations/NNNN_<name>.sql` (01 §6.4).

  Applied versions are tracked in `<database>.schema_migrations`. Migrations are templates; variables:

    * `{database}`   - target database
    * `{cluster}`    - cluster name (cluster mode only)
    * `{on_cluster}` - `ON CLUSTER <cluster>` in cluster mode, empty on a single node
    * `{engine}`     - `Replicated` in cluster mode, empty on a single node; write `ENGINE = {engine}MergeTree`
    * `{dict_user}`, `{dict_password}` - credentials the local `CLICKHOUSE` dictionary source connects with
      (SQL-escaped; options `:dict_user` default `default`, `:dict_password` default empty)

  A statement containing the line `-- ket:cluster_only` is skipped on a single node (for example `Distributed` tables).

  A file holds several statements separated by `;` at a line end. A version is recorded only after all
  its statements ran, so a failure part-way re-runs the earlier statements: every statement must be
  idempotent (`IF NOT EXISTS`, `IF EXISTS`, ...). No concurrency guard here: `Ket.Boot` serializes
  runs with a cluster-wide lock.
  """

  @ident ~r/^[A-Za-z_][A-Za-z0-9_]*$/

  @doc """
  Applies pending migrations through `conn` (a `Ch` pool) and returns the applied versions.
  Options: `:database` (required), `:cluster` (nil = single node), `:path` (default `priv/ch/migrations`),
  `:dict_user`, `:dict_password`.
  """
  @spec run(GenServer.server(), keyword) :: [pos_integer]
  # Reads migration files from the compiled-in priv dir at migrate time; no request input reaches `path`.
  # sobelow_skip ["Traversal.FileModule"]
  def run(conn, opts) do
    db = Keyword.fetch!(opts, :database)
    cluster = opts[:cluster]
    path = opts[:path] || Application.app_dir(:ket, "priv/ch/migrations")

    for ident <- [db, cluster],
        ident != nil,
        not Regex.match?(@ident, ident),
        do: raise(ArgumentError, "bad identifier #{inspect(ident)}")

    vars =
      Map.merge(vars(db, cluster), %{
        "dict_user" => lit(opts[:dict_user] || "default"),
        "dict_password" => lit(opts[:dict_password] || "")
      })

    exec(conn, "CREATE DATABASE IF NOT EXISTS {database} {on_cluster}", vars)
    exec(conn, bookkeeping_ddl(), vars)

    for {version, name, file} <- pending_migrations(conn, db, path) do
      file
      |> File.read!()
      |> statements()
      |> Enum.reject(&(cluster == nil and String.contains?(&1, "-- ket:cluster_only")))
      |> Enum.each(&exec(conn, &1, vars))

      Ch.query!(
        conn,
        "INSERT INTO #{db}.schema_migrations (version, name) SELECT {v:UInt32}, {n:String}",
        %{"v" => version, "n" => name}
      )

      version
    end
  end

  @doc "Versions not yet applied; raises when the database or bookkeeping table does not exist."
  @spec pending(GenServer.server(), keyword) :: [pos_integer]
  def pending(conn, opts) do
    path = opts[:path] || Application.app_dir(:ket, "priv/ch/migrations")

    for {version, _, _} <- pending_migrations(conn, Keyword.fetch!(opts, :database), path),
        do: version
  end

  defp pending_migrations(conn, db, path) do
    applied =
      conn
      |> Ch.query!("SELECT version FROM #{db}.schema_migrations")
      |> Map.fetch!(:rows)
      |> List.flatten()

    for {version, _, _} = m <- migrations(path), version not in applied, do: m
  end

  @doc "Expands the template variables."
  @spec render(String.t(), map) :: String.t()
  def render(sql, vars),
    do: Enum.reduce(vars, sql, fn {k, v}, acc -> String.replace(acc, "{#{k}}", v) end)

  @doc false
  def vars(db, nil), do: %{"database" => db, "cluster" => "", "on_cluster" => "", "engine" => ""}

  def vars(db, cluster),
    do: %{
      "database" => db,
      "cluster" => cluster,
      "on_cluster" => "ON CLUSTER #{cluster}",
      "engine" => "Replicated"
    }

  defp lit(v), do: v |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")

  defp bookkeeping_ddl do
    """
    CREATE TABLE IF NOT EXISTS {database}.schema_migrations {on_cluster}
    (version UInt32, name String, applied_at DateTime DEFAULT now())
    ENGINE = {engine}MergeTree ORDER BY version
    """
  end

  defp exec(conn, sql, vars), do: Ch.query!(conn, render(sql, vars))

  defp migrations(path) do
    path
    |> Path.join("*.sql")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.map(fn file ->
      [version, name] = file |> Path.basename(".sql") |> String.split("_", parts: 2)
      {String.to_integer(version), name, file}
    end)
  end

  # shortcut: splits on `;` at a line end, so a literal with that sequence breaks; upgrade if a migration needs one.
  defp statements(sql) do
    sql
    |> String.split(~r/;[ \t]*(?:\n|$)/)
    |> Enum.reject(&(&1 |> String.replace(~r/--.*$/m, "") |> String.trim() == ""))
  end
end
