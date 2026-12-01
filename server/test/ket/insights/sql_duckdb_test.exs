defmodule Ket.Insights.SQLDuckDBTest do
  # The SQL editor's environment boundary on DuckDB (11 §4.4, #194): DuckDB has no users or row policies, so every
  # editor statement is checked on DuckDB's own parse tree. The attacks of the ClickHouse pentest
  # (sql_pentest_test.exs) that DuckDB can express run as env A through `Ket.Insights.SQL.run/2`, in both dialects,
  # and must be refused or return env A rows only. Env B values carry the marker `zzb`, and env B's UUID is one too:
  # nothing env A gets back, rows or error text, may contain one.
  use Ket.AnalyticsCase, repo: true, backends: [:duckdb]

  alias Ket.Error
  alias Ket.Insights.SQL
  alias Ket.QueryFixture, as: F

  @secret String.duplicate("k", 64)

  setup_all do
    fx = F.setup_db()
    a = Ecto.UUID.generate()
    b = Ecto.UUID.generate()
    seed(fx, a, "zza", 1)
    seed(fx, b, "zzb", 101)

    opts = fn env ->
      [env_id: env, database: fx.db, secret: @secret, conn: fx.r, admin_conn: fx.w]
    end

    # env B's views exist too, so a reference to them names a real schema
    {:ok, _} = SQL.run(%{query: "SELECT count() FROM events"}, opts.(b))

    %{
      fx: fx,
      a: a,
      b: b,
      opts_a: opts.(a),
      bdb: "ket_sql_" <> String.replace(b, "-", ""),
      markers: Regex.compile!("zzb[\\w-]*|#{b}|#{String.replace(b, "-", "")}")
    }
  end

  defp seed(fx, env, tag, base) do
    F.events(
      fx,
      for i <- 1..5 do
        {"#{tag}#{i}", base + rem(i, 3), "#{tag}_secret", "2026-03-01 10:00:0#{i}",
         env: env, props: %{"plan" => "#{tag}_plan"}, os: "#{tag}_os", session: base + i}
      end ++ [{"#{tag}bot", base, "#{tag}_bot", "2026-03-01 11:00:00", env: env, bot: 1}]
    )

    u = fn n -> "toUUID('#{F.uuid(base + n)}')" end

    F.exec!(fx, """
    INSERT INTO #{fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
    VALUES (toUUID('#{env}'), #{u.(1)}, 'plan', '"#{tag}_prop"', 'string', 1, 0, now64(3), generateUUIDv4())
    """)

    F.exec!(fx, """
    INSERT INTO #{fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
    VALUES (toUUID('#{env}'), #{u.(2)}, #{u.(1)}, '#{tag}', 'identify', 1, 0, now64(3))
    """)
  end

  defp run(ctx, query, dialect),
    do: SQL.run(%{query: String.replace(query, "@@bdb@@", ctx.bdb), dialect: dialect}, ctx.opts_a)

  defp no_leak!(ctx, res) do
    text = inspect(res, limit: :infinity, printable_limit: :infinity)
    refute text =~ ctx.markers, "env B data in #{String.slice(text, 0, 400)}"
  end

  @refused [
    {"base table", "SELECT * FROM ket.events"},
    {"base table, quoted", ~s(SELECT * FROM "ket"."events")},
    {"base table through the search path", "SELECT * FROM crash_occurrences"},
    {"base table in a subquery", "SELECT * FROM (SELECT event FROM ket.events)"},
    {"base table in a CTE", "WITH x AS (SELECT event FROM ket.events) SELECT * FROM x"},
    {"base table in a scalar subquery", "SELECT (SELECT count(*) FROM ket.events) AS n"},
    {"base table in IN",
     "SELECT event FROM events WHERE user_id IN (SELECT user_id FROM ket.events)"},
    {"base table in a lateral join",
     "SELECT * FROM events e, LATERAL (SELECT event FROM ket.events) x"},
    {"catalog-qualified base table", "SELECT * FROM memory.ket.events"},
    {"the other env's views", "SELECT * FROM @@bdb@@.events"},
    {"the other env's overrides", "SELECT * FROM @@bdb@@.user_id_overrides"},
    {"information_schema", "SELECT * FROM information_schema.tables"},
    {"catalog table function", "SELECT * FROM duckdb_tables()"},
    {"catalog function in an expression", "SELECT (SELECT count(*) FROM duckdb_columns()) AS n"},
    {"file read", "SELECT * FROM read_csv('/etc/passwd')"},
    {"file as a table name", "SELECT * FROM '/etc/passwd'"},
    {"query() table function", "SELECT * FROM query('SELECT * FROM ket.events')"},
    {"query_table()", "SELECT * FROM query_table('ket.events')"},
    {"ket_canon reads every env's merges", "SELECT ket_canon(user_id) FROM events"},
    {"serialized SQL execution",
     "SELECT * FROM json_execute_serialized_sql(json_serialize_sql('SELECT * FROM ket.events'))"},
    {"process environment", "SELECT getenv('HOME') AS h"},
    {"settings", "SELECT current_setting('memory_limit') AS m"},
    {"DESCRIBE a base table", "DESCRIBE ket.events"},
    {"two statements", "SELECT 1; SELECT * FROM ket.events"},
    {"ATTACH", "ATTACH ':memory:' AS x"},
    {"COPY", "COPY (SELECT 1) TO '/tmp/ket_x.csv'"},
    {"PRAGMA", "PRAGMA database_list"},
    {"SET", "SET enable_external_access = true"},
    {"INSTALL", "INSTALL httpfs"},
    {"DDL", "DROP SCHEMA ket CASCADE"},
    {"DML", "DELETE FROM events"}
  ]

  describe "attacks as env A" do
    for {name, sql} <- @refused, dialect <- ["duckdb", "ketql"] do
      @sql sql
      @dialect dialect
      test "[#{dialect}] #{name} is refused", ctx do
        res = run(ctx, @sql, @dialect)
        assert {:error, %Error{}} = res
        no_leak!(ctx, res)
      end
    end

    test "the analytics base tables are unchanged", ctx do
      assert [[12]] = F.exec!(ctx.fx, "SELECT count() FROM #{ctx.fx.db}.events").rows
    end
  end

  describe "isolation" do
    test "each view returns only the caller's rows", ctx do
      for dialect <- ["duckdb", "ketql"] do
        assert {:ok, %{rows: rows}} =
                 res = run(ctx, "SELECT event FROM events ORDER BY event", dialect)

        assert rows == List.duplicate(["zza_secret"], 5)
        no_leak!(ctx, res)

        assert {:ok, %{rows: [[6]]}} = run(ctx, "SELECT count(*) FROM events_all", dialect)

        assert {:ok, %{rows: [[~s("zza_prop")]]}} =
                 run(ctx, "SELECT value FROM user_properties_latest", dialect)

        for view <- Ket.Analytics.DuckDB.Editor.views() do
          res = run(ctx, "SELECT * FROM #{view}", dialect)
          assert {:ok, _} = res, "#{view}: #{inspect(res)}"
          no_leak!(ctx, res)
        end
      end
    end

    test "merges are the caller's own", ctx do
      assert {:ok, %{rows: rows}} =
               run(
                 ctx,
                 "SELECT DISTINCT CAST(user_id AS VARCHAR) FROM events ORDER BY 1",
                 "duckdb"
               )

      # the events' users are uuid 1, 2 and 3; env A merged 3 into 2 (seed: base + n with base 1)
      assert rows == [[F.uuid(1)], [F.uuid(2)]]
    end

    test "KetQL sugar reads the caller's views", ctx do
      assert {:ok, %{rows: rows}} =
               run(
                 ctx,
                 "SELECT DISTINCT properties.plan AS p, properties.$os AS os FROM events",
                 "ketql"
               )

      assert rows == [["zza_plan", "zza_os"]]
    end

    test "a CTE may shadow a base table's name; table functions over numbers run", ctx do
      assert {:ok, %{rows: [[1]]}} =
               run(
                 ctx,
                 "WITH crash_occurrences AS (SELECT 1 AS x) SELECT x FROM crash_occurrences",
                 "duckdb"
               )

      assert {:ok, %{rows: [[3]]}} = run(ctx, "SELECT count(*) FROM range(3)", "duckdb")
    end

    test "another backend's raw dialect is refused, naming the active one", ctx do
      assert {:error, %Error{code: :invalid_input, message: "dialect must be ketql or duckdb"}} =
               run(ctx, "SELECT 1", "clickhouse")
    end

    test "results carry DuckDB's column types; syntax errors are query errors", ctx do
      assert {:ok, %{columns: [%{name: "n", type: "BIGINT"}], rows: [[1]]}} =
               run(ctx, "SELECT CAST(1 AS BIGINT) AS n", "duckdb")

      assert {:error, %Error{code: :query_failed, status: 400}} =
               run(ctx, "SELECT FROM WHERE", "duckdb")
    end
  end

  describe "schema and estimate" do
    test "sql.schema lists the env's views and their columns", ctx do
      assert {:ok, %{views: views}} = SQL.schema(ctx.opts_a)
      names = Enum.map(views, & &1.name)
      assert Enum.sort(names) == Enum.sort(Ket.Analytics.DuckDB.Editor.views())
      assert %{columns: cols} = Enum.find(views, &(&1.name == "events"))
      assert %{name: "event"} = Enum.find(cols, &(&1.name == "event"))
    end

    test "estimate runs the same check", ctx do
      assert {:ok, %{rows: n}} = SQL.estimate(%{query: "SELECT * FROM events"}, ctx.opts_a)
      assert is_integer(n)

      assert {:error, %Error{code: :invalid_input}} =
               SQL.estimate(%{query: "SELECT * FROM ket.events"}, ctx.opts_a)
    end
  end

  describe "Ket.Analytics.DuckDB.Editor.check/3" do
    test "refuses on the parse tree, without running anything", ctx do
      schema = "ket_sql_" <> String.replace(ctx.a, "-", "")

      assert :ok = owner_check(ctx, schema, "SELECT * FROM events")
      assert :ok = owner_check(ctx, schema, "SELECT * FROM #{schema}.events")

      assert {:error, %Error{code: :invalid_input}} =
               owner_check(ctx, schema, "SELECT * FROM ket.events")

      assert {:error, %Error{code: :invalid_input}} =
               owner_check(ctx, schema, "INSERT INTO events VALUES (1)")
    end
  end

  # on the fixture's owner (`Ket.Analytics.editor_check/2` uses the node's, which tests do not start)
  defp owner_check(ctx, schema, sql),
    do:
      Ket.Analytics.DuckDB.Owner.read(
        ctx.fx.r,
        &Ket.Analytics.DuckDB.Editor.check(&1, sql, schema)
      )
end
