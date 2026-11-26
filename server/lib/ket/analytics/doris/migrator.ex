defmodule Ket.Analytics.Doris.Migrator do
  @moduledoc """
  Forward-only Doris migrator over `priv/doris/migrations/NNNN_<name>.sql` (11 §6.1, §6.2): the same versions and
  names as the ClickHouse migrations, bookkeeping in `<database>.schema_migrations` (Unique Key).

  Doris DDL is not transactional, so statements run one by one and each must be idempotent: `CREATE … IF NOT
  EXISTS`, `DROP … IF EXISTS`, and `ALTER TABLE <db>.<t> ADD COLUMN <c> …` (one column per statement), which the
  migrator skips when `information_schema.columns` already has the column. Doris runs an ADD COLUMN as a background
  schema-change job and refuses a second ALTER on the table while it runs, so after each one the migrator polls
  `SHOW ALTER TABLE COLUMN` until the table's latest job is `FINISHED` (`CANCELLED` raises). A version is recorded after all its
  statements ran, so a failure part-way re-runs them. A file holding only `-- ket:noop <reason>` records its
  version without a statement.

  Template variables: `{database}`, `{replication}` (`replication_num`, `KET_DORIS_REPLICATION`). Substitution is a
  single pass; an unknown `{name}` raises.

  After the last version the `ket_funnel` Java UDAF (11 §7.6) is registered when a jar is available (`:udf_url` and
  its `:udf_md5`): created when missing, re-created when the md5 changed (kept in `<database>.ket_udfs`). Without a
  jar nothing is registered and Doris funnels fail with `capability_missing` (dev builds without a JDK). A failed
  registration logs a warning and never fails the migration (the FE fetches the jar from `:udf_url`, which may be
  Ket's own endpoint, not listening yet at boot); the md5 is recorded only on success, so the next run retries.
  """
  require Logger

  alias Ket.Analytics.Dialect.Doris, as: Dialect

  @ident ~r/^[A-Za-z_][A-Za-z0-9_]*$/
  @add_column ~r/\AALTER\s+TABLE\s+(\w+)\.(\w+)\s+ADD\s+COLUMN\s+(?:IF\s+NOT\s+EXISTS\s+)?`?(\w+)`?/i
  @alter_polls 3600
  # (ts_ms, step/exclusion mask, window_ms, mode, per-level exclusion masks): native/doris-udf KetFunnel.add
  @udf_sig "BIGINT, BIGINT, BIGINT, TINYINT, STRING"

  @doc """
  Applies pending migrations through `conn` (a MyXQL connection, no database selected) and returns the applied
  versions. Options: `:database` (required), `:replication` (default 1), `:path` (default `priv/doris/migrations`),
  `:udf_url`, `:udf_md5`, `:alter_poll_ms` (default 1000, the wait between schema-change job polls).
  """
  @spec run(DBConnection.conn(), keyword) :: [pos_integer]
  def run(conn, opts) do
    db = Keyword.fetch!(opts, :database)
    unless Regex.match?(@ident, db), do: raise(ArgumentError, "bad identifier #{inspect(db)}")
    replication = Keyword.get(opts, :replication, 1)

    unless is_integer(replication) and replication > 0,
      do: raise(ArgumentError, "bad replication")

    vars = %{
      "database" => db,
      "replication" => Integer.to_string(replication),
      poll: Keyword.get(opts, :alter_poll_ms, 1000)
    }

    exec(conn, "CREATE DATABASE IF NOT EXISTS {database}", vars)
    exec(conn, bookkeeping_ddl(), vars)

    applied =
      for {version, name, file} <- pending_migrations(conn, db, path(opts)) do
        for sql <- file_statements(file), do: exec(conn, sql, vars)

        query!(
          conn,
          "INSERT INTO #{db}.schema_migrations (version, name) VALUES (#{version}, #{lit(name)})"
        )

        version
      end

    register_udf(conn, vars, opts[:udf_url], opts[:udf_md5])
    applied
  end

  @doc "Versions not yet applied; raises when the database or bookkeeping table does not exist."
  @spec pending(DBConnection.conn(), keyword) :: [pos_integer]
  def pending(conn, opts) do
    for {v, _, _} <- pending_migrations(conn, Keyword.fetch!(opts, :database), path(opts)), do: v
  end

  @doc "The statements of one migration file (comments and `ket:noop` files give none)."
  @spec file_statements(Path.t()) :: [String.t()]
  # sobelow_skip ["Traversal.FileModule"]
  def file_statements(file), do: file |> File.read!() |> statements()

  @doc "Expands the template variables."
  @spec render(String.t(), map) :: String.t()
  def render(sql, vars) do
    Regex.replace(~r/\{(\w+)\}/, sql, fn _, k ->
      Map.get_lazy(vars, k, fn -> raise ArgumentError, "unknown migration variable {#{k}}" end)
    end)
  end

  @doc "Every migration file: `{version, name, path}`, in version order."
  @spec migrations(Path.t()) :: [{pos_integer, String.t(), Path.t()}]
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

  @doc "Splits a file on `;` at a line end and drops comment-only chunks."
  @spec statements(String.t()) :: [String.t()]
  # shortcut: a literal holding `;` + newline breaks the split; upgrade if a migration needs one
  def statements(sql) do
    sql
    |> String.split(~r/;[ \t]*(?:\r?\n|$)/)
    |> Enum.map(&strip_comments/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp strip_comments(chunk) do
    chunk
    |> String.split(~r/\r?\n/)
    |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "--"))
    |> Enum.join("\n")
    |> String.trim()
  end

  defp path(opts), do: opts[:path] || Application.app_dir(:ket, "priv/doris/migrations")

  defp pending_migrations(conn, db, path) do
    applied = conn |> query!("SELECT version FROM #{db}.schema_migrations") |> List.flatten()
    for {version, _, _} = m <- migrations(path), version not in applied, do: m
  end

  defp bookkeeping_ddl do
    """
    CREATE TABLE IF NOT EXISTS {database}.schema_migrations
    (version INT NOT NULL, name VARCHAR(255), applied_at DATETIME DEFAULT CURRENT_TIMESTAMP)
    UNIQUE KEY (version)
    DISTRIBUTED BY HASH(version) BUCKETS 1
    PROPERTIES ("replication_num" = "{replication}", "enable_unique_key_merge_on_write" = "true")
    """
  end

  defp exec(conn, sql, vars) do
    sql = render(sql, vars)

    case Regex.run(@add_column, sql) do
      [_, db, table, column] ->
        unless column?(conn, db, table, column) do
          query!(conn, sql)
          await_alter(conn, db, table, vars.poll, @alter_polls)
        end

      nil ->
        query!(conn, sql)
    end
  end

  defp await_alter(_conn, db, table, _poll, 0),
    do: raise(RuntimeError, "Doris schema change of #{db}.#{table} did not finish")

  defp await_alter(conn, db, table, poll, n) do
    sql =
      "SHOW ALTER TABLE COLUMN FROM #{db} WHERE TableName = #{lit(table)} " <>
        "ORDER BY CreateTime DESC LIMIT 1"

    %MyXQL.Result{columns: cols, rows: rows} = raw!(conn, sql)

    case rows do
      [row | _] ->
        case cols |> Enum.zip(row) |> Map.new() |> Map.get("State") do
          "FINISHED" ->
            :ok

          "CANCELLED" ->
            raise RuntimeError, "Doris schema change of #{db}.#{table} was cancelled"

          _ ->
            Process.sleep(poll)
            await_alter(conn, db, table, poll, n - 1)
        end

      _ ->
        :ok
    end
  end

  defp column?(conn, db, table, column) do
    sql =
      "SELECT count(*) FROM information_schema.columns WHERE table_schema = #{lit(db)} " <>
        "AND table_name = #{lit(table)} AND column_name = #{lit(column)}"

    match?([[n]] when n > 0, query!(conn, sql))
  end

  # -- ket_funnel (11 §7.6)

  defp register_udf(_conn, _db, url, md5) when url in [nil, ""] or md5 in [nil, ""], do: :ok

  defp register_udf(conn, vars, url, md5) do
    create_udf(conn, vars, url, md5)
  rescue
    e in RuntimeError ->
      Logger.warning(
        "doris migrator: ket_funnel not registered, retried on the next run: " <>
          Exception.message(e)
      )

      :ok
  end

  defp create_udf(conn, %{"database" => db} = vars, url, md5) do
    exec(conn, udf_ddl(), vars)

    current = query!(conn, "SELECT md5 FROM #{db}.ket_udfs WHERE name = 'ket_funnel'")

    if current != [[md5]] do
      Logger.info("doris migrator: registering ket_funnel (md5 #{md5})")
      query!(conn, "DROP GLOBAL FUNCTION IF EXISTS ket_funnel(#{@udf_sig})")

      query!(conn, """
      CREATE GLOBAL AGGREGATE FUNCTION ket_funnel(#{@udf_sig}) RETURNS ARRAY<BIGINT>
      PROPERTIES ("file" = #{dq(url)}, "symbol" = "ket.udf.KetFunnel", "type" = "JAVA_UDF",
                  "md5" = #{dq(md5)}, "always_nullable" = "true")
      """)

      query!(conn, "INSERT INTO #{db}.ket_udfs (name, md5) VALUES ('ket_funnel', #{lit(md5)})")
    end

    :ok
  end

  defp udf_ddl do
    """
    CREATE TABLE IF NOT EXISTS {database}.ket_udfs (name VARCHAR(64) NOT NULL, md5 VARCHAR(64))
    UNIQUE KEY (name) DISTRIBUTED BY HASH(name) BUCKETS 1
    PROPERTIES ("replication_num" = "{replication}", "enable_unique_key_merge_on_write" = "true")
    """
  end

  # a property value: the URL is operator config, the md5 hex; quotes and backslashes are escaped anyway
  defp dq(v),
    do: ~s(") <> (v |> String.replace("\\", "\\\\") |> String.replace(~s("), ~s(\\"))) <> ~s(")

  defp lit(v), do: Dialect.lit(v)

  defp query!(conn, sql) do
    %MyXQL.Result{rows: rows} = raw!(conn, sql)
    rows || []
  end

  defp raw!(conn, sql) do
    MyXQL.query!(conn, sql, [], query_type: :text, timeout: 600_000)
  rescue
    e in [MyXQL.Error, DBConnection.ConnectionError] ->
      reraise RuntimeError,
              [message: "Doris migration statement failed: " <> Exception.message(e)],
              __STACKTRACE__
  end
end
