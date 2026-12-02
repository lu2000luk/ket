defmodule Ket.Analytics.DorisTest do
  # The Doris backend (11 §7.4) end to end against the wire-level fakes (R-25: no Doris container): the migrator
  # (idempotency, guarded ADD COLUMN, ket_funnel registration), Stream Load (307 redirect, labels and their replay,
  # strict-mode rejection, retryable failures), the staged batch transaction, queries, cancel and the column check.
  use ExUnit.Case, async: true

  alias Ket.Analytics.Doris
  alias Ket.Analytics.Doris.Migrator
  alias Ket.Analytics.Error
  alias Ket.Analytics.Schema
  alias Ket.Test.{FakeMySQL, FakeStreamLoad}

  @doris Path.expand("../../../priv/doris/migrations", __DIR__)

  defp mysql(fake), do: start_supervised!({MyXQL, mysql_opts(fake)}, id: make_ref())

  defp mysql_opts(fake),
    do: [hostname: "127.0.0.1", port: fake.port, username: "app", password: "pw", pool_size: 1]

  # a stateful Doris FE for the migrator: schema_migrations rows, information_schema columns, the ket_udfs md5
  defp migrator_fe(columns \\ []) do
    {:ok, st} = Agent.start_link(fn -> %{versions: [], columns: columns, md5: nil} end)

    FakeMySQL.start(handler: fn sql, _ -> migrator_answer(st, sql) end)
  end

  defp migrator_answer(st, sql) do
    cond do
      sql =~ ~r/^SELECT version FROM/ ->
        {:rows, ["version"], Agent.get(st, &Enum.map(&1.versions, fn v -> [v] end))}

      m =
          Regex.run(
            ~r/^INSERT INTO \w+\.schema_migrations \(version, name\) VALUES \((\d+)/,
            sql
          ) ->
        Agent.update(st, &%{&1 | versions: &1.versions ++ [String.to_integer(List.last(m))]})
        {:ok, 1, 0}

      m = Regex.run(~r/column_name = '(\w+)'/, sql) ->
        n = if List.last(m) in Agent.get(st, & &1.columns), do: 1, else: 0
        {:rows, ["count(*)"], [[n]]}

      sql =~ "SELECT md5 FROM" ->
        {:rows, ["md5"], Agent.get(st, &if(&1.md5, do: [[&1.md5]], else: []))}

      m =
          Regex.run(
            ~r/INSERT INTO \w+\.ket_udfs \(name, md5\) VALUES \('ket_funnel', '(\w+)'\)/,
            sql
          ) ->
        Agent.update(st, &%{&1 | md5: List.last(m)})
        {:ok, 1, 0}

      true ->
        {:ok, 0, 0}
    end
  end

  defp queries(fake), do: for({:query, sql, _} <- FakeMySQL.statements(fake), do: sql)

  describe "migrator" do
    test "applies every version once; a second run is a no-op" do
      fe = migrator_fe()
      c = mysql(fe)

      applied = Migrator.run(c, database: "ket", replication: 3, path: @doris)
      assert applied == for({v, _, _} <- Migrator.migrations(@doris), do: v)
      first = queries(fe)
      creates = Enum.filter(first, &(&1 =~ ~r/^CREATE TABLE IF NOT EXISTS ket\./))
      # every table of every version, plus the bookkeeping table
      assert length(creates) == length(Schema.tables()) - 1 + 5 + 1
      assert Enum.all?(creates, &(&1 =~ ~s("replication_num" = "3") or &1 =~ "schema_migrations"))
      refute Enum.any?(first, &(&1 =~ "{"))

      assert Migrator.pending(c, database: "ket", path: @doris) == []
      assert Migrator.run(c, database: "ket", path: @doris) == []
      second = queries(fe) -- first
      assert Enum.filter(second, &(&1 =~ "CREATE TABLE")) |> length() == 1
      refute Enum.any?(second, &(&1 =~ "INSERT INTO ket.schema_migrations"))
    end

    @tag :tmp_dir
    test "ADD COLUMN runs only when information_schema lacks the column", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "0176_more.sql"), """
      -- ket:sql_exposed: true
      ALTER TABLE {database}.events ADD COLUMN `known` INT;
      ALTER TABLE {database}.events ADD COLUMN `fresh` INT;
      """)

      fe = migrator_fe(["known"])
      assert Migrator.run(mysql(fe), database: "ket", path: dir) == [176]
      alters = Enum.filter(queries(fe), &String.starts_with?(&1, "ALTER"))
      assert alters == ["ALTER TABLE ket.events ADD COLUMN `fresh` INT"]
    end

    @tag :tmp_dir
    test "ADD COLUMN IF NOT EXISTS is guarded too; each ALTER waits for its schema-change job",
         %{tmp_dir: dir} do
      File.write!(Path.join(dir, "0176_more.sql"), """
      ALTER TABLE {database}.events ADD COLUMN IF NOT EXISTS `known` INT;
      ALTER TABLE {database}.events ADD COLUMN `a` INT;
      ALTER TABLE {database}.events ADD COLUMN `b` INT;
      """)

      {:ok, jobs} = Agent.start_link(fn -> ~w(RUNNING WAITING_TXN FINISHED FINISHED) end)
      {:ok, st} = Agent.start_link(fn -> %{versions: [], columns: ["known"], md5: nil} end)

      fe =
        FakeMySQL.start(
          handler: fn sql, _ ->
            if sql =~ ~r/^SHOW ALTER TABLE COLUMN FROM ket WHERE TableName = 'events'/ do
              state = Agent.get_and_update(jobs, fn [h | t] -> {h, t} end)
              {:rows, ~w(JobId TableName CreateTime State), [["1", "events", "x", state]]}
            else
              migrator_answer(st, sql)
            end
          end
        )

      assert Migrator.run(mysql(fe), database: "ket", path: dir, alter_poll_ms: 0) == [176]
      sql = Enum.filter(queries(fe), &(&1 =~ ~r/^(ALTER|SHOW ALTER)/))

      # `a` polls until FINISHED before `b` runs; `known` (IF NOT EXISTS) is skipped
      assert Enum.map(sql, &String.slice(&1, 0, 40)) ==
               [
                 "ALTER TABLE ket.events ADD COLUMN `a` IN",
                 "SHOW ALTER TABLE COLUMN FROM ket WHERE T",
                 "SHOW ALTER TABLE COLUMN FROM ket WHERE T",
                 "SHOW ALTER TABLE COLUMN FROM ket WHERE T",
                 "ALTER TABLE ket.events ADD COLUMN `b` IN",
                 "SHOW ALTER TABLE COLUMN FROM ket WHERE T"
               ]
    end

    @tag :tmp_dir
    test "a cancelled schema change fails the migration", %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, "0176_more.sql"),
        "ALTER TABLE {database}.events ADD COLUMN `a` INT;
