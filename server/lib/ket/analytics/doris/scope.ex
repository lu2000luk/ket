defmodule Ket.Analytics.Doris.Scope do
  @moduledoc """
  A share's scope on Doris (`Ket.Analytics.Scope`, 21 §9.1), built like the SQL editor's environment
  (`Ket.Analytics.Doris.Editor`): the user `ket_shr_<hex>` may read the views of the database `ket_shr_<hex>`, the
  user `ket_shri_<hex>` the base tables, and both have a RESTRICTIVE row policy `env_id = '<env>' AND <filter>` on
  every readable table. Policies exist before the grants and go after the users.
  """
  alias Ket.Analytics.Doris
  alias Ket.Analytics.Doris.{Editor, Migrator}
  alias Ket.Analytics.Scope

  @path Path.expand("../../../../priv/doris/sql_views/env.sql", __DIR__)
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
    conn = Doris.conn(Keyword.get(opts, :conn, :write)).sql

    with :ok <- Editor.run_all(conn, statements(scope, hex, pw, opts)) do
      :persistent_term.put(key, true)
      {:ok, creds}
    end
  end

  @doc false
  # every statement in order, for the DDL goldens
  def statements(scope, hex, pw, opts) do
    db = Keyword.fetch!(opts, :database)
    {reader, login} = {"ket_shri_" <> hex, "ket_shr_" <> hex}
    tables = Enum.sort(scope.tables) ++ [{"user_overrides_map", nil}]
    views = Scope.views(@template, Map.keys(scope.tables))
    vars = %{"database" => db, "env_id" => scope.env_id}

    [
      Editor.shared_statements(db),
      "CREATE DATABASE IF NOT EXISTS #{login}",
      for({_, sql} <- views, do: sql |> Scope.rename(hex) |> Migrator.render(vars)),
      for(u <- [login, reader], do: user(u, pw)),
      for(
        {table, filter} <- tables,
        u <- [login, reader],
        do: policy(u, table, filter, scope, db)
      ),
      for({table, _} <- tables, do: "GRANT SELECT_PRIV ON #{db}.#{table} TO '#{reader}'@'%'"),
      for(v <- Scope.readable(views), do: "GRANT SELECT_PRIV ON #{login}.#{v} TO '#{login}'@'%'")
    ]
    |> List.flatten()
  end

  defp user(u, pw) do
    [
      "CREATE USER IF NOT EXISTS '#{u}'@'%' IDENTIFIED BY '#{pw}'",
      "GRANT USAGE_PRIV ON WORKLOAD GROUP 'ket_sql' TO '#{u}'@'%'",
      "SET PROPERTY FOR '#{u}' 'default_workload_group' = 'ket_sql'",
      "SET PROPERTY FOR '#{u}' 'max_user_connections' = '64'",
      "SET PROPERTY FOR '#{u}' 'query_timeout' = '60'"
    ]
  end

  defp policy(user, table, filter, scope, db) do
    using = "env_id = '#{scope.env_id}'" <> if(filter, do: " AND (#{filter})", else: "")

    "CREATE ROW POLICY IF NOT EXISTS #{user} ON #{db}.#{table} AS RESTRICTIVE TO #{user} USING (#{using})"
  end

  @doc "Drops the scopes of this database that are not in `keep` (hexes); returns how many."
  @spec sweep([String.t()], keyword) :: {:ok, non_neg_integer} | {:error, Ket.Error.t()}
  def sweep(keep, opts) do
    conn = Doris.conn(Keyword.get(opts, :conn, :write)).sql
    db = Keyword.fetch!(opts, :database)

    # PolicyName, CatalogName, DbName, TableName, ...
    with {:ok, rows} <- Editor.query(conn, "SHOW ROW POLICY") do
      gone =
        for [name, _catalog, ^db, table | _] <- rows, hex = Scope.parse(name), hex not in keep do
          {hex, {name, table}}
        end
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      Enum.reduce_while(gone, {:ok, 0}, fn {hex, policies}, {:ok, n} ->
        :persistent_term.erase({__MODULE__, db, hex})
        conn |> Editor.run_all(drop_sql(hex, policies, db)) |> dropped(n)
      end)
    end
  end

  defp dropped(:ok, n), do: {:cont, {:ok, n + 1}}
  defp dropped(error, _n), do: {:halt, error}

  @doc false
  def drop_sql(hex, policies, db) do
    [
      "DROP USER IF EXISTS 'ket_shr_#{hex}'@'%'",
      "DROP USER IF EXISTS 'ket_shri_#{hex}'@'%'",
      "DROP DATABASE IF EXISTS ket_shr_#{hex} FORCE"
      | for({name, table} <- policies, do: "DROP ROW POLICY IF EXISTS #{name} ON #{db}.#{table}")
    ]
  end

  @doc "Forgets this node's ready mark (the server lost the users)."
  def forget(scope, opts) do
    :persistent_term.erase({__MODULE__, opts[:database], Scope.hex(scope, @version)})
    :ok
  end
end
