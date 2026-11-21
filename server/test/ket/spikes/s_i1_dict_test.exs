defmodule Ket.Spikes.SI1DictTest do
  # Spike S-I1 (docs/spikes/S-I1-S-I3.md), functional half. Needs a single ClickHouse 25.8 node:
  #   KET_SPIKE_CH_PORT=19800 mix test --only ch_spike
  use ExUnit.Case, async: true

  alias Ket.Spikes.Identity

  @moduletag :ch_spike
  @moduletag timeout: 300_000

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @port String.to_integer(System.get_env("KET_SPIKE_CH_PORT", "19800"))
  @fast [lifetime: {1, 1}, update_lag: 1]

  setup do
    db = "si1_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, conn} = Ch.start_link(hostname: @host, port: @port, username: "ket", password: "ket")
    Identity.setup!(conn, db)

    on_exit(fn ->
      {:ok, c} = Ch.start_link(hostname: @host, port: @port, username: "ket", password: "ket")
      Ch.query!(c, "DROP FUNCTION IF EXISTS ket_canon_#{db}")
      Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
    end)

    %{conn: conn, db: db}
  end

  test "02 §7.1 as written: arbitrary version wins, unmerge and window expiry are missed",
       %{conn: conn, db: db} do
    versions!(conn, db, 1, 0..999, 3)
    Identity.dictionary!(conn, db, "d", [source: :plan, window: "8 SECOND"] ++ @fast)
    {total, ok} = correct(conn, db, "d")
    assert total == 1000 and ok < total

    # unmerge keys 0..99: the is_deleted row is filtered by the source WHERE, the old target stays
    t = versions!(conn, db, 2, 0..99, 1, deleted: true)
    await_refresh(conn, db, "d", t)

    assert %{rows: [[100]]} =
             Ch.query!(conn, """
             SELECT countIf(dictGetOrDefault('#{db}.d', 'to_user_id', tuple(k), k) != k)
             FROM (SELECT reinterpretAsUUID(sipHash128('k', number)) AS k FROM numbers(100))
             """)

    # rows that left the window stay loaded until a full reload
    Process.sleep(9_000)
    await_refresh(conn, db, "d", now(conn))
    assert element_count(conn, db, "d") == 1000
    Ch.query!(conn, "SYSTEM RELOAD DICTIONARY #{db}.d")
    assert element_count(conn, db, "d") == 0
  end

  for layout <- [:complex_key_hashed, :hashed_array, :env_hashed_array] do
    @tag layout: layout
    test "latest view source, #{layout}: versions, supersede, unmerge and new merges by UPDATE_FIELD",
         %{conn: conn, db: db, layout: layout} do
      versions!(conn, db, 1, 0..999, 3)
      Identity.dictionary!(conn, db, "d", [layout: layout] ++ @fast)
      assert correct(conn, db, "d", layout) == {1000, 1000}

      versions!(conn, db, 2, 0..299, 2)
      versions!(conn, db, 3, 300..399, 1, deleted: true)
      t = versions!(conn, db, 4, 1000..1099, 2)
      await_refresh(conn, db, "d", t)

      assert correct(conn, db, "d", layout) == {1100, 1100}
      assert element_count(conn, db, "d") == 1100

      # a simple-key HASHED_ARRAY with a UUID key is silently built as ComplexHashedArray
      type = if layout == :complex_key_hashed, do: "ComplexKeyHashed", else: "ComplexHashedArray"

      assert %{rows: [[^type]]} =
               Ch.query!(
                 conn,
                 "SELECT type FROM system.dictionaries WHERE database = '#{db}' AND name = 'd'"
               )
    end

    @tag layout: layout
    test "ket_canon over #{layout} returns the canonical id on generated events",
         %{conn: conn, db: db, layout: layout} do
      Identity.generate!(conn, db, rows: 8_000, envs: 2, users: 1_000, merge_every: 5)
      Identity.dictionary!(conn, db, "d", layout: layout)

      {args, key} =
        if layout == :env_hashed_array, do: {"(e, u)", "(e, u)"}, else: {"(u)", "tuple(u)"}

      Ch.query!(
        conn,
        "CREATE FUNCTION ket_canon_#{db} AS #{args} -> dictGetOrDefault('#{db}.d', 'to_user_id', #{key}, u)"
      )

      call =
        if layout == :env_hashed_array,
          do: "ket_canon_#{db}(env_id, user_id)",
          else: "ket_canon_#{db}(user_id)"

      # 2 envs × 1000 persons; the 400 merged ones also have a second (app user) id
      assert %{rows: [[2400, 2000, 0]]} =
               Ch.query!(conn, """
               SELECT uniqExact(user_id), uniqExact(#{call}),
                 countIf(#{call} != user_id AND user_id NOT IN (SELECT from_user_id FROM #{db}.user_id_overrides))
               FROM #{db}.events
               """)
    end
  end

  # Inserts `per_key` versions for each key in `keys` (round `r`, versions above any earlier round),
  # one insert (one part) per version and newest first, as out-of-order batchers would. Inside one
  # insert ReplacingMergeTree already dedups (`optimize_on_insert`), so the versions must be in separate parts.
  # Returns the server time after the inserts.
  defp versions!(conn, db, r, keys, per_key, opts \\ []) do
    for v <- per_key..1//-1 do
      Ch.query!(
        conn,
        """
        INSERT INTO #{db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
        SELECT reinterpretAsUUID(sipHash128('env', 0)), reinterpretAsUUID(sipHash128('k', number)),
          reinterpretAsUUID(sipHash128('to', {r:UInt64}, {v:UInt64}, number)), '', 'identify', {r:UInt64} * 1000 + {v:UInt64},
          {del:UInt8}, now64(3)
        FROM numbers({first:UInt64}, {n:UInt64})
        """,
        %{
          "first" => Enum.min(keys),
          "n" => Enum.count(keys),
          "r" => r,
          "v" => v,
          "del" => if(opts[:deleted], do: 1, else: 0)
        }
      )
    end

    now(conn)
  end

  # {keys, keys whose dictionary value is the latest version (an unmerged id maps to itself)}
  defp correct(conn, db, name, layout \\ :complex_key_hashed) do
    key =
      if layout == :env_hashed_array, do: "(env_id, from_user_id)", else: "tuple(from_user_id)"

    %{rows: [[total, ok]]} =
      Ch.query!(conn, """
      SELECT count(), countIf(got = want) FROM (
        SELECT argMax(if(is_deleted = 1, from_user_id, to_user_id), version) AS want,
          dictGetOrDefault('#{db}.#{name}', 'to_user_id', #{key}, toUUID('00000000-0000-0000-0000-000000000000')) AS got
        FROM #{db}.user_id_overrides GROUP BY env_id, from_user_id)
      """)

    {total, ok}
  end

  defp now(conn), do: hd(hd(Ch.query!(conn, "SELECT now()").rows))

  # waits for a refresh that started after `t` (dictionaries refresh in the background once loaded)
  defp await_refresh(conn, db, name, t, tries \\ 100) do
    %{rows: [[started]]} =
      Ch.query!(
        conn,
        "SELECT loading_start_time FROM system.dictionaries WHERE database = '#{db}' AND name = '#{name}'"
      )

    cond do
      NaiveDateTime.compare(started, t) == :gt ->
        :ok

      tries == 0 ->
        flunk("dictionary #{name} did not refresh")

      true ->
        Process.sleep(200)
        await_refresh(conn, db, name, t, tries - 1)
    end
  end

  defp element_count(conn, db, name) do
    hd(
      hd(
        Ch.query!(
          conn,
          "SELECT element_count FROM system.dictionaries WHERE database = '#{db}' AND name = '#{name}'"
        ).rows
      )
    )
  end
end
