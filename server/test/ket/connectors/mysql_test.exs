defmodule Ket.Connectors.MySQLTest do
  # The mysql connector against an Elixir MySQL wire fake (03 §12.2, Milestone B ruling: no container): auth, the
  # binary protocol and cursors, read-only transactions, the statement timeout, errors, connectors.test.
  use Ket.RepoCase, async: false

  alias Ket.{Connectors, Ops}
  alias Ket.Test.{ConnectorsFixture, FakeMySQL}

  @rows for i <- 1..30,
            do: [
              i,
              if(rem(i, 2) == 0, do: "pro", else: "free"),
              Decimal.new("12.50"),
              %{"a" => i}
            ]

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())
    my = FakeMySQL.start(username: "app", password: "pw", handler: &handler/2)
    on_exit(fn -> FakeMySQL.stop(my) end)

    {:ok, _} =
      Ops.run("connectors.create", c.admin, %{
        project_id: c.project,
        name: "orders",
        kind: "mysql"
      })

    Map.put(c, :my, my)
  end

  defp handler("SELECT id, plan, amount, data FROM accounts ORDER BY id", []),
    do: {:rows, ~w(id plan amount data), @rows}

  defp handler("SELECT id, plan FROM accounts WHERE id = ?", [id]),
    do: {:rows, ~w(id plan), for([i, p | _] <- @rows, i == id, do: [i, p])}

  defp handler("SELECT ? AS v, ? AS n, ? AS f, ? AS b", params),
    do: {:rows, ~w(v n f b), [params]}

  defp handler("INSERT INTO accounts (plan) VALUES (?)", [_]), do: {:ok, 1, 31}
  defp handler("SELECT * FROM nope", _), do: {:error, 1146, "Table 'app.nope' doesn't exist"}
  defp handler("SELECT 1", _), do: {:rows, ["1"], [[1]]}
  defp handler(_sql, _params), do: {:error, 1064, "You have an error in your SQL syntax"}

  defp configure(c, params \\ %{}) do
    Ops.run(
      "connectors.configure",
      c.admin,
      Map.merge(
        %{
          env_id: c.env,
          id: "orders",
          url: "mysql://app:pw@127.0.0.1:#{c.my.port}/app"
        },
        params
      )
    )
  end

  defp sql(c, sql, params \\ [], opts \\ []),
    do:
      Connectors.query(
        %{org_id: c.org, project_id: c.project, env_id: c.env},
        "orders",
        "sql.query",
        %{"sql" => sql, "params" => params},
        opts
      )

  test "rows are objects; SELECTs stream through a read-only transaction and a cursor", c do
    assert {:ok, %{settings: %{"host" => "127.0.0.1", "database" => "app"}, username: "app"}} =
             configure(c)

    assert {:ok, %{columns: ~w(id plan), rows: [%{"id" => 2, "plan" => "pro"}], rowCount: 1}} =
             sql(c, "SELECT id, plan FROM accounts WHERE id = ?", [2])

    assert {:ok, %{rows: rows, rowCount: 10, truncated: true, command: "select"}} =
             sql(c, "SELECT id, plan, amount, data FROM accounts ORDER BY id", [], max_rows: 10)

    assert Enum.map(rows, & &1["id"]) == Enum.to_list(1..10)
    assert hd(rows) == %{"id" => 1, "plan" => "free", "amount" => "12.50", "data" => %{"a" => 1}}

    assert {:ok, %{rowCount: 30, truncated: false}} =
             sql(c, "SELECT id, plan, amount, data FROM accounts ORDER BY id")

    # params: strings, integers, floats and bytes
    assert {:ok, %{rows: [%{"v" => "x", "n" => 5, "f" => 1.5, "b" => %{"$base64" => "/wA="}}]}} =
             sql(c, "SELECT ? AS v, ? AS n, ? AS f, ? AS b", ["x", 5, 1.5, %{"$base64" => "/wA="}])

    log = FakeMySQL.statements(c.my)

    # read-only session (read_only config), then per call: timeout, READ ONLY transaction, statement, rollback
    assert {:query, "SET SESSION TRANSACTION READ ONLY", []} in log

    seq =
      for {:query, s, _} <- log, s not in ["SET SESSION TRANSACTION READ ONLY"], do: s

    assert Enum.take(seq, 4) == [
             "SET SESSION max_execution_time = 2000",
             "START TRANSACTION READ ONLY",
             "SELECT id, plan FROM accounts WHERE id = ?",
             "ROLLBACK"
           ]

    refute "COMMIT" in seq
  end

  test "writes need a read_write config and write access; reads stay read-only", c do
    {:ok, _} = configure(c)

    assert {:error, %{code: :forbidden, details: %{reason: "read_only"}}} =
             sql(c, "INSERT INTO accounts (plan) VALUES (?)", ["x"], access: :write)

    assert {:error, %{code: :forbidden, message: "read-only access: " <> _}} =
             sql(c, "INSERT INTO accounts (plan) VALUES (?)", ["x"])

    {:ok, _} = configure(c, %{mode: "read_write"})

    assert {:error, %{code: :forbidden}} = sql(c, "INSERT INTO accounts (plan) VALUES (?)", ["x"])

    assert {:ok, %{command: "insert", rowCount: 1, lastInsertId: 31}} =
             sql(c, "INSERT INTO accounts (plan) VALUES (?)", ["x"], access: :write)

    seq = for {:query, s, _} <- FakeMySQL.statements(c.my), do: s
    i = Enum.find_index(seq, &(&1 == "START TRANSACTION"))

    assert Enum.slice(seq, i, 3) == [
             "START TRANSACTION",
             "INSERT INTO accounts (plan) VALUES (?)",
             "COMMIT"
           ]
  end

  test "statement timeout, SQL errors and the MariaDB flavor", c do
    {:ok, _} = configure(c, %{statement_timeout_ms: 50})
    assert {:error, %{code: :deadline_exceeded}} = sql(c, "SELECT SLEEP(5)")

    assert {:error, %{code: :connector_error, details: %{mysql_code: 1146}}} =
             sql(c, "SELECT * FROM nope")

    assert {:error, %{code: :invalid_input}} =
             Connectors.query(
               %{org_id: c.org, project_id: c.project, env_id: c.env},
               "orders",
               "find",
               %{}
             )

    {:ok, _} =
      configure(c, %{
        url: "mariadb://app:pw@127.0.0.1:#{c.my.port}/app",
        statement_timeout_ms: 1500
      })

    assert {:ok, _} = sql(c, "SELECT 1")
    assert {:query, "SET SESSION max_statement_time = 1.5", []} in FakeMySQL.statements(c.my)
  end

  test "connectors.test and the Op", c do
    {:ok, _} = configure(c)

    assert {:ok, %{ok: true, status: "ok"}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "orders"})

    assert {:ok, %{result: %{rows: [%{"id" => 1, "plan" => "free"}]}}} =
             Ops.run("connectors.query", c.admin, %{
               env_id: c.env,
               id: "orders",
               kind_op: "sql.query",
               payload: %{"sql" => "SELECT id, plan FROM accounts WHERE id = ?", "params" => [1]}
             })

    {:ok, _} = configure(c, %{url: "mysql://app:wrong-PW-77@127.0.0.1:#{c.my.port}/app"})

    assert {:ok, %{ok: false, status: "failing", error: error}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "orders"})

    assert error =~ "Access denied"
    refute error =~ "wrong-PW-77"
  end

  test "settings are validated", c do
    set = fn settings, creds ->
      Ops.run("connectors.configure", c.admin, %{
        env_id: c.env,
        id: "orders",
        settings: settings,
        credentials: creds
      })
    end

    assert {:error, %{code: :invalid_input, message: "credentials.username is required"}} =
             set.(%{"host" => "127.0.0.1"}, %{})

    assert {:error, %{code: :invalid_input, message: "settings.flavor" <> _}} =
             set.(%{"host" => "127.0.0.1", "flavor" => "oracle"}, %{"username" => "u"})

    assert {:error, %{code: :invalid_input}} =
             configure(c, %{url: "postgres://app:pw@127.0.0.1/app"})
  end
end
