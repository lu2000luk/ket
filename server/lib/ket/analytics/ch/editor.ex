defmodule Ket.Analytics.CH.Editor do
  @moduledoc """
  The ClickHouse side of the SQL editor's isolation (02 §10.7.4; spike S3 fallback model, hardened in #33): per
  environment a view database `ket_sql_<hex>`, a definer `ket_sqld_<hex>` with literal row policies, and the login
  user `ket_sql_<hex>` (profile `ket_sql`, `SELECT` on its own view database only), and `ket_sqlx_<hex>`, the same
  access under the ad-hoc export profile `ket_sql_export` (02 §12.2: 10M rows, 30 min). Templates:
  `priv/ch/sql_views/shared.sql` and `env.sql`.

  `ensure/2` creates them lazily, once per node and environment (`:global` lock, idempotent DDL), and recreates the
  view database when the template changed (its `COMMENT` holds the template hash). The password is
  HMAC-SHA256(`secret_key_base`, env UUID), so every node derives it and nothing stores it.

  Cluster mode (`:cluster`, `KET_CH_CLUSTER`): every statement runs `ON CLUSTER`, so each node holds the users, row
  policies, profile and views, and the events views read `events_dist` (the sharded table, 02 §7.2) with the row
  policy on it too. The other exposed tables are replicated, not sharded, so their views read the local replica.
  """
  require Logger

  alias Ket.Analytics.CH
  alias Ket.Analytics.CH.Migrator
  alias Ket.Analytics.Scope
  alias Ket.Error

  @dir Path.expand("../../../../priv/ch/sql_views", __DIR__)
  @external_resource Path.join(@dir, "shared.sql")
  @external_resource Path.join(@dir, "env.sql")
  @shared File.read!(Path.join(@dir, "shared.sql"))
  @env_sql File.read!(Path.join(@dir, "env.sql"))
  @version :crypto.hash(:sha256, @shared <> @env_sql)
           |> Base.encode16(case: :lower)
           |> binary_part(0, 16)

  @tables ~w(events user_id_overrides users user_properties user_kv_changes sessions user_event_counts user_devices
    group_properties cohort_members crash_occurrences feedback ai_requests flag_exposures heatmap_points revenue_events
    user_behavior_vectors policy_assignments request_traces ad_spend krm_samples krm_rollups krm_series)

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @doc """
  The env user's connection options (`:username`, `:password`, `:database`), creating the user first if needed.
  `env` is the environment UUID. Options: `:conn` (an admin `Ch` pool with access management, default
  `Ket.CH.Write`), `:database` (the base database, required), `:secret` (`secret_key_base`, required), `:cluster`
  (the ClickHouse cluster name, nil on a single node), `:export` (true: the `ket_sqlx_<hex>` export user).
  """
  @spec ensure(String.t(), keyword) :: {:ok, keyword} | {:error, Error.t()}
  def ensure(env, opts) do
    with {:ok, env, hex, db} <- names(env, opts),
         {:ok, secret} <- secret(opts) do
      pw = password(secret, env)
      user = if opts[:export], do: "ket_sqlx_", else: "ket_sql_"
      creds = [username: user <> hex, password: pw, database: "ket_sql_" <> hex]
      key = {__MODULE__, db, env}

      vars =
        Map.merge(cluster_vars(db, opts[:cluster]), %{
          "database" => db,
          "env_id" => env,
          "env_hex" => hex,
          "password" => pw
        })

      if :persistent_term.get(key, nil) == @version,
        do: {:ok, creds},
        else: setup(opts, key, vars, creds)
    end
  end

  defp setup(opts, key, vars, creds),
    do: :global.trans({key, self()}, fn -> run_setup(opts, key, vars, creds) end)

  defp run_setup(opts, key, vars, creds) do
    conn = CH.conn(Keyword.get(opts, :conn, :write))

    with :ok <- exec(conn, @shared, Map.take(vars, ["on_cluster"])),
         :ok <- drop_stale(conn, vars["env_hex"], opts[:cluster]),
         :ok <- exec(conn, @env_sql, Map.put(vars, "version", @version)) do
      :persistent_term.put(key, @version)
      {:ok, creds}
    end
  end

  @doc "Drops one environment's SQL-editor objects (users, row policies, view database). Same options as `ensure/2`."
  @spec drop(String.t(), keyword) :: :ok | {:error, Error.t()}
  def drop(env, opts) do
    with {:ok, env, hex, db} <- names(env, opts) do
      conn = CH.conn(Keyword.get(opts, :conn, :write))
      :persistent_term.erase({__MODULE__, db, env})
      c = cluster_vars(db, opts[:cluster])
      tables = if opts[:cluster], do: @tables ++ ["events_dist"], else: @tables
      on = Enum.map_join(tables, ", ", &"#{db}.#{&1}")

      run_all(conn, [
        "DROP DATABASE IF EXISTS ket_sql_#{hex} #{c["on_cluster"]} SYNC",
        "DROP USER IF EXISTS ket_sql_#{hex}, ket_sqlx_#{hex}, ket_sqld_#{hex} #{c["on_cluster"]}",
        "DROP ROW POLICY IF EXISTS ket_sql_#{hex} ON #{on} #{c["on_cluster"]}"
      ])
    end
  end

  @doc """
  Forgets this node's "ready" mark of one environment, so the next `ensure/2` sets it up again: for a user
  ClickHouse no longer knows (a ClickHouse reset, or `drop/2` on another node). Takes `:database`.
  """
  @spec forget(String.t(), keyword) :: :ok
  def forget(env, opts) do
    with {:ok, env, _hex, db} <- names(env, opts),
         do: :persistent_term.erase({__MODULE__, db, env})

    :ok
  end

  @doc false
  def version, do: @version

  @doc false
  # the template variables of single-node or cluster mode
  def cluster_vars(_db, nil), do: %{"on_cluster" => "", "events" => "events", "dist_policy" => ""}

  def cluster_vars(db, cluster) when is_binary(cluster) do
    if Regex.match?(@ident, cluster),
      do: %{
        "on_cluster" => "ON CLUSTER #{cluster}",
        "events" => "events_dist",
        "dist_policy" => ", #{db}.events_dist"
      },
      else: raise(ArgumentError, "invalid cluster name")
  end

  @doc false
  # the rendered statements, for tests of cluster mode (no cluster in the test setup)
  def statements(env, opts) do
    {:ok, env, hex, db} = names(env, opts)

    vars =
      Map.merge(cluster_vars(db, opts[:cluster]), %{
        "database" => db,
        "env_id" => env,
        "env_hex" => hex,
        "password" => "x",
        "version" => @version
      })

    [@shared |> Migrator.render(Map.take(vars, ["on_cluster"])), Migrator.render(@env_sql, vars)]
  end

  defp names(env, opts) do
    db = Keyword.fetch!(opts, :database)

    with {:ok, env} <- Ecto.UUID.cast(env),
         true <- Regex.match?(@ident, db) do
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

  # a view database built from another template version is dropped and rebuilt (S3: DROP + CREATE, not REPLACE);
  # in cluster mode on every node: the CREATE … IF NOT EXISTS ON CLUSTER after it skips a node still holding it
  defp drop_stale(conn, hex, cluster) do
    {check, drop} = stale_sql(hex, cluster)

    case Ch.query(conn, check, %{"db" => "ket_sql_" <> hex}) do
      {:ok, %{rows: rows}} ->
        if Enum.uniq(List.flatten(rows)) in [[], [@version]],
          do: :ok,
          else: query(conn, drop, %{})

      {:error, e} ->
        failed(e)
    end
  end

  @doc false
  # the stale check (every replica's comment in cluster mode) and the drop
  def stale_sql(hex, cluster) do
    from =
      if cluster,
        do: "clusterAllReplicas('#{cluster}', system.databases)",
        else: "system.databases"

    {"SELECT comment FROM #{from} WHERE name = {db:String}",
     "DROP DATABASE IF EXISTS ket_sql_#{hex} #{cluster_vars("", cluster)["on_cluster"]} SYNC"}
  end

  @doc false
  # the profiles of shared.sql, one statement each
  def shared_sql(cluster_vars),
    do:
      @shared
      |> Migrator.render(Map.take(cluster_vars, ["on_cluster"]))
      |> Scope.statements()

  @doc false
  def rows(conn, sql, params) do
    case Ch.query(conn, sql, params) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> failed(e)
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp exec(conn, template, vars) do
    template
    |> Migrator.render(vars)
    |> String.split(~r/;[ \t]*(?:\n|$)/)
    |> Enum.reject(&(&1 |> String.replace(~r/--.*$/m, "") |> String.trim() == ""))
    |> then(&run_all(conn, &1))
  end

  @doc false
  def run_all(conn, sqls) do
    Enum.reduce_while(sqls, :ok, fn sql, :ok ->
      case query(conn, sql, %{}) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp query(conn, sql, params) do
    case Ch.query(conn, sql, params) do
      {:ok, _} -> :ok
      {:error, e} -> failed(e)
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  # the statement and the ClickHouse message are not logged: CREATE USER carries the password
  defp failed(%Ch.Error{code: code}) do
    Logger.warning("ket sql: environment setup failed with ClickHouse code #{code}")
    {:error, Error.new(:unavailable, "SQL editor setup failed", %{ch_code: code})}
  end

  defp failed(e), do: {:error, Error.ch_unavailable(__MODULE__, e)}
end
