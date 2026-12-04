defmodule Ket.Migrate.AppDB.Conn do
  @moduledoc """
  One side of an app DB `ket migrate`: an anonymous (dynamic) `Ket.Repo.PG` / `Ket.Repo.Lite` started from a URL
  next to the other side's (both may be the same repo module), plus schema introspection. Every call sets the
  side's dynamic repo first, so the two sides never mix.
  """
  # the app DB reader is its own boundary: backups use it without the `ket migrate` engine (and its CLI deps)
  use Boundary, top_level?: true, deps: [Ket.Boot, Ket.Repo, Ket.Migrate.AppDB.Values]

  alias Ket.Migrate.AppDB.Values

  defstruct [:kind, :url, :repo, :pid, :dialect, :version]

  @type t :: %__MODULE__{}

  # tables `ket migrate` never copies: bookkeeping, per-node state, Oban leadership, its own checkpoints
  @skip ~w(schema_migrations ket_boot_locks ket_node_heartbeats ket_migrate_runs oban_peers)

  @doc "Starts the repo for `url` (a Postgres target database is created when missing). Errors never echo the URL."
  @spec open(String.t(), String.t(), keyword) :: {:ok, t} | {:error, String.t()}
  # the path is the operator's own --from-url/--to-url
  # sobelow_skip ["Traversal.FileModule"]
  def open(kind, url, opts \\ []) do
    {repo, repo_opts} = Ket.Repo.config(url)
    if opts[:create] && repo == Ket.Repo.PG, do: repo.__adapter__().storage_up(repo_opts)
    Process.flag(:trap_exit, true)

    # libSQL creates a missing file: a mistyped source path would open as an empty database
    if kind == "sqlite" and !opts[:create] and not File.exists?(repo_opts[:database]),
      do: {:error, "no SQLite file at #{repo_opts[:database]}"},
      else: start(kind, url, repo, repo_opts)
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  defp start(kind, url, repo, repo_opts) do
    case repo.start_link(Keyword.merge(repo_opts, name: nil, pool_size: 2, log: false)) do
      {:ok, pid} ->
        conn = %__MODULE__{
          kind: kind,
          url: url,
          repo: repo,
          pid: pid,
          dialect: Ket.Repo.dialect(repo)
        }

        ping(conn)

      {:error, reason} ->
        {:error, "cannot open the #{kind} app DB: #{describe(reason)}"}
    end
  end

  @doc """
  What the side physically is, so two spellings of one database compare equal: a SQLite file's device and inode,
  a Postgres cluster's system identifier plus database name, a remote libSQL host and path.
  """
  @spec identity(t) :: term
  def identity(%{dialect: :postgres} = conn) do
    sql =
      "SELECT current_database(), (SELECT system_identifier::text FROM pg_control_system())"

    case query(conn, sql) do
      {:ok, %{rows: [row]}} ->
        {:postgres, row}

      # pg_control_system() may be revoked: fall back to what the server says it listens on
      {:error, _} ->
        addr = "SELECT current_database(), inet_server_addr()::text, inet_server_port()"
        {:postgres, query!(conn, addr).rows}
    end
  end

  def identity(conn) do
    {_repo, opts} = Ket.Repo.config(conn.url)

    case opts[:database] do
      nil -> {:remote, opts[:uri]}
      path -> file_identity(path)
    end
  end

  # the path is the operator's own --from-url/--to-url
  # sobelow_skip ["Traversal.FileModule"]
  defp file_identity(path) do
    case File.stat(path) do
      {:ok, %{inode: inode, major_device: dev}} when inode != 0 -> {:file, dev, inode}
      _ -> {:file, Path.expand(path)}
    end
  end

  defp ping(conn) do
    sql = if conn.dialect == :postgres, do: "SHOW server_version", else: "SELECT sqlite_version()"

    case query(conn, sql) do
      {:ok, %{rows: [[version]]}} ->
        {:ok, %{conn | version: version}}

      {:error, e} ->
        close(conn)
        {:error, "cannot reach the #{conn.kind} app DB: #{describe(e)}"}
    end
  end

  defp describe(%{__exception__: true} = e), do: Exception.message(e)
  defp describe(reason), do: inspect(reason)

  @doc "Stops the side's repo."
  @spec close(t) :: :ok
  def close(%{pid: pid, repo: repo}) when is_pid(pid) do
    # back to the named repo, so later calls in this process never reach the stopped one
    repo.put_dynamic_repo(repo)
    Supervisor.stop(pid)
    :ok
  catch
    :exit, _ -> :ok
  end

  def close(_conn), do: :ok

  @doc "Selects the side's repo for the calling process (`Ecto.Migrator`, `Ket.Boot.in_use/2`)."
  @spec use_repo(t) :: module
  def use_repo(conn) do
    conn.repo.put_dynamic_repo(conn.pid)
    conn.repo
  end

  @doc "A raw query on the side."
  @spec query(t, String.t(), list) :: {:ok, map} | {:error, term}
  def query(conn, sql, params \\ []), do: use_repo(conn).query(sql, params, timeout: :infinity)

  @doc "`query/3` that raises."
  @spec query!(t, String.t(), list) :: map
  def query!(conn, sql, params \\ []), do: use_repo(conn).query!(sql, params, timeout: :infinity)

  @doc "Runs `fun` in a write transaction on the side; `{:ok, result}` or `{:error, reason}`."
  @spec transaction(t, (-> term)) :: {:ok, term} | {:error, term}
  def transaction(conn, fun) do
    opts =
      if conn.dialect == :sqlite,
        do: [behavior: :immediate, timeout: :infinity],
        else: [timeout: :infinity]

    use_repo(conn).transaction(fun, opts)
  end

  @doc "Placeholder `i` (1-based) in the side's dialect."
  @spec ph(t, pos_integer) :: String.t()
  def ph(%{dialect: :postgres}, i), do: "$#{i}"
  def ph(_conn, i), do: "?#{i}"

  @doc "A quoted identifier."
  @spec quote_id(String.t()) :: String.t()
  def quote_id(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  @doc "The app DB migrations not applied on the side."
  @spec pending(t) :: {:ok, [integer]} | {:error, String.t()}
  def pending(conn) do
    if table?(conn, "schema_migrations") do
      repo = use_repo(conn)

      # skip_table_creation: the migrator would otherwise CREATE schema_migrations on the (read-only) source
      migrations =
        quiet(fn ->
          Ecto.Migrator.migrations(repo, [Ecto.Migrator.migrations_path(repo)],
            skip_table_creation: true
          )
        end)

      {:ok, for({:down, v, _} <- migrations, do: v)}
    else
      {:error, "the #{conn.kind} source has no Ket schema (no schema_migrations table)"}
    end
  end

  defp table?(%{dialect: :postgres} = conn, name),
    do: query!(conn, "SELECT to_regclass($1) IS NOT NULL", [name]).rows == [[true]]

  defp table?(conn, name) do
    sql = "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?1"
    query!(conn, sql, [name]).rows == [[1]]
  end

  @doc """
  Applies every app DB migration on the side; `direction` and `opts` as `Ecto.Migrator.run/3` (a restore puts the
  schema at a backup's version with `to:`, 13 §8.4).
  """
  @spec migrate(t, :up | :down, keyword) :: :ok
  def migrate(conn, direction \\ :up, opts \\ [all: true]) do
    quiet(fn ->
      Ecto.Migrator.run(conn.repo, direction, opts ++ [dynamic_repo: conn.pid, log: false])
    end)

    :ok
  end

  # the migrator compiles the migration files on every call: the second side would warn "redefining module"
  defp quiet(fun) do
    old = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      fun.()
    after
      Code.put_compiler_option(:ignore_module_conflict, old)
    end
  end

  @doc "Estimated size in bytes of the side's database."
  @spec size(t) :: non_neg_integer
  def size(%{dialect: :postgres} = conn),
    do: conn |> query!("SELECT pg_database_size(current_database())") |> scalar()

  def size(conn) do
    pages = conn |> query!("PRAGMA page_count") |> scalar()
    page = conn |> query!("PRAGMA page_size") |> scalar()
    pages * page
  end

  defp scalar(%{rows: [[v]]}), do: v

  @doc """
  The side's Ket tables: `%{name => %{columns: [{name, class}], key: [column] | nil, fks: [{column, table}],
  defaults: %{column => sql}}}`. `key` is the primary key (nil without one); `defaults` holds the default
  expression of each NOT NULL column that has one.
  """
  @spec tables(t) :: %{String.t() => map}
  def tables(%{dialect: :postgres} = conn) do
    cols =
      query!(conn, """
      SELECT c.relname, a.attname, t.typname, t.typcategory,
        CASE WHEN a.attnotnull THEN pg_get_expr(d.adbin, d.adrelid) END
      FROM pg_attribute a
      JOIN pg_class c ON c.oid = a.attrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_type t ON t.oid = a.atttypid
      LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
      WHERE n.nspname = current_schema() AND c.relkind = 'r' AND a.attnum > 0 AND NOT a.attisdropped
      ORDER BY c.relname, a.attnum
      """).rows

    keys =
      query!(conn, """
      SELECT c.relname, a.attname
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = ANY(i.indkey)
      WHERE i.indisprimary AND n.nspname = current_schema()
      ORDER BY c.relname, array_position(i.indkey::int2[], a.attnum)
      """).rows

    fks =
      query!(conn, """
      SELECT c.relname, a.attname, f.relname
      FROM pg_constraint k
      JOIN pg_class c ON c.oid = k.conrelid
      JOIN pg_class f ON f.oid = k.confrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = ANY(k.conkey)
      WHERE k.contype = 'f' AND n.nspname = current_schema()
      """).rows

    defaults =
      cols
      |> Enum.filter(&(List.last(&1) != nil))
      |> Enum.group_by(&hd/1, fn [_, col, _, _, dflt] -> {col, dflt} end)
      |> Map.new(fn {t, pairs} -> {t, Map.new(pairs)} end)

    cols
    |> Enum.group_by(&hd/1, fn [_, col, type, cat, _] -> {col, Values.pg_class(type, cat)} end)
    |> build(group(keys), Enum.group_by(fks, &hd/1, fn [_, col, ref] -> {col, ref} end), defaults)
  end

  def tables(conn) do
    names =
      for [name] <-
            query!(
              conn,
              "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
            ).rows,
          do: name

    info =
      Map.new(names, fn name ->
        cols =
          query!(
            conn,
            "SELECT name, pk, \"notnull\", dflt_value FROM pragma_table_info(?1) ORDER BY cid",
            [name]
          ).rows

        fks =
          query!(conn, ~s{SELECT "from", "table" FROM pragma_foreign_key_list(?1)}, [name]).rows

        {name, {cols, fks}}
      end)

    columns = Map.new(info, fn {t, {cols, _}} -> {t, for([c | _] <- cols, do: {c, :sqlite})} end)

    keys =
      Map.new(info, fn {t, {cols, _}} ->
        {t, for([c, pk | _] <- Enum.sort_by(cols, &Enum.at(&1, 1)), pk > 0, do: c)}
      end)

    fks = Map.new(info, fn {t, {_, fks}} -> {t, for([c, ref] <- fks, do: {c, ref})} end)

    defaults =
      Map.new(info, fn {t, {cols, _}} ->
        {t, for([c, _, 1, d] <- cols, d != nil, into: %{}, do: {c, d})}
      end)

    build(columns, keys, fks, defaults)
  end

  defp group(rows), do: Enum.group_by(rows, &hd/1, &List.last/1)

  defp build(columns, keys, fks, defaults) do
    for {name, cols} <- columns, name not in @skip, into: %{} do
      key = Map.get(keys, name, [])

      {name,
       %{
         columns: cols,
         key: if(key == [], do: nil, else: key),
         fks: Map.get(fks, name, []),
         defaults: Map.get(defaults, name, %{})
       }}
    end
  end
end
