defmodule Ket.Spikes.S8SquashTest do
  # Spike S8 (docs/spikes/S8.md), functional half. Needs deploy/compose/ch-cluster.yml:
  #   mix test --only ch_cluster
  use ExUnit.Case, async: true

  alias Ket.Spikes.Identity

  @moduletag :ch_cluster
  @moduletag timeout: 600_000

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, username: "ket", password: "ket"]
  @gen [rows: 40_000, envs: 2, users: 1_000, merge_every: 5]
  # 2 envs × 1000 users / 5
  @merges 400

  setup do
    db = "s8_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"

    conns =
      for port <- 19_123..19_125, do: elem(Ch.start_link(Keyword.put(@conn, :port, port)), 1)

    on_exit(fn ->
      {:ok, c} = Ch.start_link(Keyword.put(@conn, :port, 19_123))
      Ch.query!(c, "DROP DATABASE IF EXISTS #{db} ON CLUSTER ket_cluster SYNC")
    end)

    %{db: db, conns: conns}
  end

  test "ALTER UPDATE literal mapping: one mutation per partition, identical on all replicas",
       %{db: db, conns: [c1 | _] = conns} do
    Identity.setup!(c1, db, cluster: "ket_cluster")
    Identity.generate!(c1, db, @gen)
    sync!(conns, db)

    expected = Identity.checksum(c1, db, canonical: true)
    refute Identity.checksum(c1, db) == expected

    result = Identity.squash!(c1, db, cluster: "ket_cluster", replicas: conns)

    assert result.overrides == @merges
    assert length(result.partitions) >= 3
    assert result.statements == length(result.partitions)

    sync!(conns, db)

    # ON CLUSTER on a Replicated table still yields one replicated mutation per partition.
    [m1, m2, m3] =
      for c <- conns do
        Ch.query!(
          c,
          "SELECT mutation_id, cityHash64(command), is_done FROM system.mutations WHERE database = {d:String} AND table = 'events' ORDER BY mutation_id",
          %{"d" => db}
        ).rows
      end

    assert length(m1) == length(result.partitions)
    assert m1 == m2 and m2 == m3
    assert Enum.all?(m1, fn [_, _, done] -> done == 1 end)

    for c <- conns, do: assert(Identity.checksum(c, db) == expected)
    assert parts(conns, db) |> Enum.uniq() |> length() == 1

    assert %{rows: [[0]]} =
             Ch.query!(c1, "SELECT count() FROM #{db}.user_id_overrides FINAL WHERE squashed = 0")

    # a second run finds nothing to do
    assert %{overrides: 0, statements: 0} = Identity.squash!(c1, db, replicas: conns)
  end

  test "lightweight UPDATE (patch parts, beta on 25.8): replicated, read-correct, merged away",
       %{db: db, conns: [c1 | _] = conns} do
    Identity.setup!(c1, db, cluster: "ket_cluster", lightweight: true)
    Identity.generate!(c1, db, @gen)
    sync!(conns, db)
    expected = Identity.checksum(c1, db, canonical: true)

    result = Identity.squash!(c1, db, mode: :lightweight, replicas: conns)
    assert result.statements == length(result.partitions)
    sync!(conns, db)

    # no mutation; patch parts replicate like inserts and are applied on read (also with FINAL)
    for c <- conns do
      assert %{rows: [[0]]} =
               Ch.query!(c, "SELECT count() FROM system.mutations WHERE database = {d:String}", %{
                 "d" => db
               })

      assert Identity.checksum(c, db) == expected

      assert %{rows: [[n, _]]} =
               Ch.query!(
                 c,
                 "SELECT count(), groupBitXor(cityHash64(uuid, user_id)) FROM #{db}.events FINAL"
               )

      assert n > 0
    end

    patches =
      for p <- parts(conns, db),
          do: Enum.filter(p, fn [name, _] -> String.starts_with?(name, "patch-") end)

    assert hd(patches) != [] and patches |> Enum.uniq() |> length() == 1

    # OPTIMIZE FINAL applies the patches into the base parts and drops them
    Ch.query!(c1, "OPTIMIZE TABLE #{db}.events FINAL", [], settings: [alter_sync: 2])
    sync!(conns, db)

    for c <- conns do
      assert %{rows: [[_, sum]]} =
               Ch.query!(
                 c,
                 "SELECT count(), groupBitXor(cityHash64(uuid, user_id)) FROM #{db}.events SETTINGS apply_patch_parts = 0"
               )

      assert sum == elem(expected, 1)
    end
  end

  defp sync!(conns, db) do
    for c <- conns,
        t <- ["events", "user_id_overrides"],
        do: Ch.query!(c, "SYSTEM SYNC REPLICA #{db}.#{t}")
  end

  defp parts(conns, db) do
    for c <- conns do
      Ch.query!(
        c,
        "SELECT name, hash_of_all_files FROM system.parts WHERE database = {d:String} AND table = 'events' AND active ORDER BY name",
        %{"d" => db}
      ).rows
    end
  end
end
