defmodule Ket.Users.Jobs.SquashTest do
  # The 02 §8.4 squash on a fresh ClickHouse database migrated with the real migrations (Ket.QueryFixture).
  # ClickHouse only: it seeds and asserts with ClickHouse mutations below Ket.Analytics; the DuckDB squash is tested
  # by #195's store tests.
  use Ket.AnalyticsCase, async: true, backends: [:clickhouse]

  alias Ket.QueryFixture, as: F
  alias Ket.Users.Jobs.Squash

  @months ["2026-08-10 10:00:00", "2026-09-10 10:00:00", "2026-10-10 10:00:00"]

  setup do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx, opts: [conn: fx.w, database: fx.db, cluster: nil, poll_ms: 20]}
  end

  # users 1..6 in every month; 1 → 2 and 3 → 4 are due, 5 → 6 is too fresh (created now); the other env has a
  # user with the id of user 1 that must not move
  defp seed(fx) do
    F.events(
      fx,
      for {ts, m} <- Enum.with_index(@months), u <- 1..6 do
        {"e#{m}_#{u}", u, "view", ts, []}
      end ++ for(ts <- @months, do: {"o_#{ts}", 1, "view", ts, env: F.other_env()})
    )

    override(fx, 1, 2, "now64(3) - INTERVAL 2 HOUR")
    override(fx, 3, 4, "now64(3) - INTERVAL 2 HOUR")
    override(fx, 5, 6, "now64(3)")
    reload(fx)
  end

  defp override(fx, from, to, created_at, extra \\ []) do
    Ch.query!(fx.w, """
    INSERT INTO #{fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version,
      squashed, created_at)
    SELECT toUUID('#{extra[:env] || F.env()}'), toUUID('#{F.uuid(from)}'), toUUID('#{F.uuid(to)}'), 'd#{from}',
      'identify', #{extra[:version] || 1}, #{extra[:squashed] || 0}, #{created_at}
    """)
  end

  defp reload(fx), do: Ch.query!(fx.w, "SYSTEM RELOAD DICTIONARY #{fx.db}.user_overrides_dict")

  defp q(fx, sql), do: Ch.query!(fx.w, sql).rows

  # what insights see: per env, events per canonical user
  defp canon_counts(fx),
    do:
      q(fx, """
      SELECT toString(env_id), toString(#{fx.canon}(user_id)) AS u, count() FROM #{fx.db}.events
      GROUP BY env_id, u ORDER BY env_id, u
      """)

  defp raw_users(fx, env \\ F.env()),
    do:
      q(fx, """
      SELECT DISTINCT toString(user_id) FROM #{fx.db}.events WHERE env_id = toUUID('#{env}') ORDER BY 1
      """)
      |> List.flatten()

  # only the squash's per-partition statements: migrations' MODIFY TTL leaves a MATERIALIZE TTL mutation too
  defp mutations(fx),
    do:
      q(fx, """
      SELECT extract(command, 'PARTITION ID \\'([0-9]+)\\'') AS p FROM system.mutations
      WHERE database = '#{fx.db}' AND table = 'events' AND p != '' ORDER BY mutation_id
      """)
      |> List.flatten()

  defp pending(fx),
    do:
      q(fx, """
      SELECT toString(from_user_id) FROM #{fx.db}.user_id_overrides FINAL WHERE squashed = 0 ORDER BY 1
      """)
      |> List.flatten()

  test "rewrites merged ids in every partition, one mutation each, keeping ket_canon counts", %{
    fx: fx,
    opts: opts
  } do
    seed(fx)
    before = canon_counts(fx)

    assert {:ok, %{partitions: ["202608", "202609", "202610"], statements: 3, overrides: 2}} =
             Squash.run(opts)

    assert mutations(fx) == ["202608", "202609", "202610"]
    # 1 and 3 are gone, 5 waits for its hour, the other env's user 1 did not move
    assert raw_users(fx) == Enum.map([2, 4, 5, 6], &F.uuid/1)
    assert raw_users(fx, F.other_env()) == [F.uuid(1)]
    assert canon_counts(fx) == before
    assert pending(fx) == [F.uuid(5)]

    # the squash marker does not change the mapping: the dictionary still resolves 1 → 2
    assert [[1]] = q(fx, "SELECT #{fx.canon}(toUUID('#{F.uuid(1)}')) = toUUID('#{F.uuid(2)}')")

    # a second run finds nothing: no statement, no mutation
    assert {:ok, %{partitions: [], statements: 0, overrides: 0}} = Squash.run(opts)
    assert length(mutations(fx)) == 3
    assert canon_counts(fx) == before
  end

  test "a resumed run issues statements only for what the crash left", %{fx: fx, opts: opts} do
    seed(fx)
    before = canon_counts(fx)
    at = DateTime.utc_now()

    # the run crashed right after its 2026-08 statement
    pairs = [{F.env(), F.uuid(1), F.uuid(2)}, {F.env(), F.uuid(3), F.uuid(4)}]
    Ch.query!(fx.w, Squash.statement(fx.db, "202608", pairs), [], settings: [mutations_sync: 2])

    assert {:ok, %{partitions: ["202609", "202610"], statements: 2, overrides: 2}} =
             Squash.run([at: at] ++ opts)

    assert Enum.sort(mutations(fx)) == ["202608", "202609", "202610"]
    assert raw_users(fx) == Enum.map([2, 4, 5, 6], &F.uuid/1)
    assert canon_counts(fx) == before
    assert pending(fx) == [F.uuid(5)]
  end

  test "late events of squashed overrides in the current month, and overrides past the dictionary window",
       %{
         fx: fx,
         opts: opts
       } do
    now = Calendar.strftime(DateTime.utc_now(), "%Y-%m-%d %H:%M:%S")
    # 7 → 8 was squashed long ago; a stale tab still sends events as 7 this month
    override(fx, 7, 8, "now64(3) - INTERVAL 100 DAY", version: 2, squashed: 1)
    # 9 → 8 is older than the 90-day window: the dictionary never loads it
    override(fx, 9, 8, "now64(3) - INTERVAL 100 DAY")
    F.events(fx, [{"late", 7, "view", now, []}, {"old", 9, "view", "2026-08-01 10:00:00", []}])
    reload(fx)

    assert [[0]] =
             q(
               fx,
               "SELECT dictHas('#{fx.db}.user_overrides_dict', tuple(toUUID('#{F.uuid(9)}')))"
             )

    assert {:ok, %{statements: 2, overrides: 1}} = Squash.run(opts)
    assert raw_users(fx) == [F.uuid(8)]
    assert pending(fx) == []
  end

  test "user properties of merged ids move to the canonical id", %{fx: fx, opts: opts} do
    seed(fx)

    F.user_props(fx, [
      {1, "plan", "pro", "string", 5},
      {2, "plan", "free", "string", 3},
      {1, "a", "x", "string", 1}
    ])

    assert {:ok, _} = Squash.run(opts)

    assert q(fx, """
           SELECT toString(user_id), key, argMax(value, version) FROM #{fx.db}.user_properties
           GROUP BY user_id, key ORDER BY key
           """) == [[F.uuid(2), "a", "x"], [F.uuid(2), "plan", "pro"]]
  end

  test "a running events mutation snoozes the run, a failed one fails it until killed", %{
    fx: fx,
    opts: opts
  } do
    F.events(fx, [{"x", 1, "view", "2026-08-01 10:00:00", []}])

    Ch.query!(fx.w, "ALTER TABLE #{fx.db}.events UPDATE user_id = toUUID(event) WHERE 1", [],
      settings: [mutations_sync: 0]
    )

    assert {:error, "events mutation failed: " <> _} = wait_failed(fn -> Squash.run(opts) end)
    Ch.query!(fx.w, "KILL MUTATION WHERE database = '#{fx.db}' SYNC")
    assert {:ok, _} = Squash.run(opts)
  end

  # ClickHouse records the failure after the first try of the mutation
  defp wait_failed(fun, tries \\ 100) do
    case fun.() do
      {:snooze, _} when tries > 0 -> Process.sleep(50) && wait_failed(fun, tries - 1)
      other -> other
    end
  end
end
