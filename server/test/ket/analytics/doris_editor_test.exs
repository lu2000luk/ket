defmodule Ket.Analytics.DorisEditorTest do
  # The SQL editor on Doris (02 §10.7.4, 11 §4.4, §7.4; #197) against the fake MySQL-protocol FE (R-25: no Doris
  # container): the per-env DDL (views, users, row policies, caps) and its golden, the template-version rebuild,
  # drop, and the query path as the env user (KetQL rewritten to Doris, raw `doris` SQL as written).
  use ExUnit.Case, async: false
  # writes the editor golden: `mix ket.golden.update` must run it or it prunes it
  @moduletag :golden

  alias Ket.Analytics.Doris
  alias Ket.Analytics.Doris.Editor
  alias Ket.Analytics.Error, as: AError
  alias Ket.Analytics.Result
  alias Ket.Query.Executor
  alias Ket.Test.{FakeMySQL, Golden}

  @env "00000000-0000-0000-0000-0000000000e1"
  @hex "000000000000000000000000000000e1"
  @secret String.duplicate("s", 32)

  setup do
    pw = Editor.password(@secret, @env)
    {:ok, version} = Agent.start_link(fn -> nil end)

    fe =
      FakeMySQL.start(
        users: %{"ket_sql_#{@hex}" => pw},
        handler: fn sql, _ -> answer(version, sql) end
      )

    admin =
      start_supervised!(
        {MyXQL,
         [hostname: "127.0.0.1", port: fe.port, username: "app", password: "pw", pool_size: 1]},
        id: make_ref()
      )

    on_exit(fn -> FakeMySQL.stop(fe) end)

    conn = %{
      sql: admin,
      http: %{url: "http://127.0.0.1:1", database: "ket"},
      mysql: [hostname: "127.0.0.1", port: fe.port]
    }

    # a database name per test: the ready mark is per node, database and env
    db = "ked_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    %{fe: fe, conn: conn, db: db, pw: pw, version: version}
  end

  defp answer(version, sql) do
    cond do
      sql =~ "FROM ked_" and sql =~ "ket_editor_envs WHERE" ->
        {:rows, ["version"], Agent.get(version, &if(&1, do: [[&1]], else: []))}

      m =
          Regex.run(
            ~r/INSERT INTO \w+\.ket_editor_envs \(env_hex, version\) VALUES \('\w+', '(\w+)'\)/,
            sql
          ) ->
        Agent.update(version, fn _ -> List.last(m) end)
        {:ok, 1, 0}

      sql =~ ~r/\ASELECT/ ->
        {:rows, ["event", "n"], [["signup", 3]]}

      true ->
        {:ok, 0, 0}
    end
  end

  defp queries(fe), do: for({:query, sql, _} <- FakeMySQL.statements(fe), do: sql)

  defp ensure(ctx, opts \\ []),
    do: Editor.ensure(@env, [conn: ctx.conn, database: ctx.db, secret: @secret] ++ opts)

  test "ensure sets up the env's views, users, caps and a row policy per base table for both users",
       ctx do
    assert {:ok, creds} = ensure(ctx)
    assert creds == [username: "ket_sql_#{@hex}", password: ctx.pw, database: "ket_sql_#{@hex}"]

    sqls = queries(ctx.fe)
    assert "CREATE DATABASE IF NOT EXISTS ket_sql_#{@hex}" in sqls
    assert "CREATE USER IF NOT EXISTS 'ket_sql_#{@hex}'@'%' IDENTIFIED BY '#{ctx.pw}'" in sqls
    assert "GRANT SELECT_PRIV ON ket_sql_#{@hex}.* TO 'ket_sql_#{@hex}'@'%'" in sqls
    assert "SET PROPERTY FOR 'ket_sqlx_#{@hex}' 'query_timeout' = '1800'" in sqls

    assert Enum.count(
             sqls,
             &(&1 =~ ~r/\ACREATE WORKLOAD GROUP IF NOT EXISTS ket_sql(_export)?\b/)
           ) == 2

    policies = Enum.filter(sqls, &String.starts_with?(&1, "CREATE ROW POLICY"))
    assert length(policies) == 46
    assert Enum.all?(policies, &(&1 =~ "AS RESTRICTIVE" and &1 =~ "USING (env_id = '#{@env}')"))

    # no grant on a base table; every view that reads one filters the env literally
    refute Enum.any?(sqls, &(&1 =~ ~r/\AGRANT .* ON #{ctx.db}\./))
    views = Enum.filter(sqls, &String.starts_with?(&1, "CREATE VIEW"))
    assert length(views) == 24

    for v <- views, v =~ "FROM #{ctx.db}.", do: assert(v =~ "env_id = '#{@env}'", v)

    assert List.last(sqls) =~ "INSERT INTO #{ctx.db}.ket_editor_envs"
  end

  test "the rendered setup statements match the golden" do
    text = Enum.join(Editor.statements(@env, database: "ket"), ";\n\n") <> ";\n"
    Golden.text!("doris", "editor", "env.sql", text)
  end

  test "a second ensure is cached; another template version rebuilds the view database", ctx do
    assert {:ok, _} = ensure(ctx)
    n = length(queries(ctx.fe))
    assert {:ok, _} = ensure(ctx)
    assert length(queries(ctx.fe)) == n

    Editor.forget(@env, database: ctx.db)
    Agent.update(ctx.version, fn _ -> "old" end)
    assert {:ok, _} = ensure(ctx)
    assert "DROP DATABASE IF EXISTS ket_sql_#{@hex} FORCE" in Enum.drop(queries(ctx.fe), n)
  end

  test "the export user and the facade", ctx do
    assert {:ok, [username: "ket_sqlx_" <> @hex, password: _, database: _]} =
             ensure(ctx, export: true)

    assert {:ok, _} =
             Ket.Analytics.with_backend(:doris, fn ->
               Ket.Analytics.editor_ensure(@env,
                 conn: ctx.conn,
                 database: ctx.db,
                 secret: @secret
               )
             end)
  end

  test "drop removes policies, users, the view database and the bookkeeping row", ctx do
    assert :ok = Editor.drop(@env, conn: ctx.conn, database: ctx.db)
    sqls = queries(ctx.fe)
    assert Enum.count(sqls, &String.starts_with?(&1, "DROP ROW POLICY IF EXISTS")) == 46
    assert "DROP USER IF EXISTS 'ket_sqlx_#{@hex}'@'%'" in sqls
    assert "DROP DATABASE IF EXISTS ket_sql_#{@hex} FORCE" in sqls
    assert "DELETE FROM #{ctx.db}.ket_editor_envs WHERE env_hex = '#{@hex}'" in sqls
  end

  test "bad input: an invalid env or database, a missing secret", ctx do
    assert {:error, %Ket.Error{code: :invalid_input}} =
             Editor.ensure("nope", conn: ctx.conn, database: ctx.db, secret: @secret)

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Editor.ensure(@env, conn: ctx.conn, database: "a;b", secret: @secret)

    assert {:error, %Ket.Error{code: :unavailable}} =
             Editor.ensure(@env, conn: ctx.conn, database: ctx.db)
  end

  test "the query path runs as the env user: KetQL rewritten, raw doris as written, JSONCompact body",
       ctx do
    {:ok, creds} = ensure(ctx)
    user = creds[:username]
    opts = [conn: ctx.conn, format: "JSONCompact"] ++ creds

    sql =
      "SELECT * FROM (\nSELECT toString(event) AS event, count() AS n FROM events GROUP BY event\n) LIMIT 11"

    assert {:ok, %Result{rows: body}} = Doris.query({sql, %{}}, opts)

    assert %{
             "meta" => [%{"name" => "event"}, %{"name" => "n"}],
             "data" => [["signup", 3]],
             "rows" => 1
           } =
             body |> IO.iodata_to_binary() |> Jason.decode!()

    assert {:ok, _} = Doris.query({sql, %{}}, [raw: true] ++ opts)

    [_tz, ketql, raw] =
      for s <- FakeMySQL.statements_by(ctx.fe, user),
          s =~ ~r/\A(SET time_zone|SELECT)/,
          uniq: true,
          do: s

    assert ketql =~ "cast(event AS STRING) AS event, count(*) AS n"
    assert ketql =~ ") AS _ket_d1 LIMIT 11"
    assert raw =~ "SELECT toString(event) AS event, count() AS n FROM events"
    assert raw =~ ") AS _ket_d1 LIMIT 11"
    # the admin login ran none of it
    refute Enum.any?(FakeMySQL.statements_by(ctx.fe, "app"), &(&1 =~ "FROM events GROUP BY"))
  end

  test "a statement left with a ClickHouse function is refused before it is sent", ctx do
    n = length(queries(ctx.fe))

    assert {:error,
            %AError{code: "capability_missing", message: "no Doris equivalent for arrayFold"}} =
             Doris.query({"SELECT arrayFold((a, x) -> a, evs, 0) FROM t", %{}}, conn: ctx.conn)

    assert length(queries(ctx.fe)) == n

    assert %Ket.Error{code: :capability_missing, status: 501} =
             Executor.map_error(%AError{
               kind: :failed,
               code: "capability_missing",
               message: "x"
             })
  end
end
