defmodule Ket.Connectors.PostgresTest do
  # The postgres connector against the dev-deps Postgres, in a database of its own (03 §12.2): read-only
  # enforcement, params and result types, caps, timeouts, errors and connectors.test. Not async (app env, pools).
  use Ket.RepoCase, async: false

  alias Ket.{Connectors, Ops}
  alias Ket.Test.ConnectorsFixture

  setup do
    c = ConnectorsFixture.tenancy()
    pg = ConnectorsFixture.pg_db()
    # on_exit runs in reverse: pools stop before the database is dropped
    on_exit(fn -> ConnectorsFixture.drop_pg(pg) end)
    on_exit(ConnectorsFixture.allow_hosts())

    Postgrex.query!(
      pg.admin,
      """
      CREATE TABLE accounts (
        id integer PRIMARY KEY, plan text, uid uuid, amount numeric(10,2), seen timestamptz, data jsonb,
        blob bytea, tags text[]
      )
      """,
      []
    )

    Postgrex.query!(
      pg.admin,
      """
      INSERT INTO accounts
      SELECT g, CASE WHEN g % 2 = 0 THEN 'pro' ELSE 'free' END, '0190a4e6-57a1-7b4e-9c4a-1d2e3f405162',
        12.5, '2026-03-01T10:00:00Z', '{"a": 1}', '\\xff00', ARRAY['x', 'y']
      FROM generate_series(1, 30) g
      """,
      []
    )

    {:ok, _} =
      Ops.run("connectors.create", c.admin, %{
        project_id: c.project,
        name: "main",
        kind: "postgres"
      })

    Map.put(c, :pg, pg)
  end

  defp configure(c, params \\ %{}) do
    Ops.run(
      "connectors.configure",
      c.admin,
      Map.merge(
        %{
          env_id: c.env,
          id: "main",
          settings: %{
            "host" => ConnectorsFixture.pg_host(),
            "port" => 15_432,
            "database" => c.pg.database
          },
          credentials: %{"username" => "ket", "password" => "ket"}
        },
        params
      )
    )
  end

  defp sql(c, sql, params \\ [], opts \\ []),
    do:
      Connectors.query(
        %{org_id: c.org, project_id: c.project, env_id: c.env},
        "main",
        "sql.query",
        %{"sql" => sql, "params" => params},
        opts
      )

  test "rows are objects with JSON-safe values; params are cast by type", c do
    {:ok, _} = configure(c)

    assert {:ok, %{columns: cols, rows: [row], rowCount: 1, truncated: false, command: "select"}} =
             sql(c, "SELECT * FROM accounts WHERE id = $1 AND uid = $2 AND seen < $3", [
               2,
               "0190a4e6-57a1-7b4e-9c4a-1d2e3f405162",
               "2026-03-02T00:00:00Z"
             ])

    assert cols == ~w(id plan uid amount seen data blob tags)

    assert row == %{
             "id" => 2,
             "plan" => "pro",
             "uid" => "0190a4e6-57a1-7b4e-9c4a-1d2e3f405162",
             "amount" => "12.50",
             "seen" => "2026-03-01T10:00:00.000000Z",
             "data" => %{"a" => 1},
             "blob" => %{"$base64" => "/wA="},
             "tags" => ["x", "y"]
           }

    assert {:ok, %{rows: [%{"n" => 15}]}} =
             sql(c, "SELECT count(*)::int AS n FROM accounts WHERE amount = $1 AND plan = $2", [
               "12.5",
               "pro"
             ])

    assert {:error, %{code: :invalid_input}} = sql(c, "SELECT $1::int", [])
    assert {:error, %{code: :invalid_input}} = sql(c, "SELECT $1::uuid", ["not-a-uuid"])
  end

  test "max_rows and the default cap truncate", c do
    {:ok, _} = configure(c)

    assert {:ok, %{rows: rows, rowCount: 10, truncated: true}} =
             sql(c, "SELECT id FROM accounts ORDER BY id", [], max_rows: 10)

    assert Enum.map(rows, & &1["id"]) == Enum.to_list(1..10)
    assert {:ok, %{rowCount: 30, truncated: false}} = sql(c, "SELECT id FROM accounts")
    assert {:error, %{code: :invalid_input}} = sql(c, "SELECT 1", [], max_rows: 10_001)
  end

  test "read access is read-only, even on a read_write config", c do
    {:ok, _} = configure(c)

    assert {:error, %{code: :forbidden, details: %{reason: "read_only"}}} =
             sql(c, "UPDATE accounts SET plan = 'x'", [], access: :write)

    assert {:error, %{code: :forbidden, message: "read-only access: " <> _}} =
             sql(c, "UPDATE accounts SET plan = 'x'")

    {:ok, _} = configure(c, %{mode: "read_write"})

    assert {:error, %{code: :forbidden}} = sql(c, "DELETE FROM accounts")

    # a read query's session changes are rolled back with it
    assert {:ok, _} = sql(c, "SELECT set_config('statement_timeout', '0', false)")

    assert {:ok, %{command: "update", rowCount: 30}} =
             sql(c, "UPDATE accounts SET plan = 'team'", [], access: :write)

    assert {:ok, %{rows: [%{"plan" => "team"}]}} =
             sql(c, "SELECT plan FROM accounts WHERE id = $1", [1])

    assert {:ok, %{command: "insert", rowCount: 1, rows: [%{"id" => 99}]}} =
             sql(c, "INSERT INTO accounts (id) VALUES ($1) RETURNING id", [99], access: :write)
  end

  test "statement timeout and SQL errors", c do
    {:ok, _} = configure(c, %{statement_timeout_ms: 100})
    assert {:error, %{code: :deadline_exceeded}} = sql(c, "SELECT pg_sleep(2)")

    assert {:error, %{code: :connector_error, details: %{pg_code: "undefined_table"}}} =
             sql(c, "SELECT * FROM nope")

    assert {:error, %{code: :connector_error, details: %{pg_code: "syntax_error"}}} =
             sql(c, "SELEC 1")

    # the caller's deadline bounds it too
    deadline = System.monotonic_time(:millisecond) - 1

    assert {:error, %{code: :deadline_exceeded}} =
             sql(c, "SELECT 1", [], deadline_mono_ms: deadline)

    assert {:error, %{code: :invalid_input}} =
             Connectors.query(
               %{org_id: c.org, project_id: c.project, env_id: c.env},
               "main",
               "get",
               %{}
             )
  end

  test "connectors.test records ok and failing", c do
    {:ok, _} = configure(c)

    assert {:ok, %{ok: true, status: "ok", latency_ms: ms}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "main"})

    assert is_integer(ms)
    {:ok, _} = configure(c, %{credentials: %{"username" => "ket", "password" => "wrong-PW-77"}})

    assert {:ok, %{ok: false, status: "failing", error: error}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "main"})

    assert error =~ "password authentication failed"
    refute error =~ "wrong-PW-77"

    {:ok, _} =
      configure(c, %{
        settings: %{
          "host" => ConnectorsFixture.pg_host(),
          "port" => 15_432,
          "database" => "nope_db"
        },
        credentials: %{"username" => "ket", "password" => "ket"}
      })

    assert {:ok, %{ok: false, error: error}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "main"})

    assert error =~ "nope_db"
  end

  test "a pool queue drop is busy, not a connect failure", c do
    {:ok, conn} =
      Postgrex.start_link(
        hostname: ConnectorsFixture.pg_host(),
        port: 15_432,
        username: "ket",
        password: "ket",
        database: c.pg.database,
        pool_size: 1,
        queue_target: 1,
        queue_interval: 10
      )

    me = self()

    # The holder's own checkout can be dropped by the 1 ms queue target while the pool is
    # still connecting; retry it so only the query under test sees the queue drop.
    hold = fn hold ->
      try do
        Postgrex.transaction(conn, fn t ->
          send(me, :holding)
          Postgrex.query!(t, "SELECT pg_sleep(2)", [])
        end)
      rescue
        DBConnection.ConnectionError -> hold.(hold)
      end
    end

    holder = Task.async(fn -> hold.(hold) end)

    assert_receive :holding, 5_000
    opts = %{access: :read, timeout: 10_000, max_rows: 10, statement_timeout_ms: 10_000}

    assert {:error, {:busy, %{code: :rate_limited, details: %{reason: "connector_busy"}}}} =
             Connectors.Postgres.query(conn, "sql.query", %{"sql" => "SELECT 1"}, opts)

    Task.await(holder, 10_000)
  end

  test "connectors.query through the Op returns the SqlResult", c do
    {:ok, _} = configure(c)

    assert {:ok, %{result: %{rows: [%{"plan" => "free"}], columns: ["plan"]}}} =
             Ops.run("connectors.query", c.admin, %{
               env_id: c.env,
               id: "main",
               kind_op: "sql.query",
               payload: %{"sql" => "SELECT plan FROM accounts WHERE id = $1", "params" => [1]}
             })
  end
end
