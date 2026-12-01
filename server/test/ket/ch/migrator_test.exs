defmodule Ket.Analytics.CH.MigratorTest do
  use ExUnit.Case, async: true

  alias Ket.Analytics.CH.Migrator

  @path Path.expand("../../support/ch_migrations", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, port: 18_123, username: "ket", password: "ket"]

  @moduletag :tmp_dir

  test "render expands single-node and cluster variables" do
    sql = "{engine}MergeTree {on_cluster} {database} {cluster}"
    assert Migrator.render(sql, Migrator.vars("d", nil)) == "MergeTree  d "
    assert Migrator.render(sql, Migrator.vars("d", "c")) == "ReplicatedMergeTree ON CLUSTER c d c"
  end

  test "render is single pass: a value containing a placeholder is not re-expanded" do
    vars = Map.put(Migrator.vars("d", nil), "dict_password", "p{engine}w")
    assert Migrator.render("'{dict_password}' {database}", vars) == "'p{engine}w' d"

    assert_raise ArgumentError, ~r/unknown migration variable/, fn ->
      Migrator.render("{typo}", vars)
    end
  end

  test "rejects unsafe identifiers" do
    assert_raise ArgumentError, fn -> Migrator.run(self(), database: "a; DROP", path: @path) end
  end

  test "comment-only statements are skipped", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "0001_a.sql"), "-- header\nSELECT 1;\n-- trailing\n")
    db = "r7_stmt_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, conn} = Ch.start_link(@conn)
    on_exit(fn -> drop(db) end)
    assert Migrator.run(conn, database: db, path: dir) == [1]
  end

  test "applies on a single node with plain engines and is idempotent" do
    db = "r7_ch_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, conn} = Ch.start_link(@conn)
    on_exit(fn -> drop(db) end)

    assert Migrator.run(conn, database: db, path: @path) == [1]
    assert Migrator.run(conn, database: db, path: @path) == []

    assert %{rows: [[1]]} = Ch.query!(conn, "SELECT count() FROM #{db}.probe")

    assert %{rows: [["ReplacingMergeTree"]]} =
             Ch.query!(
               conn,
               "SELECT engine FROM system.tables WHERE database = '#{db}' AND name = 'probe'"
             )

    assert %{rows: [[1, "template_probe"]]} =
             Ch.query!(conn, "SELECT version, name FROM #{db}.schema_migrations")
  end

  test "cluster_only statements are skipped on a single node", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "0001_a.sql"), "-- ket:cluster_only
SELECT * FROM nonexistent_t;
SELECT 1;
")
    db = "r7_co_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, conn} = Ch.start_link(@conn)
    on_exit(fn -> drop(db) end)
    assert Migrator.run(conn, database: db, path: dir) == [1]
  end

  test "cluster_only matches only its own comment line, not a mention", %{tmp_dir: dir} do
    File.write!(
      Path.join(dir, "0001_a.sql"),
      "-- see ket:cluster_only in the docs
CREATE TABLE IF NOT EXISTS {database}.t (x UInt8) ENGINE = Memory;
"
    )

    db = "r7_co2_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, conn} = Ch.start_link(@conn)
    on_exit(fn -> drop(db) end)
    assert Migrator.run(conn, database: db, path: dir) == [1]

    assert %{rows: [[1]]} =
             Ch.query!(
               conn,
               "SELECT count() FROM system.tables WHERE database = '#{db}' AND name = 't'"
             )
  end

  test "a failing statement does not leak the dictionary password", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "0001_a.sql"), "SELECT '{dict_password}' FROM nonexistent_t;
")
    db = "r7_pw_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, conn} = Ch.start_link(@conn)
    on_exit(fn -> drop(db) end)

    e =
      assert_raise RuntimeError, fn ->
        Migrator.run(conn, database: db, path: dir, dict_password: "s3cr3t-pw")
      end

    refute e.message =~ "s3cr3t-pw"
  end

  defp drop(db) do
    {:ok, conn} = Ch.start_link(@conn)
    Ch.query!(conn, "DROP DATABASE IF EXISTS #{db}")
  end
end
