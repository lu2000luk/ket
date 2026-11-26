defmodule Ket.Analytics.CH.MigratorClusterTest do
  # Needs deploy/compose/ch-cluster.yml: mix test --include ch_cluster
  use ExUnit.Case, async: true

  alias Ket.Analytics.CH.Migrator

  @moduletag :ch_cluster

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, username: "ket", password: "ket"]

  test "applies on a 3-replica cluster with replicated engines" do
    db = "r7_cl_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"

    [c1, c2, c3] =
      for port <- 19_123..19_125, do: elem(Ch.start_link(Keyword.put(@conn, :port, port)), 1)

    path = Path.expand("../../support/ch_migrations", __DIR__)

    on_exit(fn ->
      {:ok, c} = Ch.start_link(Keyword.put(@conn, :port, 19_123))
      Ch.query!(c, "DROP DATABASE IF EXISTS #{db} ON CLUSTER ket_cluster SYNC")
    end)

    assert Migrator.run(c1, database: db, cluster: "ket_cluster", path: path) == [1]
    assert Migrator.run(c1, database: db, cluster: "ket_cluster", path: path) == []

    for conn <- [c2, c3] do
      Ch.query!(conn, "SYSTEM SYNC REPLICA #{db}.probe")
      Ch.query!(conn, "SYSTEM SYNC REPLICA #{db}.schema_migrations")

      assert %{rows: [["ReplicatedReplacingMergeTree"]]} =
               Ch.query!(
                 conn,
                 "SELECT engine FROM system.tables WHERE database = '#{db}' AND name = 'probe'"
               )

      assert %{rows: [[1, "template_probe"]]} =
               Ch.query!(conn, "SELECT version, name FROM #{db}.schema_migrations")

      assert %{rows: [["cluster=ket_cluster"]]} = Ch.query!(conn, "SELECT note FROM #{db}.probe")
    end
  end
end
