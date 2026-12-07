defmodule Ket.Backups.Sources.AppDB do
  @moduledoc """
  The app-DB section of a backup (13 §3.2, §4 step 2): every registered table (`Ket.Backups.Tables`) read in one
  snapshot, in foreign-key order (`Ket.Migrate.AppDB.Copy.order/1`, `oban_jobs` last), in keyset batches over the
  primary key (OFFSET over every column for a table without one).

    * **Postgres**: the run happens inside one `REPEATABLE READ READ ONLY` transaction on the app repo; its snapshot
      is fixed by `pg_export_snapshot()` before the cut (the id is kept, so parallel readers could share it).
      Inside the test sandbox (already one transaction) neither statement can run, so both are skipped.
    * **SQLite / libSQL file** (also an embedded replica's local file): `VACUUM INTO` a copy in the staging
      directory (free space ≥ the database size is checked first), read through its own repo, then deleted.
    * **Turso remote**: one read transaction over the session; if it is cut, the run retries once without it and
      marks `consistency: "fuzzy"`.
      shortcut: a long Hrana read transaction is assumed to keep snapshot isolation (13 §4 [verify]).

  Values are stored as the source's adapter returns them (the #201 logical values: a SQLite BLOB as `{:blob, bin}`,
  Postgres terms as Postgrex decodes them), with each column's class (`Ket.Migrate.AppDB.Values`) in
  `ENTRY_BEGIN.columns`, so a restore converts them to any target kind the way `ket migrate` does. Vault rows
  (`secrets`, `env_data_keys`, encrypted credentials) are copied as stored: still wrapped by the keyring or KMS.
  """

  alias Ket.Backups.{Sample, Tables}
  alias Ket.Ingest.WAL.Log
  alias Ket.Migrate.AppDB.{Conn, Copy}

  @batch 2_000

  @type snap :: %{
          conn: Conn.t(),
          kind: :postgres | :sqlite | :turso,
          consistency: String.t(),
          reason: String.t() | nil,
          snapshot_id: String.t() | nil,
          cut_at: DateTime.t()
        }

  @doc """
  Opens the snapshot and runs `fun.(snap)` inside it; returns what `fun` returns. Options: `:staging_dir` (the
  `VACUUM INTO` copy), `:id` (names the copy), `:after_cut` (called with the snapshot right after the cut: tests
  write there).
  """
  @spec with_snapshot(keyword, (snap -> result)) :: result | {:error, Ket.Error.t()}
        when result: term
  def with_snapshot(opts, fun) do
    case Ket.Repo.dialect() do
      :postgres -> postgres(opts, fun)
      :sqlite -> sqlite(opts, fun)
    end
  end

  defp postgres(opts, fun) do
    repo = Ket.Repo.impl()
    conn = %Conn{kind: "postgres", repo: repo, pid: repo, dialect: :postgres}

    # the pool comes from start_link opts, which repo.config/0 does not see; the sandbox runs on Ownership
    sandbox? = Ecto.Adapter.lookup_meta(repo)[:opts][:pool] == DBConnection.Ownership

    result =
      repo.transaction(
        fn ->
          sid =
            unless sandbox? do
              query!(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
              hd(hd(query!(conn, "SELECT pg_export_snapshot()").rows))
            end

          snap = cut(conn, :postgres, sid, opts)
          fun.(snap)
        end,
        timeout: :infinity
      )

    case result do
      {:ok, value} ->
        value

      {:error, reason} ->
        {:error, Ket.Error.new(:unavailable, "app DB snapshot: #{inspect(reason)}")}
    end
  end

  defp sqlite(opts, fun) do
    case main_file() do
      path when is_binary(path) and path != "" -> sqlite_file(path, opts, fun)
      _ -> turso(opts, fun)
    end
  end

  defp main_file do
    %{rows: rows} = Ket.Repo.query!("PRAGMA database_list")
    Enum.find_value(rows, fn [_seq, name, file | _] -> if name == "main", do: file end)
  end

  # the copy lives in the operator's staging directory, named by the backup id
  # sobelow_skip ["Traversal.FileModule"]
  defp sqlite_file(path, opts, fun) do
    dir = Keyword.fetch!(opts, :staging_dir)
    copy = Path.join(dir, "app-#{opts[:id] || "snapshot"}.db")
    File.mkdir_p!(dir)
    File.rm(copy)

    with :ok <- space(path, dir) do
      Ket.Repo.query!("VACUUM INTO ?1", [copy])

      prev = Ket.Repo.impl().get_dynamic_repo()
      {:trap_exit, trap} = Process.info(self(), :trap_exit)
      opened = Conn.open("sqlite", "file:" <> copy)

      # opening selects the copy for this process (and traps exits): the run keeps writing to the live app DB
      Ket.Repo.impl().put_dynamic_repo(prev)
      Process.flag(:trap_exit, trap)

      case opened do
        {:ok, conn} ->
          try do
            fun.(cut(conn, :sqlite, nil, opts))
          after
            Conn.close(conn)
            File.rm(copy)
          end

        {:error, message} ->
          File.rm(copy)
          {:error, Ket.Error.new(:unavailable, "app DB snapshot: " <> message)}
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp space(db, dir) do
    size =
      case File.stat(db) do
        {:ok, %{size: s}} -> s
        _ -> 0
      end

    case free(dir) do
      free when is_integer(free) and free < size ->
        {:error,
         Ket.Error.new(
           :unavailable,
           "the staging directory has #{free} bytes free, the app DB needs #{size} for its snapshot copy"
         )}

      _ ->
        :ok
    end
  end

  # disksup runs `df`, which can hang on a slow mount: unknown after 2 s (VACUUM INTO then fails by itself)
  defp free(dir) do
    task = Task.async(fn -> Log.disksup_free(dir) end)

    case Task.yield(task, 2_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, free} -> free
      _ -> nil
    end
  end

  defp turso(opts, fun) do
    repo = Ket.Repo.impl()
    conn = %Conn{kind: "turso", repo: repo, pid: repo, dialect: :sqlite}

    case repo.transaction(fn -> fun.(cut(conn, :turso, nil, opts)) end, timeout: :infinity) do
      {:ok, value} -> value
      {:error, _} -> fuzzy(conn, opts, fun)
    end
  rescue
    _ in [DBConnection.ConnectionError, Ecto.QueryError] -> fuzzy(conn_of(), opts, fun)
  end

  defp conn_of do
    repo = Ket.Repo.impl()
    %Conn{kind: "turso", repo: repo, pid: repo, dialect: :sqlite}
  end

  defp fuzzy(conn, opts, fun) do
    snap = cut(conn, :turso, nil, opts)

    fun.(%{
      snap
      | consistency: "fuzzy",
        reason: "the Turso read transaction was cut; read without it"
    })
  end

  defp cut(conn, kind, sid, opts) do
    snap = %{
      conn: conn,
      kind: kind,
      consistency: "strict",
      reason: nil,
      snapshot_id: sid,
      cut_at: DateTime.utc_now()
    }

    if f = opts[:after_cut], do: f.(snap)
    snap
  end

  @doc """
  `Ket.Migrate.AppDB.Conn.query!/3` on the snapshot's connection that leaves the calling process's repo selected:
  the SQLite copy shares the repo module of the live app DB, which the run (catalog, freeze, GC) keeps writing to.
  """
  @spec query!(Conn.t(), String.t(), list) :: map
  def query!(conn, sql, params \\ []), do: on(conn, fn -> Conn.query!(conn, sql, params) end)

  defp on(%{repo: repo}, fun) do
    prev = repo.get_dynamic_repo()

    try do
      fun.()
    after
      repo.put_dynamic_repo(prev)
    end
  end

  # --- scope ----------------------------------------------------------------------------------------------------

  @doc """
  The ids of a scope as SQL literals of the snapshot's dialect, `%{org: [...], project: [...], env: [...]}` (nil for
  the instance), plus the raw env ids (the analytics filter): `{:ok, sets, env_ids}` or `{:error, not_found}`.
  `scope` is `%{kind, org_id, project_id, env_id}` with raw 16-byte ids.
  """
  @spec scope_sets(snap, map) :: {:ok, map | nil, [binary] | :all} | {:error, Ket.Error.t()}
  def scope_sets(_snap, %{kind: :instance}), do: {:ok, nil, :all}

  def scope_sets(%{conn: conn}, scope) do
    level = scope.kind
    id = Map.fetch!(scope, %{org: :org_id, project: :project_id, env: :env_id}[level])
    table = %{org: "orgs", project: "projects", env: "environments"}[level]

    if ids(conn, "SELECT id FROM #{table} WHERE id = #{lit(conn, id)}") == [] do
      {:error, Ket.Error.new(:not_found, "the backup's #{level} does not exist")}
    else
      {orgs, projects, envs} = below(conn, level, id)
      lits = &Enum.map(&1, fn x -> lit(conn, x) end)
      {:ok, %{org: lits.(orgs), project: lits.(projects), env: lits.(envs)}, envs}
    end
  end

  # the org, project and env ids of a scope: an env backup holds no project- or org-level rows
  defp below(conn, :org, id) do
    projects = ids(conn, "SELECT id FROM projects WHERE org_id = #{lit(conn, id)}")
    {[id], projects, envs_of(conn, projects)}
  end

  defp below(conn, :project, id), do: {[], [id], envs_of(conn, [id])}
  defp below(_conn, :env, id), do: {[], [], [id]}

  defp envs_of(_conn, []), do: []

  defp envs_of(conn, projects),
    do:
      ids(
        conn,
        "SELECT id FROM environments WHERE project_id IN (#{Enum.map_join(projects, ", ", &lit(conn, &1))})"
      )

  defp ids(conn, sql), do: for([id] <- query!(conn, sql).rows, do: raw(id))

  defp raw({:blob, bin}), do: bin
  defp raw(bin), do: bin

  @doc "A raw 16-byte id as a SQL literal of the snapshot's dialect."
  @spec lit(Conn.t(), binary) :: String.t()
  def lit(%{dialect: :postgres}, <<_::128>> = id),
    do: "'#{Base.encode16(id, case: :lower)}'::uuid"

  def lit(_conn, <<_::128>> = id), do: "X'#{Base.encode16(id)}'"

  # --- entries --------------------------------------------------------------------------------------------------

  @doc "The applied app-DB schema version of the snapshot (the newest migration)."
  @spec schema_version(snap) :: integer | nil
  def schema_version(%{conn: conn}) do
    case query!(conn, "SELECT max(version) FROM schema_migrations").rows do
      [[v]] -> v
      _ -> nil
    end
  end

  @doc """
  The tables of a `scope_kind` backup (`:instance`, `:org`, `:project`, `:env`) in write order, with their columns
  (`[{name, class}]`) and key: `[%{name, columns, key}]`. Tables without a class are refused (the registry test
  keeps the migration set classified).
  """
  @spec plan(snap, atom) :: {:ok, [map]} | {:error, Ket.Error.t()}
  def plan(%{conn: conn}, scope_kind) do
    tables = on(conn, fn -> Conn.tables(conn) end)

    case Enum.reject(Map.keys(tables), &Tables.class/1) do
      [] ->
        {order, _deferred} = Copy.order(tables)

        {:ok,
         for(
           name <- order,
           Tables.included?(name, scope_kind),
           do: %{name: name, columns: tables[name].columns, key: tables[name].key}
         )}

      unknown ->
        {:error,
         Ket.Error.new(
           :unavailable,
           "app DB tables without a backup class: #{Enum.join(unknown, ", ")}"
         )}
    end
  end

  @doc """
  The entries of the app-DB section (lazy: each table is counted and read when the writer reaches it). `ctx`:
  `%{snap, sets, scope_kind, version, specs}`; the specs from `plan/2`.
  """
  @spec entries(map) :: Enumerable.t()
  def entries(%{specs: specs} = ctx) do
    columns = Map.new(specs, fn s -> {s.name, Enum.map(s.columns, &elem(&1, 0))} end)
    Stream.map(specs, &entry(ctx, &1, columns))
  end

  defp entry(ctx, spec, columns) do
    conn = ctx.snap.conn
    where = [Tables.scope_sql(spec.name, ctx.sets, columns), Tables.filter(spec.name)]
    where = Enum.reject(where, &is_nil/1)
    path = "app_db/" <> spec.name

    %{
      begin: %{
        path: path,
        source: "app_db",
        table: spec.name,
        columns: for({c, class} <- spec.columns, do: %{name: c, type: to_string(class)}),
        key: spec.key,
        scope: to_string(ctx.scope_kind),
        schemaVersion: ctx.version,
        codec: "etf"
      },
      data:
        Stream.resource(
          fn -> {nil, 0} end,
          &next(&1, conn, spec, where),
          fn _ -> :ok end
        )
        |> then(&Sample.stream(&1, count(conn, spec.name, where), path)),
      end_meta: fn -> Sample.result(path) end
    }
  end

  defp count(conn, table, where) do
    %{rows: [[n]]} = query!(conn, "SELECT count(*) FROM #{q(table)}#{where_sql(where)}")
    n
  end

  # pages of rows: {last_key | nil, offset}
  defp next(:done, _conn, _spec, _where), do: {:halt, :done}

  defp next({last, offset}, conn, spec, where) do
    rows = read(conn, spec, where, last, offset)

    cond do
      rows == [] -> {:halt, :done}
      length(rows) < @batch -> {[rows], :done}
      true -> {[rows], {spec.key && key_of(spec, List.last(rows)), offset + length(rows)}}
    end
  end

  defp read(conn, spec, where, last, offset) do
    cols = Enum.map(spec.columns, &elem(&1, 0))
    {cursor, params} = cursor(conn, spec.key, last)
    where = where_sql(Enum.reject(where ++ [cursor], &is_nil/1))

    {order, page} =
      if spec.key,
        do: {Enum.map_join(spec.key, ", ", &q/1), ""},
        else: {Enum.map_join(cols, ", ", &q/1), " OFFSET #{offset}"}

    sql =
      "SELECT #{select_list(conn, cols)} FROM #{q(spec.name)}#{where} ORDER BY #{order} LIMIT #{@batch}#{page}"

    conn |> query!(sql, params) |> Map.fetch!(:rows) |> Enum.map(&decode(conn, &1))
  end

  defp cursor(_conn, nil, _last), do: {nil, []}
  defp cursor(_conn, _key, nil), do: {nil, []}

  defp cursor(conn, key, last) do
    ps = Enum.map_join(1..length(key), ", ", &Conn.ph(conn, &1))
    {"(#{Enum.map_join(key, ", ", &q/1)}) > (#{ps})", Enum.map(last, &param(conn, &1))}
  end

  defp param(%{dialect: :sqlite}, {:blob, bin}), do: {:blob, :binary.bin_to_list(bin)}
  defp param(_conn, v), do: v

  defp key_of(spec, row) do
    names = Enum.map(spec.columns, &elem(&1, 0))
    for k <- spec.key, do: Enum.at(row, Enum.find_index(names, &(&1 == k)))
  end

  # SQLite: each value with its storage class, so a BLOB stays a BLOB (`{:blob, bin}`)
  defp select_list(%{dialect: :sqlite}, cols),
    do: Enum.map_join(cols, ", ", &"#{q(&1)}, typeof(#{q(&1)})")

  defp select_list(_conn, cols), do: Enum.map_join(cols, ", ", &q/1)

  defp decode(%{dialect: :sqlite}, row) do
    row
    |> Enum.chunk_every(2)
    |> Enum.map(fn [v, type] -> if type == "blob", do: {:blob, v}, else: v end)
  end

  defp decode(_conn, row), do: row

  defp where_sql([]), do: ""
  defp where_sql(terms), do: " WHERE " <> Enum.join(terms, " AND ")

  defp q(name), do: Conn.quote_id(name)
end