"
      )

      {:ok, st} = Agent.start_link(fn -> %{versions: [], columns: [], md5: nil} end)

      fe =
        FakeMySQL.start(
          handler: fn sql, _ ->
            if sql =~ "SHOW ALTER TABLE COLUMN",
              do: {:rows, ~w(State), [["CANCELLED"]]},
              else: migrator_answer(st, sql)
          end
        )

      assert_raise RuntimeError, ~r/cancelled/, fn ->
        Migrator.run(mysql(fe), database: "ket", path: dir, alter_poll_ms: 0)
      end
    end

    @tag :tmp_dir
    test "a failing ket_funnel registration warns and never fails the migration", %{tmp_dir: dir} do
      {:ok, st} = Agent.start_link(fn -> %{versions: [], columns: [], md5: nil} end)

      fe =
        FakeMySQL.start(
          handler: fn sql, _ ->
            if sql =~ "CREATE GLOBAL AGGREGATE FUNCTION",
              do: {:error, 1105, "errCode = 2, cannot fetch the jar"},
              else: migrator_answer(st, sql)
          end
        )

      opts = [
        database: "ket",
        path: dir,
        udf_url: "http://ket/_ket/doris/ket-udf.jar",
        udf_md5: "a"
      ]

      log =
        ExUnit.CaptureLog.capture_log(fn -> assert Migrator.run(mysql(fe), opts) == [] end)

      assert log =~ "ket_funnel not registered"
      # the md5 is not recorded, so the next run tries again
      assert Agent.get(st, & &1.md5) == nil
    end

    @tag :tmp_dir
    test "ket_funnel is registered when a jar is configured, re-created when its md5 changes", %{
      tmp_dir: dir
    } do
      fe = migrator_fe()
      c = mysql(fe)
      opts = [database: "ket", path: dir, udf_url: "http://ket/_ket/doris/ket-udf.jar"]

      Migrator.run(c, opts ++ [udf_md5: "aaa"])
      Migrator.run(c, opts ++ [udf_md5: "aaa"])
      Migrator.run(c, opts ++ [udf_md5: "bbb"])
      # no jar: nothing registered
      Migrator.run(c, database: "ket", path: dir)

      creates = Enum.filter(queries(fe), &(&1 =~ "CREATE GLOBAL AGGREGATE FUNCTION ket_funnel"))
      assert length(creates) == 2
      assert hd(creates) =~ ~s("file" = "http://ket/_ket/doris/ket-udf.jar")
      assert hd(creates) =~ ~s("md5" = "aaa")
      assert Enum.count(queries(fe), &(&1 =~ "DROP GLOBAL FUNCTION IF EXISTS ket_funnel")) == 2
    end

    test "a failing statement raises with the statement's error" do
      fe = FakeMySQL.start(handler: fn _, _ -> {:error, 1105, "errCode = 2, boom"} end)

      assert_raise RuntimeError, ~r/Doris migration statement failed: .*boom/, fn ->
        Migrator.run(mysql(fe), database: "ket", path: @doris)
      end
    end
  end

  describe "stream load" do
    setup do
      sl = FakeStreamLoad.start()
      fe = FakeMySQL.start()
      %{sl: sl, fe: fe, conn: %{sql: mysql(fe), http: FakeStreamLoad.http(sl)}}
    end

    defp heatmap_rows(n) do
      for i <- 1..n do
        [
          <<7::128>>,
          ~U[2026-01-02 03:04:05.000Z],
          <<i::128>>,
          <<0::128>>,
          <<0::128>>,
          "h",
          "/p",
          3
        ] ++
          ["click", i, i * 2, 30]
      end
    end

    defp insert(conn, table, rows, opts \\ []) do
      Doris.insert(
        table,
        rows,
        [conn: conn, columns: Schema.columns(table), types: Schema.types(table)] ++ opts
      )
    end

    test "a table without rollups is one labeled load through the FE's 307", ctx do
      assert :ok =
               insert(ctx.conn, :heatmap_points, heatmap_rows(3),
                 token: "n@h:heatmap_points:0:0-0:1:ab"
               )

      assert FakeStreamLoad.requests(ctx.sl) == [fe: "heatmap_points", be: "heatmap_points"]

      [load] = FakeStreamLoad.loads(ctx.sl)
      assert load.label == "ket_" <> Doris.label("n@h:heatmap_points:0:0-0:1:ab")
      assert load.headers["strict_mode"] == "true"
      assert load.headers["format"] == "json"
      assert load.headers["timezone"] == "UTC"

      # the body went to the BE only; the fake FE refuses one (400) and requires Expect: 100-continue
      refute Map.has_key?(load.headers, "expect")
      assert length(load.rows) == 3
      assert hd(load.rows)["type"] == "click"
      assert hd(load.rows)["env_id"] == "00000000-0000-0000-0000-000000000007"
      assert hd(load.rows)["ts"] == "2026-01-02 03:04:05.000"
    end

    test "a replayed label of a finished load is success, of a running one a retryable error",
         ctx do
      assert :ok = insert(ctx.conn, :heatmap_points, heatmap_rows(2), token: "t1")
      assert :ok = insert(ctx.conn, :heatmap_points, heatmap_rows(2), token: "t1")
      assert length(FakeStreamLoad.loads(ctx.sl)) == 1

      FakeStreamLoad.put_label(ctx.sl, "ket_" <> Doris.label("t2"), "RUNNING")

      assert {:error, %Error{kind: :failed}} =
               insert(ctx.conn, :heatmap_points, heatmap_rows(1), token: "t2")
    end

    test "Publish Timeout is success for a direct load", ctx do
      FakeStreamLoad.publish_timeout_next(ctx.sl)
      assert :ok = insert(ctx.conn, :heatmap_points, heatmap_rows(1), token: "pt")
    end

    test "a staging load that is not visible yet is retried before the transaction reads it",
         ctx do
      rows = [Enum.map(Schema.types(:events), &sample/1)]
      FakeStreamLoad.publish_timeout_next(ctx.sl)

      assert {:error, %Error{kind: :failed}} = insert(ctx.conn, :events, rows, token: "pv")
      refute Enum.any?(queries(ctx.fe), &String.starts_with?(&1, "BEGIN"))

      # still COMMITTED on the replay: still not read back
      assert {:error, %Error{kind: :failed}} = insert(ctx.conn, :events, rows, token: "pv")
      refute Enum.any?(queries(ctx.fe), &String.starts_with?(&1, "BEGIN"))

      FakeStreamLoad.put_label(ctx.sl, "ket_s_" <> Doris.label("pv"), "VISIBLE")
      assert :ok = insert(ctx.conn, :events, rows, token: "pv")
      assert FakeMySQL.labels(ctx.fe) == ["ket_r_" <> Doris.label("pv")]
      assert length(FakeStreamLoad.loads(ctx.sl)) == 1
    end

    test "a used transaction label still in PREPARE is a retryable error, not a replay", ctx do
      rows = [Enum.map(Schema.types(:events), &sample/1)]
      label = "ket_r_" <> Doris.label("pp")
      FakeMySQL.put_prepared(ctx.fe, label)

      assert {:error, %Error{kind: :failed, message: m}} =
               insert(ctx.conn, :events, rows, token: "pp")

      assert m =~ "PREPARE"
      assert "SHOW TRANSACTION WHERE LABEL = '#{label}'" in queries(ctx.fe)
      refute "COMMIT" in queries(ctx.fe)
    end

    test "without a token the load uses group commit", ctx do
      assert :ok = insert(ctx.conn, :heatmap_points, heatmap_rows(1))
      [load] = FakeStreamLoad.loads(ctx.sl)
      assert load.label == nil and load.headers["group_commit"] == "sync_mode"
    end

    test "strict mode: a row Doris refuses rejects the load (bisectable), never echoing the error URL",
         ctx do
      FakeStreamLoad.set_reject(ctx.sl, &(&1["x"] == 2))

      assert {:error, %Error{kind: :rejected, message: m}} =
               insert(ctx.conn, :heatmap_points, heatmap_rows(3), token: "t")

      refute m =~ "row-data"
      assert FakeStreamLoad.loads(ctx.sl) == []
      # the halves without the bad row go in; the label of the failed load stays free
      assert :ok = insert(ctx.conn, :heatmap_points, Enum.take(heatmap_rows(1), 1), token: "t")
    end

    test "5xx and transport failures are retryable; the retry with the same token loads once",
         ctx do
      FakeStreamLoad.fail_next(ctx.sl, [503])

      assert {:error, %Error{kind: :failed, code: 503}} =
               insert(ctx.conn, :heatmap_points, heatmap_rows(2), token: "t")

      assert :ok = insert(ctx.conn, :heatmap_points, heatmap_rows(2), token: "t")
      assert length(FakeStreamLoad.loads(ctx.sl)) == 1

      dead = %{ctx.conn | http: %{ctx.conn.http | url: "http://127.0.0.1:1"}}
      assert {:error, reason} = insert(dead, :heatmap_points, heatmap_rows(1), token: "x")
      refute match?(%Error{kind: :rejected}, reason)
    end

    test "a rollup source: staging load, then one labeled transaction; a replay commits nothing twice",
         ctx do
      rows = [Enum.map(Schema.types(:events), &sample/1)]
      assert :ok = insert(ctx.conn, :events, rows, token: "tok")

      label = Doris.label("tok")
      [load] = FakeStreamLoad.loads(ctx.sl)
      assert load.table == "stage_events"
      assert load.label == "ket_s_" <> label
      assert hd(load.rows)["_batch"] == label

      sql = queries(ctx.fe)
      assert hd(sql) == "BEGIN WITH LABEL ket_r_" <> label
      assert List.last(sql) == "COMMIT"
      inserts = Enum.filter(sql, &String.starts_with?(&1, "INSERT INTO"))
      targets = for s <- inserts, do: s |> String.split() |> Enum.at(2)

      assert targets ==
               ~w(ket.events ket.users ket.user_event_counts ket.user_devices ket.user_platforms) ++
                 ~w(ket.sessions ket.event_hourly ket.web_hourly ket.group_activity)

      assert Enum.all?(inserts, &(&1 =~ "_batch = '#{label}'"))
      assert FakeMySQL.labels(ctx.fe) == ["ket_r_" <> label]

      # replay: the stage label is loaded, the transaction label used
      assert :ok = insert(ctx.conn, :events, rows, token: "tok")
      assert length(FakeStreamLoad.loads(ctx.sl)) == 1
      assert Enum.count(queries(ctx.fe), &(&1 == "COMMIT")) == 1
    end

    test "a failing statement rolls the batch transaction back" do
      sl = FakeStreamLoad.start()

      fe =
        FakeMySQL.start(
          handler: fn sql, _ ->
            if sql =~ "INSERT INTO ket.ai_spend_15m",
              do: {:error, 1105, "boom"},
              else: {:ok, 0, 0}
          end
        )

      conn = %{sql: mysql(fe), http: FakeStreamLoad.http(sl)}
      rows = [Enum.map(Schema.types(:ai_requests), &sample/1)]
      assert {:error, %Error{kind: :failed}} = insert(conn, :ai_requests, rows, token: "t")
      assert List.last(queries(fe)) == "ROLLBACK"
      assert FakeMySQL.labels(fe) == []
    end
  end

  describe "queries" do
    setup do
      test = self()

      fe =
        FakeMySQL.start(
          handler: fn sql, _ ->
            send(test, {:sql, sql})

            cond do
              sql =~ "DESCRIBE" ->
                {:rows, ~w(Field Type), Enum.map(Schema.columns(:heatmap_points), &[&1, "x"])}

              sql =~ "slow" ->
                {:error, 1105, "errCode = 2, detailMessage = query timeout"}

              true ->
                {:rows, ["n"], [[1]]}
            end
          end
        )

      %{fe: fe, conn: %{sql: mysql(fe), http: %{url: "http://127.0.0.1:1", database: "ket"}}}
    end

    test "parameters are inlined, settings become a SET_VAR hint, errors get a neutral kind",
         ctx do
      assert {:ok, %{columns: ["n"], rows: [[1]]}} =
               Doris.query({"SELECT {a:String} AS n", %{"a" => "x'y"}},
                 conn: ctx.conn,
                 settings: [max_execution_time: 30, log_comment: "c"]
               )

      assert_received {:sql, "SELECT /*+ SET_VAR(query_timeout = 30) */ 'x\\'y' AS n"}

      assert {:error, %Error{kind: :timeout, code: 1105}} =
               Doris.query({"SELECT slow", %{}}, conn: ctx.conn)
    end

    test "without the bundled UDAF jar a ket_funnel statement is capability_missing, never sent",
         ctx do
      # the test build has no priv/doris/udf/ket-udf.jar (it needs a JDK), like a dev build
      refute File.exists?(Application.app_dir(:ket, "priv/doris/udf/ket-udf.jar"))

      assert {:error, %Error{code: "capability_missing", message: m}} =
               Doris.query({"SELECT ket_funnel(e) AS st FROM t GROUP BY u", %{}}, conn: ctx.conn)

      assert m =~ "ket_funnel"
      refute_received {:sql, _}
    end

    test "a query id is the session trace id; cancel kills it by id", ctx do
      assert {:ok, _} = Doris.query({"SELECT 1", %{}}, conn: ctx.conn, query_id: "q-1")
      # the trace id is cleared after the statement, so a later cancel never hits another query
      assert ["SET session_context = 'trace_id:q-1'", "SELECT 1", "SET session_context = ''"] =
               queries(ctx.fe)

      assert :ok = Doris.cancel("q-1", conn: ctx.conn)
      assert List.last(queries(ctx.fe)) == "KILL QUERY 'q-1'"
      # an id that is not a trace id is never pasted into SQL
      assert :ok = Doris.cancel("x'; DROP", conn: ctx.conn)
      assert List.last(queries(ctx.fe)) == "KILL QUERY 'q-1'"
    end

    test "verify_columns compares the column set (Doris keys come first)", ctx do
      cols = Schema.columns(:heatmap_points)
      assert :ok = Doris.verify_columns("heatmap_points", Enum.reverse(cols), [], conn: ctx.conn)

      assert {:error, _} =
               Doris.verify_columns("heatmap_points", ["other" | cols], [], conn: ctx.conn)
    end

    test "writes: DELETE, UPDATE and INSERT … SELECT on the write connection", ctx do
      assert :ok =
               Doris.delete("events", {"user_id = {u:UUID}", %{"u" => <<1::128>>}},
                 conn: ctx.conn
               )

      assert :ok = Doris.update("events", "user_id = 'b'", {"user_id = 'a'", %{}}, conn: ctx.conn)
      assert :ok = Doris.insert_select("t", {"SELECT 1", %{}}, conn: ctx.conn)

      assert queries(ctx.fe) == [
               "DELETE FROM events WHERE user_id = '00000000-0000-0000-0000-000000000001'",
               "UPDATE events SET user_id = 'b' WHERE user_id = 'a'",
               "INSERT INTO t SELECT 1"
             ]
    end

    test "stream chunks the result as JSON lines", ctx do
      assert {:ok, [line]} =
               Doris.stream({"SELECT 1", %{}}, [conn: ctx.conn], fn chunks ->
                 chunks |> Enum.flat_map(& &1.data) |> Enum.map(&IO.iodata_to_binary/1)
               end)

      assert line == ~s({"n":1}\n)
    end
  end

  test "config: the backend, its capabilities and connection options" do
    assert Ket.Analytics.backend(analytics_db: :doris) == Doris
    assert %{name: :doris, fold: :udaf, canon: :join, insert_dedup: :label} = Doris.capabilities()
    boot = [doris_url: "mysql://u:p%40@fe:9030/kdb", doris_password: "secret"]
    assert Doris.database(boot) == "kdb"
    assert Doris.conn_opts(boot, boot[:doris_url])[:password] == "secret"
    assert Doris.conn_opts(boot, boot[:doris_url])[:username] == "u"
    assert Doris.http(boot).url == "http://fe:8030"

    assert Doris.migrate_opts(boot ++ [public_url: "https://k.example"])[:udf_url] ==
             "https://k.example/_ket/doris/ket-udf.jar"

    assert {:ok, c} = Ket.Config.from_env(%{"KET_ANALYTICS_DB" => "doris"})
    assert c[:doris_replication] == 1

    prod = %{
      "KET_PUBLIC_URL" => "https://ket.example.com",
      "KET_SECRET_KEY_BASE" => String.duplicate("k", 64),
      "KET_APP_DB_URL" => "file:/tmp/app.db",
      "KET_ANALYTICS_DB" => "doris"
    }

    # KET_DORIS_URL is required in production with doris, KET_CH_URL is not
    assert {:error, "KET_DORIS_URL: required" <> _} = Ket.Config.from_env(prod, prod?: true)

    assert {:ok, c} =
             Ket.Config.from_env(Map.put(prod, "KET_DORIS_URL", "mysql://ket:pw@fe:9030/ket"),
               prod?: true
             )

    assert c[:doris_url] == "mysql://ket:pw@fe:9030/ket"
    refute inspect(Ket.Config.redact(c)) =~ "pw@"
  end

  defp sample("UUID"), do: <<0::128>>
  defp sample("Nullable(" <> _), do: nil
  defp sample("DateTime" <> _), do: ~U[2026-01-02 03:04:05.000Z]
  defp sample("Date"), do: ~D[2026-01-02]
  defp sample("IPv6"), do: {0, 0, 0, 0, 0, 0, 0, 1}
  defp sample("Enum8(" <> _), do: 1
  defp sample("FixedString" <> _), do: <<0::128>>
  defp sample("Array" <> _), do: []
  defp sample("Map" <> _), do: %{}
  defp sample("Bool"), do: true
  defp sample(t) when t in ~w(UInt8 UInt16 UInt32 UInt64 Int16 Int32 Int64), do: 0
  defp sample(t) when t in ~w(Float32 Float64), do: 0.0
  defp sample(_), do: ""
end
