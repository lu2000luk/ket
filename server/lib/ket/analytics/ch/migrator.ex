defmodule Ket.Analytics.CH.Migrator do
  @moduledoc """
  Forward-only ClickHouse migrator over `priv/ch/migrations/NNNN_<name>.sql` (01 §6.4).

  Applied versions are tracked in `<database>.schema_migrations`. Migrations are templates; variables:

    * `{database}`   - target database
    * `{cluster}`    - cluster name (cluster mode only)
    * `{on_cluster}` - `ON CLUSTER <cluster>` in cluster mode, empty on a single node
    * `{engine}`     - `Replicated` in cluster mode, empty on a single node; write `ENGINE = {engine}MergeTree`
    * `{canon_fn}`  - name of the server-global canonical-id function (option `:canon_fn`, default `ket_canon`);
      functions are server-global, so run one Ket install per ClickHouse server or give each database its own name
    * `{dict_user}`, `{dict_password}` - credentials the local `CLICKHOUSE` dictionary source connects with
      (SQL-escaped; options `:dict_user` default `default`, `:dict_password` default empty)

  Substitution is a single pass; an unknown `{name}` raises. A statement containing the line `-- ket:cluster_only` is skipped on a single node (for example `Distributed` tables).

  A file holds several statements separated by `;` at a line end. A version is recorded only after all
  its statements ran, so a failure part-way re-runs the earlier statements: every statement must be
  idempotent (`IF NOT EXISTS`, `IF EXISTS`, ...). No concurrency guard here: `Ket.Boot` serializes
  runs with a cluster-wide lock.
  """

  @ident ~r/^[A-Za-z_][A-Za-z0-9_]*$/
  @cluster_only ~r/^--\s*ket:cluster_only\s*$/m

  @doc """
  Applies pending migrations through `conn` (a `Ch` pool) and returns the applied versions.
  Options: `:database` (required), `:cluster` (nil = single node), `:path` (default `priv/ch/migrations`),
  `:dict_user`, `:dict_password`, `:canon_fn`. A failing statement raises with `:dict_password` redacted.
  The password is baked into the dictionary DDL: to rotate it, drop the dictionary, delete migration 1 from
  `schema_migrations` and run again.
  """
  @spec run(GenServer.server(), keyword) :: [pos_integer]
  # Reads migration files from the compiled-in priv dir at migrate time; no request input reaches `path`.
  # sobelow_skip ["Traversal.FileModule"]
  def run(conn, opts) do
    db = Keyword.fetch!(opts, :database)
    cluster = opts[:cluster]
    path = opts[:path] || Application.app_dir(:ket, "priv/ch/migrations")

    canon_fn = opts[:canon_fn] || "ket_canon"

    for ident <- [db, cluster, canon_fn],
        ident != nil,
        not Regex.match?(@ident, ident),
        do: raise(ArgumentError, "bad identifier #{inspect(ident)}")

    vars =
      Map.merge(vars(db, cluster), %{
        "canon_fn" => canon_fn,
        "dict_user" => lit(opts[:dict_user] || "default"),
        "dict_password" => lit(opts[:dict_password] || "")
      })

    secrets = Enum.reject([opts[:dict_password], vars["dict_password"]], &(&1 in [nil, ""]))

    exec(conn, "CREATE DATABASE IF NOT EXISTS {database} {on_cluster}", vars, secrets)
    exec(conn, bookkeeping_ddl(), vars, secrets)

    applied =
      for {version, name, file} <- pending_migrations(conn, db, path) do
        file
        |> File.read!()
        |> statements()
        |> Enum.reject(&(cluster == nil and Regex.match?(@cluster_only, &1)))
        |> Enum.each(&exec(conn, &1, vars, secrets))

        Ch.query!(
          conn,
          "INSERT INTO #{db}.schema_migrations (version, name) SELECT {v:UInt32}, {n:String}",
          %{"v" => version, "n" => name}
        )

        version
      end

    ensure_canon_fn(conn, path, canon_fn, vars, secrets)
    applied
  end

  # A `:canon_fn` renamed after migration 1 ran (KET_CH_CANON_FN set on an existing install): create the function
  # from its migration statement. An existing function is left alone, so a boot never re-points another install's.
  # sobelow_skip ["Traversal.FileModule"]
  defp ensure_canon_fn(conn, path, canon_fn, vars, secrets) do
    %{rows: [[n]]} =
      Ch.query!(conn, "SELECT count() FROM system.functions WHERE name = {n:String}", %{
        "n" => canon_fn
      })

    if n == 0 do
      for {_, _, file} <- migrations(path),
          sql <- statements(File.read!(file)),
          sql =~ "FUNCTION {canon_fn}",
          do: exec(conn, sql, vars, secrets)
    end
  end

  @doc "Versions not yet applied; raises when the database or bookkeeping table does not exist."
  @spec pending(GenServer.server(), keyword) :: [pos_integer]
  def pending(conn, opts) do
    path = opts[:path] || Application.app_dir(:ket, "priv/ch/migrations")

    for {version, _, _} <- pending_migrations(conn, Keyword.fetch!(opts, :database), path),
        do: version
  end

  @doc "Every migration version shipped in `path` (default `priv/ch/migrations`), ascending."
  @spec versions(Path.t() | nil) :: [pos_integer]
  def versions(path \\ nil) do
    for {version, _, _} <- migrations(path || Application.app_dir(:ket, "priv/ch/migrations")),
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
  def render(sql, vars) do
    Regex.replace(~r/\{(\w+)\}/, sql, fn _, k ->
      Map.get_lazy(vars, k, fn -> raise ArgumentError, "unknown migration variable {#{k}}" end)
    end)
  end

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

  defp exec(conn, sql, vars, secrets) do
    Ch.query!(conn, render(sql, vars))
  rescue
    e in [Ch.Error, Mint.TransportError] ->
      msg = Enum.reduce(secrets, Exception.message(e), &String.replace(&2, &1, "[REDACTED]"))

      reraise RuntimeError,
              [message: "ClickHouse migration statement failed: " <> msg],
              __STACKTRACE__
  end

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
