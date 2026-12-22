defmodule Ket.Analytics.Doris.Editor do
  @moduledoc """
  The Doris side of the SQL editor's isolation (02 §10.7.4, 11 §4.4, §7.4; as built #197): per environment a view
  database `ket_sql_<hex>`, the login users `ket_sql_<hex>` (editor) and `ket_sqlx_<hex>` (ad-hoc exports, 02
  §12.2) with `SELECT_PRIV` on that database only, their caps as Doris user properties and workload groups, and a
  restrictive row policy `env_id = '<env>'` on every base table the views read. Templates:
  `priv/doris/sql_views/shared.sql` and `env.sql`.

  `ensure/2` creates them lazily, once per node and environment (`:global` lock, idempotent DDL); the template hash
  is kept in `<database>.ket_editor_envs`, and a view database built from another template version is dropped and
  rebuilt. The password is HMAC-SHA256(`secret_key_base`, env UUID), as on ClickHouse, so nothing stores it.
  """
  require Logger

  alias Ket.Analytics.Doris
  alias Ket.Analytics.Doris.Migrator
  alias Ket.Error

  @dir Path.expand("../../../../priv/doris/sql_views", __DIR__)
  @external_resource Path.join(@dir, "shared.sql")
  @external_resource Path.join(@dir, "env.sql")
  @shared File.read!(Path.join(@dir, "shared.sql"))
  @env_sql File.read!(Path.join(@dir, "env.sql"))
  @version :crypto.hash(:sha256, @shared <> @env_sql)
           |> Base.encode16(case: :lower)
           |> binary_part(0, 16)

  # the base tables the views read: each has a row policy per env user (env.sql)
  @tables ~w(events user_overrides_map users user_properties user_kv_changes sessions user_event_counts user_devices
    group_properties cohort_members crash_occurrences feedback ai_requests flag_exposures heatmap_points revenue_events
    user_behavior_vectors policy_assignments request_traces ad_spend krm_samples krm_rollups krm_series)

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @doc """
  The env user's connection options (`:username`, `:password`, `:database`), setting the environment up first if
  needed. Options: `:conn` (an admin connection, default the write pool), `:database` (the base database,
  required), `:secret` (`secret_key_base`, required), `:export` (true: the `ket_sqlx_<hex>` export user).
  """
  @spec ensure(String.t(), keyword) :: {:ok, keyword} | {:error, Error.t()}
  def ensure(env, opts) do
    with {:ok, env, hex, db} <- names(env, opts),
         {:ok, secret} <- secret(opts) do
      pw = password(secret, env)
      user = if opts[:export], do: "ket_sqlx_", else: "ket_sql_"
      creds = [username: user <> hex, password: pw, database: "ket_sql_" <> hex]
      key = {__MODULE__, db, env}
      vars = %{"database" => db, "env_id" => env, "env_hex" => hex, "password" => pw}

      if :persistent_term.get(key, nil) == @version,
        do: {:ok, creds},
        else: locked_setup(opts, key, vars, creds)
    end
  end

  defp locked_setup(opts, key, vars, creds),
    do: :global.trans({key, self()}, fn -> setup(opts, key, vars, creds) end)

  defp setup(opts, key, vars, creds) do
    conn = Doris.conn(Keyword.get(opts, :conn, :write)).sql
    %{"database" => db, "env_hex" => hex} = vars

    with :ok <- run_all(conn, [bookkeeping_ddl(db) | render(@shared, vars)]),
         :ok <- drop_stale(conn, db, hex),
         :ok <- run_all(conn, render(@env_sql, vars)),
         :ok <- run_all(conn, [record_sql(db, hex)]) do
      :persistent_term.put(key, @version)
      {:ok, creds}
    end
  end

  @doc "Drops one environment's SQL-editor objects (users, row policies, view database). Same options as `ensure/2`."
  @spec drop(String.t(), keyword) :: :ok | {:error, Error.t()}
  def drop(env, opts) do
    with {:ok, env, hex, db} <- names(env, opts) do
      conn = Doris.conn(Keyword.get(opts, :conn, :write)).sql
      :persistent_term.erase({__MODULE__, db, env})
      run_all(conn, drop_sql(db, hex))
    end
  end

  @doc false
  # every statement that removes one environment's objects
  def drop_sql(db, hex) do
    policies =
      for u <- ["ket_sql_", "ket_sqlx_"],
          t <- @tables,
          do: "DROP ROW POLICY IF EXISTS #{u}#{hex} ON #{db}.#{t}"

    policies ++
      [
        "DROP USER IF EXISTS 'ket_sql_#{hex}'@'%'",
        "DROP USER IF EXISTS 'ket_sqlx_#{hex}'@'%'",
        "DROP DATABASE IF EXISTS ket_sql_#{hex} FORCE",
        "DELETE FROM #{db}.ket_editor_envs WHERE env_hex = '#{hex}'"
      ]
  end

  @doc "Forgets this node's ready mark of one environment (the next `ensure/2` sets it up again). Takes `:database`."
  @spec forget(String.t(), keyword) :: :ok
  def forget(env, opts) do
    with {:ok, env, _hex, db} <- names(env, opts),
         do: :persistent_term.erase({__MODULE__, db, env})

    :ok
  end

  @doc false
  def version, do: @version

  @doc false
  # the rendered setup statements of one environment (password `x`), for the DDL goldens
  def statements(env, opts) do
    {:ok, env, hex, db} = names(env, opts)
    vars = %{"database" => db, "env_id" => env, "env_hex" => hex, "password" => "x"}

    [bookkeeping_ddl(db)] ++
      render(@shared, vars) ++ render(@env_sql, vars) ++ [record_sql(db, hex)]
  end

  @doc false
  # the workload groups of shared.sql
  def shared_statements(db), do: render(@shared, %{"database" => db})

  defp render(template, vars), do: template |> Migrator.render(vars) |> Migrator.statements()

  defp bookkeeping_ddl(db) do
    replication = Application.get_env(:ket, :boot, [])[:doris_replication] || 1

    """
    CREATE TABLE IF NOT EXISTS #{db}.ket_editor_envs (env_hex VARCHAR(32) NOT NULL, version VARCHAR(32))
    UNIQUE KEY (env_hex) DISTRIBUTED BY HASH(env_hex) BUCKETS 1
    PROPERTIES ("replication_num" = "#{replication}", "enable_unique_key_merge_on_write" = "true")\
    """
  end

  defp record_sql(db, hex),
    do: "INSERT INTO #{db}.ket_editor_envs (env_hex, version) VALUES ('#{hex}', '#{@version}')"

  # a view database of another template version: CREATE VIEW IF NOT EXISTS would keep its old views
  defp drop_stale(conn, db, hex) do
    case query(conn, "SELECT version FROM #{db}.ket_editor_envs WHERE env_hex = '#{hex}'") do
      {:ok, rows} when rows in [[], [[@version]]] ->
        :ok

      {:ok, _} ->
        run_all(conn, ["DROP DATABASE IF EXISTS ket_sql_#{hex} FORCE"])

      error ->
        error
    end
  end

  defp names(env, opts) do
    db = Keyword.fetch!(opts, :database)

    with {:ok, env} <- Ecto.UUID.cast(env),
         true <- is_binary(db) and Regex.match?(@ident, db) do
      {:ok, env, String.replace(env, "-", ""), db}
    else
      _ -> {:error, Error.new(:invalid_input, "invalid environment or database")}
    end
  end

  @doc false
  def secret(opts) do
    case opts[:secret] do
      s when is_binary(s) and byte_size(s) >= 16 ->
        {:ok, s}

      _ ->
        {:error,
         %{Error.new(:unavailable, "the SQL editor needs KET_SECRET_KEY_BASE") | status: 503}}
    end
  end

  @doc false
  def password(secret, env),
    do: :crypto.mac(:hmac, :sha256, secret, env) |> Base.encode16(case: :lower)

  @doc false
  def run_all(conn, sqls) do
    Enum.reduce_while(sqls, :ok, fn sql, :ok ->
      case query(conn, sql) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc false
  def query(conn, sql) do
    case MyXQL.query(conn, sql, [], query_type: :text, timeout: 60_000) do
      {:ok, r} -> {:ok, r.rows || []}
      {:error, e} -> failed(e)
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  # the statement and Doris's message are not logged: CREATE USER carries the password
  defp failed(%MyXQL.Error{mysql: mysql}) do
    code = mysql && mysql.code
    Logger.warning("ket sql: Doris environment setup failed with code #{inspect(code)}")
    {:error, Error.new(:unavailable, "SQL editor setup failed", %{ch_code: code})}
  end

  defp failed(e), do: {:error, Error.ch_unavailable(__MODULE__, e)}
end
