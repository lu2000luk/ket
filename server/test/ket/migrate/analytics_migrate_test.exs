defmodule Ket.Migrate.AnalyticsMigrateTest do
  # `ket migrate` between analytics backends (11 §10, #200): ClickHouse -> DuckDB and DuckDB -> ClickHouse with real
  # data (dev-deps ClickHouse, a DuckDB temp file), ClickHouse/DuckDB -> Doris against the wire fakes (R-25);
  # interruption and resume, verification of a tampered target, the non-empty target refusal, rollup reseed, and a
  # source that is never written.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Ket.Analytics.{CH, DuckDB, Migrate}
  alias Ket.QueryFixture, as: Q
  alias Ket.Test.{FakeMySQL, FakeStreamLoad}

  @moduletag :tmp_dir
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @io [tty: false, color: false, boot: []]

  setup do
    db = Q.setup_db()
    on_exit(fn -> Q.drop(db) end)

    Q.events(db, [
      {"e1", 1, "$pageview", "2026-03-01 10:00:00",
       path: "/a", session: 1, props: %{"plan" => "pro"}},
      {"e2", 1, "$pageview", "2026-03-01 10:05:00", path: "/b", session: 1},
      {"e3", 2, "signup", "2026-03-02 11:00:00", props: %{"n" => 2, "nested" => %{"k" => "v"}}},
      {"e4", 3, "$pageview", "2026-03-03 12:00:00", path: "/a", os: "iOS", country: "DE"},
      {"e5", 3, "purchase", "2026-03-03 12:30:00", props: %{"amount" => 9.5}},
      {"e6", 4, "gone", "2026-03-04 09:00:00", []},
      {"e7", 5, "$pageview", "2026-03-05 08:00:00", bot: 1}
    ])

    Q.user_props(db, [{1, "plan", ~s("pro"), "string", 1}, {2, "age", "31", "int", 2}])
    Q.group_props(db, [{0, "acme", "size", "10", "int", 1}])
    %{db: db, ch_url: "http://ket:ket@#{@host}:18123/#{db.db}"}
  end

  defp run(argv, opts \\ []) do
    me = self()

    err =
      capture_io(:stderr, fn ->
        out = capture_io(fn -> send(me, {:code, Ket.CLI.run(argv, @io ++ opts)}) end)
        send(me, {:out, out})
      end)

    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, err}
  end

  defp side(boot, role) do
    {:ok, s} = Migrate.connect(boot, role)
    s
  end

  defp with_side(boot, role, fun) do
    s = side(boot, role)

    try do
      fun.(s)
    after
      Migrate.close(s)
    end
  end

  defp counts(boot, tables) do
    with_side(boot, :source, fn s ->
      Map.new(tables, fn t -> {t, elem(Migrate.count(s, t), 1)} end)
    end)
  end

  defp ch(url), do: [analytics_db: :clickhouse, ch_url: url, ch_canon_fn: "ket_canon"]
  defp duck(path), do: [analytics_db: :duckdb, duckdb_path: path]

  test "clickhouse -> duckdb copies every table, rebuilds the rollups and verifies", c do
    path = Path.join(c.tmp_dir, "analytics.duckdb")
    sha_before = source_digest(c)

    {0, out, _} =
      run(
        ~w(migrate clickhouse duckdb --from-url #{c.ch_url} --to-url #{path} --yes --batch-rows 2)
      )

    assert out =~ "events: 7 → 7 rows, checksum ok"
    assert out =~ "user_properties: 2 → 2 rows, checksum ok"
    assert out =~ "KET_ANALYTICS_DB=duckdb"
    refute out =~ "ket:ket@"

    tables = Migrate.base_tables()
    assert counts(ch(c.ch_url), tables) == counts(duck(path), tables)
    assert counts(duck(path), ~w(events))["events"] == 7

    # users rebuilt by the DuckDB writer: bots excluded, as by the ClickHouse MV
    with_side(duck(path), :source, fn s ->
      v = Migrate.verify(side(ch(c.ch_url), :source), s)
      assert Enum.all?(v.tables, & &1.ok)
      assert %{source: 4, target: 4} = Enum.find(v.rollups, &(&1.table == "users"))
    end)

    # the source is untouched, and its side refuses writes
    assert source_digest(c) == sha_before

    with_side(ch(c.ch_url), :source, fn s ->
      assert {:error, _} =
               CH.query({"CREATE TABLE x (a UInt8) ENGINE = Memory", %{}},
                 conn: s.conn
               )
    end)
  end

  test "an interrupted run resumes from its checkpoint without doubling rows", c do
    path = Path.join(c.tmp_dir, "analytics.duckdb")

    argv =
      ~w(migrate clickhouse duckdb --from-url #{c.ch_url} --to-url #{path} --yes --batch-rows 2)

    {1, out, _} = run(argv, stop_after: 3)
    assert out =~ "stopped; run the same command again to resume"

    partial = counts(duck(path), Migrate.base_tables())
    assert Enum.sum(Map.values(partial)) in 1..9

    {0, out, _} = run(argv)
    assert out =~ "resuming run"
    assert out =~ "events: 7 → 7 rows, checksum ok"
    assert counts(duck(path), ~w(events))["events"] == 7
  end

  test "a tampered target fails verification (exit 3); a non-empty target without a run is refused",
       c do
    path = Path.join(c.tmp_dir, "analytics.duckdb")
    {0, _, _} = run(~w(migrate clickhouse duckdb --from-url #{c.ch_url} --to-url #{path} --yes))

    with_side(duck(path), :target, fn s ->
      {:ok, _} =
        DuckDB.query({"DELETE FROM events WHERE distinct_id = 'e5'", %{}},
          conn: s.conn,
          write: true
        )

      {:ok, _} = DuckDB.query({"DELETE FROM ket_migrate_runs", %{}}, conn: s.conn, write: true)
    end)

    {3, out, err} =
      run(~w(migrate clickhouse duckdb --from-url #{c.ch_url} --to-url #{path} --verify-only))

    assert out =~ "user_properties: 2 → 2 rows, checksum ok"
    assert err =~ "events: 7 → 6 rows, checksum mismatch"
    assert err =~ "verification failed: events"

    {1, _, err} = run(~w(migrate clickhouse duckdb --from-url #{c.ch_url} --to-url #{path} --yes))
    assert err =~ "the target holds Ket rows"

    # --restart empties the target (no TTY: --yes confirms) and copies again
    {0, out, _} =
      run(~w(migrate clickhouse duckdb --from-url #{c.ch_url} --to-url #{path} --yes --restart))

    assert out =~ "events: 7 → 7 rows, checksum ok"
  end

  test "rollup keys without base rows are reseeded on a DuckDB target", c do
    # user 4's only event goes; its users row stays in the ClickHouse rollup
    Ch.query!(c.db.w, "DELETE FROM #{c.db.db}.events WHERE event = 'gone'", [],
      settings: [lightweight_deletes_sync: 2]
    )

    path = Path.join(c.tmp_dir, "analytics.duckdb")
    {0, out, _} = run(~w(migrate clickhouse duckdb --from-url #{c.ch_url} --to-url #{path} --yes))
    assert out =~ "reseeded rollup keys"

    with_side(duck(path), :source, fn s ->
      v = Migrate.verify(side(ch(c.ch_url), :source), s)
      assert %{source: 4, target: 4} = Enum.find(v.rollups, &(&1.table == "users"))
      %{rows: rows} = DuckDB.query!({"SELECT count(*) FROM users", %{}}, conn: s.conn)
      assert rows == [[4]]
    end)
  end

  # review fix: a key both sides have takes the history the base table lost (min, sums), not the rebuilt value
  test "a DuckDB target merges the source's rollup values into keys the rebuild produced", c do
    Ch.query!(c.db.w, "DELETE FROM #{c.db.db}.events WHERE distinct_id = 'e4'", [],
      settings: [lightweight_deletes_sync: 2]
    )

    path = Path.join(c.tmp_dir, "analytics.duckdb")
    {0, out, _} = run(~w(migrate clickhouse duckdb --from-url #{c.ch_url} --to-url #{path} --yes))
    assert out =~ "reseeded rollup keys"

    users = "SELECT sum(event_count), min(first_seen) FROM users GROUP BY env_id, user_id"
    %{rows: src} = Ch.query!(c.db.w, String.replace(users, "users", "#{c.db.db}.users"))

    dst =
      with_side(duck(path), :source, fn s -> DuckDB.query!({users, %{}}, conn: s.conn).rows end)

    norm = fn rows ->
      rows
      |> Enum.map(fn [n, t] -> [Migrate.to_insert(n, "UInt64"), ms(t)] end)
      |> Enum.sort()
    end

    assert norm.(dst) == norm.(src)
    assert Enum.map(norm.(src), &hd/1) == [1, 1, 2, 2]
  end

  # review fix: ClickHouse -> ClickHouse copies the rollup states, history the base table no longer has included
  test "clickhouse -> clickhouse copies the rollup states", c do
    Ch.query!(c.db.w, "DELETE FROM #{c.db.db}.events WHERE event = 'gone'", [],
      settings: [lightweight_deletes_sync: 2]
    )

    db2 = "a30_m_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    canon = "ket_canon_#{db2}"

    dst = [
      analytics_db: :clickhouse,
      ch_url: "http://ket:ket@#{@host}:18123/#{db2}",
      ch_canon_fn: canon
    ]

    on_exit(fn -> Q.drop(%{db: db2, canon: canon}) end)
    assert {:ok, [_ | _]} = Migrate.migrate_target(dst)
    from = side(ch(c.ch_url), :source)
    to = side(dst, :target)

    try do
      assert {:ok, %{tables: tables, reseeded: reseeded}} =
               Migrate.copy(from, to, Migrate.new_run(), %{}, batch_rows: 2)

      assert tables["events"] == 6
      assert reseeded["users"] == 4
      v = Migrate.verify(from, to)
      assert Enum.all?(v.tables, & &1.ok), inspect(Enum.reject(v.tables, & &1.ok))
      assert Enum.all?(v.rollups, & &1.ok), inspect(Enum.reject(v.rollups, & &1.ok))
      assert %{source: 4, target: 4} = Enum.find(v.rollups, &(&1.table == "users"))

      q = "SELECT sum(event_count) FROM #{db2}.users"
      assert %{rows: [[6]]} = Ch.query!(c.db.w, q)
    after
      Migrate.close(from)
      Migrate.close(to)
    end
  end

  test "duckdb -> clickhouse moves the data back; the DuckDB source file is not written", c do
    path = Path.join(c.tmp_dir, "analytics.duckdb")
    {0, _, _} = run(~w(migrate clickhouse duckdb --from-url #{c.ch_url} --to-url #{path} --yes))
    before = :crypto.hash(:sha256, File.read!(path))

    db2 = "a30_m_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    canon = "ket_canon_#{db2}"

    dst = [
      analytics_db: :clickhouse,
      ch_url: "http://ket:ket@#{@host}:18123/#{db2}",
      ch_canon_fn: canon
    ]

    on_exit(fn -> Q.drop(%{db: db2, canon: canon}) end)

    assert {:ok, [_ | _]} = Migrate.migrate_target(dst)
    from = side(duck(path), :source)
    to = side(dst, :target)

    try do
      assert {:ok, %{tables: tables}} =
               Migrate.copy(from, to, Migrate.new_run(), %{}, batch_rows: 3)

      assert tables["events"] == 7
      v = Migrate.verify(from, to)
      assert Enum.all?(v.tables, & &1.ok), inspect(Enum.reject(v.tables, & &1.ok))
      assert %{source: 4, target: 4} = Enum.find(v.rollups, &(&1.table == "users"))
    after
      Migrate.close(from)
      Migrate.close(to)
    end

    assert :crypto.hash(:sha256, File.read!(path)) == before
  end

  describe "to doris (fakes)" do
    setup do
      fsl = FakeStreamLoad.start()
      on_exit(fn -> FakeStreamLoad.stop(fsl) end)

      fe =
        FakeMySQL.start(
          username: "ket",
          password: "pw",
          handler: fn sql, _ -> doris_answer(fsl, sql) end
        )

      dst = [
        analytics_db: :doris,
        doris_url: "mysql://127.0.0.1:#{fe.port}/ket",
        doris_http_url: "http://127.0.0.1:#{fsl.port}",
        doris_user: "ket",
        doris_password: "pw"
      ]

      %{fsl: fsl, fe: fe, dst: dst}
    end

    test "clickhouse -> doris loads every row through Stream Load and verifies the counts", c do
      to_doris(c, side(ch(c.ch_url), :source))
    end

    test "duckdb -> doris", c do
      path = Path.join(c.tmp_dir, "analytics.duckdb")
      {0, _, _} = run(~w(migrate clickhouse duckdb --from-url #{c.ch_url} --to-url #{path} --yes))
      to_doris(c, side(duck(path), :source))
    end
  end

  defp to_doris(c, from) do
    assert {:ok, _} = Migrate.migrate_target(c.dst)
    to = side(c.dst, :target)

    try do
      assert {:ok, %{tables: tables}} = Migrate.copy(from, to, "r1", %{}, batch_rows: 4)
      assert tables["events"] == 7
      assert loaded(c.fsl, "events") == 7
      assert loaded(c.fsl, "user_properties") == 2

      rows = for l <- FakeStreamLoad.loads(c.fsl), l.table == "stage_events", r <- l.rows, do: r
      assert Enum.sort(Enum.map(rows, & &1["distinct_id"])) == ~w(e1 e2 e3 e4 e5 e6 e7)

      assert Enum.any?(
               FakeStreamLoad.loads(c.fsl),
               &(is_binary(&1.label) and &1.label =~ "ket_s_")
             )

      v = Migrate.verify(from, to, checksums: false)
      assert Enum.all?(v.tables, & &1.ok), inspect(Enum.reject(v.tables, & &1.ok))

      # only reads reached the source; the target got the bookkeeping table and its checkpoints
      sqls = for {:query, sql, _} <- FakeMySQL.statements(c.fe), do: sql
      assert Enum.any?(sqls, &(&1 =~ "CREATE TABLE IF NOT EXISTS ket_migrate_runs"))
      assert Enum.any?(sqls, &(&1 =~ "INSERT INTO ket_migrate_runs"))
    after
      Migrate.close(from)
      Migrate.close(to)
    end
  end

  defp loaded(fsl, table) do
    for l <- FakeStreamLoad.loads(fsl), l.table in [table, "stage_" <> table], reduce: 0 do
      n -> n + length(l.rows)
    end
  end

  # a Doris FE: migrations, counts from what Stream Load received, no checkpoints yet
  defp doris_answer(fsl, sql) do
    cond do
      sql =~ ~r/^SELECT version FROM/ ->
        {:rows, ["version"], []}

      sql =~ "column_name =" ->
        {:rows, ["count(*)"], [[0]]}

      sql =~ "SELECT md5 FROM" ->
        {:rows, ["md5"], []}

      m = Regex.run(~r/^SELECT count\(\*\) FROM `(\w+)`/, sql) ->
        {:rows, ["n"], [[loaded(fsl, List.last(m))]]}

      sql =~ "FROM ket_migrate_runs" ->
        {:rows, ~w(run_id table_name last_key rows_done batches done started_at), []}

      true ->
        {:ok, 0, 0}
    end
  end

  defp ms(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond)
  defp ms(%NaiveDateTime{} = t), do: t |> DateTime.from_naive!("Etc/UTC") |> ms()

  defp source_digest(c) do
    %{rows: rows} =
      Ch.query!(c.db.w, "SELECT count(), sum(cityHash64(uuid)) FROM #{c.db.db}.events")

    rows
  end
end
