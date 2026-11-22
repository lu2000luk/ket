defmodule Ket.Connectors.ClickHouseTest do
  # The clickhouse connector against the dev-deps ClickHouse (HTTP 18123), in a database of its own (03 §12.2):
  # placeholders, streamed rows and caps, readonly=1 reads, writes, max_execution_time, connectors.test.
  use Ket.RepoCase, async: false

  alias Ket.{Connectors, Ops}
  alias Ket.Test.ConnectorsFixture

  @conn [hostname: ConnectorsFixture.pg_host(), port: 18_123, username: "ket", password: "ket"]

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())
    db = "ket_cnn_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    {:ok, ch} = Ch.start_link(@conn)

    for sql <- [
          "CREATE DATABASE #{db}",
          "CREATE TABLE #{db}.events (id UInt32, plan String, amount Decimal(10, 2), at DateTime('UTC')) ENGINE = MergeTree ORDER BY id",
          "INSERT INTO #{db}.events SELECT number + 1, if(number % 2 = 1, 'pro', 'free'), 12.5, toDateTime('2026-03-01 10:00:00', 'UTC') FROM numbers(30)"
        ],
        do: Ch.query!(ch, sql)

    GenServer.stop(ch)

    on_exit(fn ->
      {:ok, ch} = Ch.start_link(@conn)
      Ch.query!(ch, "DROP DATABASE IF EXISTS #{db}")
      GenServer.stop(ch)
    end)

    {:ok, _} =
      Ops.run("connectors.create", c.admin, %{
        project_id: c.project,
        name: "olap",
        kind: "clickhouse"
      })

    Map.put(c, :db, db)
  end

  defp configure(c, params \\ %{}) do
    Ops.run(
      "connectors.configure",
      c.admin,
      Map.merge(
        %{
          env_id: c.env,
          id: "olap",
          url: "clickhouse://ket:ket@#{ConnectorsFixture.pg_host()}:18123/#{c.db}"
        },
        params
      )
    )
  end

  defp sql(c, sql, params \\ [], opts \\ []),
    do:
      Connectors.query(
        %{org_id: c.org, project_id: c.project, env_id: c.env},
        "olap",
        "sql.query",
        %{"sql" => sql, "params" => params},
        opts
      )

  test "rows are objects; named and positional placeholders", c do
    assert {:ok,
            %{settings: %{"database" => db, "tls" => %{"mode" => "disable"}}, username: "ket"}} =
             configure(c)

    assert db == c.db

    assert {:ok,
            %{
              columns: ~w(id plan amount at),
              rows: [row],
              rowCount: 1,
              truncated: false,
              command: "select"
            }} =
             sql(
               c,
               "SELECT id, plan, amount, at FROM events WHERE id = {id:UInt32} AND plan = {plan:String}",
               %{
                 "id" => 2,
                 "plan" => "pro"
               }
             )

    assert row == %{"id" => 2, "plan" => "pro", "amount" => 12.5, "at" => "2026-03-01 10:00:00"}

    assert {:ok, %{rows: [%{"n" => 15}]}} =
             sql(c, "SELECT count() AS n FROM events WHERE plan = {$0:String}", ["free"])

    assert {:ok, %{rows: [%{"database" => ^db}]}} = sql(c, "SELECT currentDatabase() AS database")
  end

  test "results stream and are cut at max_rows", c do
    {:ok, _} = configure(c)

    assert {:ok, %{rows: rows, rowCount: 10, truncated: true}} =
             sql(c, "SELECT toUInt32(number) AS n FROM system.numbers LIMIT 1000000", [],
               max_rows: 10
             )

    assert Enum.map(rows, & &1["n"]) == Enum.to_list(0..9)
    assert {:ok, %{rowCount: 30, truncated: false}} = sql(c, "SELECT id FROM events")
    # the pool recovers from the connection closed to stop the stream
    assert {:ok, %{rowCount: 1}} = sql(c, "SELECT 1 AS one")

    # one row past 4 MiB stops the stream before the whole line is buffered
    assert {:ok, %{rows: [], truncated: true}} =
             sql(c, "SELECT groupArray(number) AS a FROM numbers(3000000)")

    # reads the prefix check does not know are streamed too
    assert {:ok, %{rows: [%{"one" => 1}]}} = sql(c, "SELECT 1 AS one; -- trailing")
  end

  test "reads run with readonly=1; writes need read_write and write access", c do
    {:ok, _} = configure(c)

    assert {:error, %{code: :forbidden}} =
             sql(c, "INSERT INTO events (id, plan) VALUES ({id:UInt32}, 'x')", %{"id" => 99})

    assert {:error, %{code: :forbidden, details: %{reason: "read_only"}}} =
             sql(c, "INSERT INTO events (id, plan) VALUES (99, 'x')", [], access: :write)

    {:ok, _} = configure(c, %{mode: "read_write"})

    assert {:error, %{code: :forbidden}} =
             sql(c, "INSERT INTO events (id, plan) VALUES (99, 'x')")

    assert {:ok, %{command: "insert", rowCount: 1}} =
             sql(
               c,
               "INSERT INTO events (id, plan) VALUES ({id:UInt32}, {plan:String})",
               %{"id" => 99, "plan" => "x"},
               access: :write
             )

    assert {:ok, %{rows: [%{"plan" => "x"}]}} = sql(c, "SELECT plan FROM events WHERE id = 99")
  end

  test "max_execution_time, errors and connectors.test", c do
    {:ok, _} = configure(c, %{statement_timeout_ms: 1000})

    assert {:error, %{code: :deadline_exceeded}} =
             sql(c, "SELECT sum(number) FROM numbers(100000000000)")

    assert {:error, %{code: :connector_error, details: %{ch_code: 60}}} =
             sql(c, "SELECT * FROM nope")

    assert {:error, %{code: :connector_error, details: %{ch_code: 62}}} = sql(c, "SELEC 1")

    assert {:ok, %{ok: true, status: "ok"}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "olap"})

    {:ok, _} =
      configure(c, %{
        url: "clickhouse://ket:wrong-PW-31@#{ConnectorsFixture.pg_host()}:18123/#{c.db}"
      })

    assert {:ok, %{ok: false, status: "failing", error: error}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "olap"})

    refute error =~ "wrong-PW-31"
  end
end
