defmodule Ket.Analytics.CH.Scope do
  @moduledoc """
  A share's scope on ClickHouse (`Ket.Analytics.Scope`, 21 §9.1), built like the SQL editor's environment
  (`Ket.Analytics.CH.Editor`): a definer `ket_shrd_<hex>` that cannot log in owns the views of `ket_shr_<hex>`, the
  user `ket_shr_<hex>` reads them, and `ket_shri_<hex>` reads the base tables for SQL Ket compiled. One row policy
  per table, `env_id = <env> AND <filter>`, holds for the definer and the second user: ClickHouse applies it as the
  first read step, before any predicate of the query.

  A policy always exists before its grant, and a user goes before its policies: a user without a policy reads every
  row (`users_without_row_policies_can_read_rows`).
  """
  alias Ket.Analytics.CH
  alias Ket.Analytics.CH.{Editor, Migrator}
  alias Ket.Analytics.Scope

  @path Path.expand("../../../../priv/ch/sql_views/env.sql", __DIR__)
  @external_resource @path
  @template Scope.statements(File.read!(@path))
  # raise when the statements below change
  @layout 1
  @version Scope.hash({@template, @layout})

  def version, do: @version

  @doc "The scope's credentials, its objects created first if needed. Options as `Editor.ensure/2`."
  @spec ensure(Scope.t(), keyword) :: {:ok, Scope.creds()} | {:error, Ket.Error.t()}
  def ensure(scope, opts) do
    with {:ok, secret} <- Editor.secret(opts) do
      hex = Scope.hex(scope, @version)
      db = Keyword.fetch!(opts, :database)
      pw = Editor.password(secret, hex)
      key = {__MODULE__, db, hex}

      creds = %{
        sql: [username: "ket_shr_" <> hex, password: pw, database: "ket_shr_" <> hex],
        query: [username: "ket_shri_" <> hex, password: pw, database: db],
        database: db
      }

      ready? = :persistent_term.get(key, false)
      setup = fn -> setup(scope, hex, pw, creds, key, opts) end
      if ready?, do: {:ok, creds}, else: :global.trans({key, self()}, setup)
    end
  end

  defp setup(scope, hex, pw, creds, key, opts) do
    conn = CH.conn(Keyword.get(opts, :conn, :write))

    with :ok <- Editor.run_all(conn, statements(scope, hex, pw, opts)) do
      :persistent_term.put(key, true)
      {:ok, creds}
    end
  end

  @doc false
  # every statement, in order; also for tests of cluster mode (no cluster in the test setup)
  def statements(scope, hex, pw, opts) do
    db = Keyword.fetch!(opts, :database)
    cluster = Editor.cluster_vars(db, opts[:cluster])
    on = cluster["on_cluster"]
    {definer, reader, login} = {"ket_shrd_" <> hex, "ket_shri_" <> hex, "ket_shr_" <> hex}
    views = Scope.views(@template, Map.keys(scope.tables))

    vars =
      Map.merge(cluster, %{"database" => db, "env_id" => scope.env_id, "version" => @version})

    [
      Editor.shared_sql(cluster),
      "CREATE USER IF NOT EXISTS #{definer} #{on} IDENTIFIED WITH no_password HOST NONE",
      "CREATE USER IF NOT EXISTS #{reader} #{on} IDENTIFIED WITH sha256_password BY '#{pw}' SETTINGS readonly = 2",
      "ALTER USER #{reader} #{on} IDENTIFIED WITH sha256_password BY '#{pw}' SETTINGS readonly = 2",
      for(
        {table, filter} <- tables(scope, cluster),
        do: table(table, filter, scope, hex, db, on)
      ),
      "GRANT #{on} dictGet ON #{db}.user_overrides_dict TO #{reader}",
      "CREATE DATABASE IF NOT EXISTS #{login} #{on} COMMENT '#{@version}'",
      "GRANT #{on} SELECT ON #{login}.* TO #{definer}",
      for({_, sql} <- views, do: sql |> Scope.rename(hex) |> Migrator.render(vars)),
      "CREATE USER IF NOT EXISTS #{login} #{on} IDENTIFIED WITH sha256_password BY '#{pw}' SETTINGS PROFILE 'ket_sql'",
      "ALTER USER #{login} #{on} IDENTIFIED WITH sha256_password BY '#{pw}' SETTINGS PROFILE 'ket_sql'",
      for(v <- Scope.readable(views), do: "GRANT #{on} SELECT ON #{login}.#{v} TO #{login}")
    ]
    |> List.flatten()
  end

  defp tables(scope, cluster) do
    dist =
      case scope.tables do
        %{"events" => f} -> if cluster["events"] == "events", do: [], else: [{"events_dist", f}]
        _ -> []
      end

    Enum.sort(scope.tables) ++ [{"user_id_overrides", nil}] ++ dist
  end

  defp table(table, filter, scope, hex, db, on) do
    using = "env_id = toUUID('#{scope.env_id}')" <> if(filter, do: " AND (#{filter})", else: "")

    [
      "CREATE ROW POLICY IF NOT EXISTS ket_shr_#{hex} #{on} ON #{db}.#{table} USING #{using} " <>
        "TO ket_shrd_#{hex}, ket_shri_#{hex}",
      "GRANT #{on} SELECT ON #{db}.#{table} TO ket_shrd_#{hex}, ket_shri_#{hex}"
    ]
  end

  @doc "Drops the scopes of this database that are not in `keep` (hexes); returns how many."
  @spec sweep([String.t()], keyword) :: {:ok, non_neg_integer} | {:error, Ket.Error.t()}
  def sweep(keep, opts) do
    conn = CH.conn(Keyword.get(opts, :conn, :write))
    db = Keyword.fetch!(opts, :database)
    on = Editor.cluster_vars(db, opts[:cluster])["on_cluster"]

    # users are the server's, policies name their database: another Ket on this server keeps its own
    sql =
      "SELECT DISTINCT short_name, table FROM system.row_policies WHERE database = {db:String} " <>
        "AND startsWith(short_name, 'ket_shr_')"

    with {:ok, rows} <- Editor.rows(conn, sql, %{"db" => db}) do
      gone =
        rows
        |> Enum.group_by(fn [name, _] -> Scope.parse(name) end, fn [_, table] -> table end)
        |> Map.drop([nil | keep])

      Enum.reduce_while(gone, {:ok, 0}, fn {hex, tables}, {:ok, n} ->
        :persistent_term.erase({__MODULE__, db, hex})
        conn |> Editor.run_all(drop_sql(hex, tables, db, on)) |> dropped(n)
      end)
    end
  end

  defp dropped(:ok, n), do: {:cont, {:ok, n + 1}}
  defp dropped(error, _n), do: {:halt, error}

  defp drop_sql(hex, tables, db, on) do
    [
      "DROP USER IF EXISTS ket_shr_#{hex}, ket_shri_#{hex} #{on}",
      "DROP DATABASE IF EXISTS ket_shr_#{hex} #{on} SYNC",
      "DROP USER IF EXISTS ket_shrd_#{hex} #{on}",
      "DROP ROW POLICY IF EXISTS ket_shr_#{hex} ON #{Enum.map_join(tables, ", ", &"#{db}.#{&1}")} #{on}"
    ]
  end

  @doc "Forgets this node's ready mark (the server lost the users)."
  def forget(scope, opts) do
    :persistent_term.erase({__MODULE__, opts[:database], Scope.hex(scope, @version)})
    :ok
  end
end
