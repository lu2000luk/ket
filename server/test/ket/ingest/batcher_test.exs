defmodule Ket.Ingest.BatcherTest do
  # Row encoding and the WAL → ClickHouse batchers against the dev ClickHouse: a fresh database migrated with
  # the real migrations, and the in-memory WAL log (`Ket.IngestWALLogFake`) or the real one (both named singletons,
  # hence async: false).
  use ExUnit.Case, async: false

  alias Ket.Analytics.CH.Migrator
  alias Ket.Ingest.{Batcher, Rows}
  alias Ket.Ingest.WAL.Log, as: RealLog
  alias Ket.IngestWALLogFake, as: Log

  @path Path.expand("../../../priv/ch/migrations", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, port: 18_123, username: "ket", password: "ket"]
  @pool :a23b_ch
  @zero "00000000-0000-0000-0000-000000000000"
  @ts 1_793_000_000_000
  @restore "RENAME TABLE events_down TO events"
  # the write freeze's flag (`Ket.Analytics.Freeze.frozen?/0`), set directly: no app DB here
  @freeze {Ket.Analytics.Freeze, :state}

  setup_all do
    db = "a23b_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, c} = Ch.start_link(@conn)

    Migrator.run(c,
      database: db,
      path: @path,
      canon_fn: "ket_canon_#{db}",
      dict_user: "ket",
      dict_password: "ket"
    )

    GenServer.stop(c)

    on_exit(fn ->
      {:ok, c} = Ch.start_link(@conn)
      Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
      Ch.query!(c, "DROP FUNCTION IF EXISTS ket_canon_#{db}")
    end)

    %{db: db}
  end

  setup %{db: db} do
    settings = [async_insert: 0, wait_end_of_query: 1]
    start_supervised!({Ch, @conn ++ [name: @pool, database: db, settings: settings]})
    start_supervised!({Log, self()})
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      [[:ket, :ingest, :batcher, :insert], [:ket, :ingest, :batcher, :dropped]],
      &__MODULE__.forward/4,
      test
    )

    on_exit(fn -> :telemetry.detach(id) end)

    env = Ket.ID.generate("env")
    {:ok, bin} = Ket.ID.decode(env, "env")
    %{db: db, env: env, env_uuid: Ecto.UUID.cast!(bin)}
  end

  def forward([_, _, _, :insert], m, meta, pid),
    do: send(pid, {:insert, meta.table, meta.result, m.rows})

  def forward([_, _, _, :dropped], m, meta, pid),
    do: send(pid, {:dropped, meta.table, meta.reason, m.rows})

  describe "rows" do
    test "the column lists match the migrated tables" do
      for t <- Rows.tables(), do: assert(Rows.verify(@pool, t) == :ok)
    end

    test "events: every column round-trips, edge values and sentinels included", ctx do
      props = %{
        "plan" => "pro",
        "n" => 42,
        "f" => 1.5,
        "ok" => true,
        "tags" => ["a", "b"],
        "nested" => %{"x" => %{"y" => "ü✓"}},
        "a.b" => 1,
        "a" => %{"b" => 2},
        "$current.url" => "u"
      }

      session = :crypto.strong_rand_bytes(16)

      full =
        ev("ünï ✓ event",
          ts: 10 ** 15,
          anon: "anon-1",
          app: "user@example.com",
          session: session,
          consent: 0xFFFF,
          props: Jason.encode!(props),
          verified: true,
          set: ~s({"plan":"pro"}),
          set_once: ~s({"first":"x"}),
          unset: ["old"]
        )

      extra =
        for {c, type} <- Enum.zip(Rows.columns(:events), Rows.types(:events)),
            c not in ~w(event distinct_id anonymous_id app_user_id properties user_set),
            type in ["String", "LowCardinality(String)"],
            into: %{},
            do: {String.to_atom(c), "#{c} ✓"}

      device = :crypto.strong_rand_bytes(16)

      extra =
        Map.merge(extra, %{
          device_id: device,
          client_id: device,
          is_bot: 1,
          ip: {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1},
          ts_offset_ms: -2_147_483_648,
          received_at: ~U[2026-11-21 10:00:00.123Z],
          retention_days: 0xFFFF,
          url: String.duplicate("u", 70_000)
        })

      minimal = ev("$pageview", props: nil)
      dup = ev("dup", props: ~s({"k":1,"k":2}))
      insert!(:events, ctx.env, [{full, extra}, minimal, dup])

      rows = select(ctx, :events, "ts, event")
      [r_min, r_dup, r_full] = rows
      assert Jason.decode!(r_full["properties"]) == props
      assert Jason.decode!(r_dup["properties"]) == %{"k" => 1}

      assert Map.delete(r_full, "properties") ==
               extra
               |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
               |> Map.merge(%{
                 "env_id" => ctx.env_uuid,
                 "ts" => "2299-12-31 23:59:59.999",
                 "event" => "ünï ✓ event",
                 "uuid" => uuid(elem(full, 7)),
                 "distinct_id" => "user@example.com",
                 "user_id" => user(ctx.env, :app_user, "user@example.com"),
                 "anonymous_id" => "anon-1",
                 "app_user_id" => "user@example.com",
                 "session_id" => uuid(session),
                 "device_id" => uuid(device),
                 "client_id" => uuid(device),
                 "user_set" =>
                   ~s({"set":{"plan":"pro"},"set_once":{"first":"x"},"unset":["old"]}),
                 "identity_verified" => "1",
                 "consent" => "65535",
                 "is_bot" => "1",
                 "ip" => "::ffff:127.0.0.1",
                 "ts_offset_ms" => "-2147483648",
                 "received_at" => "2026-11-21 10:00:00.123",
                 "retention_days" => "65535"
               })

      # absent values are sentinels (OD-65); received_at defaults to ts
      sentinels =
        for {c, type} <- Enum.zip(Rows.columns(:events), Rows.types(:events)), into: %{} do
          {c,
           case type do
             "UUID" -> @zero
             "IPv6" -> "::"
             "UInt" <> _ -> "0"
             "Int32" -> "0"
             _ -> ""
           end}
        end

      assert r_min ==
               Map.merge(sentinels, %{
                 "env_id" => ctx.env_uuid,
                 "ts" => "2026-10-26 07:33:20.000",
                 "received_at" => "2026-10-26 07:33:20.000",
                 "event" => "$pageview",
                 "uuid" => uuid(elem(minimal, 7)),
                 "distinct_id" => "anon-1",
                 "anonymous_id" => "anon-1",
                 "user_id" => user(ctx.env, :anonymous, "anon-1"),
                 "properties" => "{}",
                 "retention_days" => "365",
                 # 12 §9.3 (#243): an event without an import source was collected by an SDK
                 "source" => "sdk"
               })
    end

    test "out-of-range client timestamps are clamped to the DateTime64 range", ctx do
      [[_, at | _]] = Rows.rows(:events, ctx.env, ev("e", ts: -5))
      assert at == ~U[1970-01-01 00:00:00.000Z]

      # Date stops at 2149-06-06; a later ts must not wrap or fail the insert
      late = ev("$flag_exposure", ts: 10 ** 15, props: ~s({"$flag":"late"}))
      [[_, _, day | _]] = Rows.rows(:flag_exposures, ctx.env, late)
      assert day == ~D[2149-06-06]
      insert!(:flag_exposures, ctx.env, [late])
      insert!(:events, ctx.env, [ev("late", ts: 10 ** 15)])

      # a TTL merge must keep the clamped rows: `day/ts + retention_days` saturates instead of wrapping to 1970
      q("OPTIMIZE TABLE flag_exposures FINAL")
      q("OPTIMIZE TABLE events FINAL")
      assert [%{"day" => "2149-06-06"}] = select(ctx, :flag_exposures, "flag_key")
      assert [%{"ts" => "2299-12-31 23:59:59.999"}] = select(ctx, :events, "ts")
    end

    test "a non-JSON set (an old WAL record) is ignored, not a crash", ctx do
      [row] = Rows.rows(:events, ctx.env, ev("e", set: false, set_once: false))
      assert Enum.at(row, Enum.find_index(Rows.columns(:events), &(&1 == "user_set"))) == ""
    end

    test "$heatmap explodes into heatmap_points, $flag_exposure goes to flag_exposures", ctx do
      heat =
        ev("$heatmap",
          app: "u1",
          props:
            Jason.encode!(%{
              "$viewport_width" => 1300,
              "$current_url" => "https://shop.example/p/a?q=1",
              "$heatmap_points" => [
                [0, 0, 1],
                [1000, 4_294_967_295, 2],
                [1001, 5, 1],
                [5, 5, 3],
                "x"
              ]
            })
        )

      flag =
        ev("$flag_exposure",
          props:
            Jason.encode!(%{
              "$flag" => "checkout",
              "$variant" => true,
              "$flag_id" => Ket.ID.generate("flg"),
              "$rule_id" => "r1",
              "$flag_version" => 7
            })
        )

      no_key = ev("$flag_exposure", props: ~s({"$variant":"a"}))
      page = ev("$pageview")
      batch = [heat, flag, no_key, page]

      assert {1, _} = Rows.encode(:events, ctx.env, batch)
      assert {2, _} = Rows.encode(:heatmap_points, ctx.env, batch)
      assert {1, _} = Rows.encode(:flag_exposures, ctx.env, batch)
      for t <- Rows.tables(), do: insert!(t, ctx.env, batch)

      assert [p1, p2] = select(ctx, :heatmap_points, "x")

      assert %{
               "host" => "shop.example",
               "pathname" => "/p/a",
               "viewport_bucket" => "1280",
               "x" => "0",
               "y" => "0",
               "type" => "click",
               "uuid" => uuid(elem(heat, 7)),
               "user_id" => user(ctx.env, :app_user, "u1")
             } == Map.take(p1, ~w(host pathname viewport_bucket x y type uuid user_id))

      assert %{"x" => "1000", "y" => "4294967295", "type" => "rageclick"} =
               Map.take(p2, ~w(x y type))

      {:ok, {"flg", flag_bin}} = Ket.ID.decode(Jason.decode!(elem(flag, 8))["$flag_id"])
      flag_id = uuid(flag_bin)

      assert [
               %{
                 "flag_key" => "checkout",
                 "variant" => "true",
                 "day" => "2026-10-26",
                 "flag_id" => ^flag_id,
                 "experiment_id" => @zero,
                 "exposures" => "1",
                 "rule_id" => "r1",
                 "flag_version" => "7",
                 "distinct_id" => "anon-1",
                 "first_ts" => "2026-10-26 07:33:20.000"
               } = r
             ] = select(ctx, :flag_exposures, "flag_key")

      assert r["user_id"] == user(ctx.env, :anonymous, "anon-1")
    end

    test "$flag_eval_summary explodes $evals into flag_eval_counts at the minute (05 §2.4)",
         ctx do
      summary =
        ev("$flag_eval_summary",
          ts: @ts + 42_123,
          props:
            Jason.encode!(%{
              "$evals" => [
                %{"flag_key" => "checkout", "variant" => "on", "source" => "local", "evals" => 7},
                %{"flag_key" => "checkout", "variant" => "on", "source" => "local", "evals" => 3},
                %{"flag_key" => "size", "variant" => nil, "source" => "remote", "evals" => 2},
                %{"flag_key" => "", "variant" => "x", "evals" => 1},
                %{"flag_key" => "neg", "evals" => 0},
                "junk"
              ]
            })
        )

      assert Rows.table(summary) == :flag_eval_counts
      assert {3, _} = Rows.encode(:flag_eval_counts, ctx.env, [summary, ev("$pageview")])
      assert {0, _} = Rows.encode(:events, ctx.env, [summary])
      insert!(:flag_eval_counts, ctx.env, [summary])

      minute = (@ts + 42_123) |> div(60_000) |> Kernel.*(60_000)

      ts =
        minute |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M:%S.000")

      assert [
               %{"flag_key" => "checkout", "variant" => "on", "source" => "local", "evals" => n},
               %{
                 "flag_key" => "size",
                 "variant" => "",
                 "source" => "remote",
                 "evals" => "2",
                 "ts" => ^ts
               }
             ] =
               Ch.query!(
                 @pool,
                 "SELECT toString(flag_key), toString(variant), toString(source), toString(sum(evals)), " <>
                   "toString(ts) FROM flag_eval_counts WHERE env_id = '#{ctx.env_uuid}' " <>
                   "GROUP BY flag_key, variant, source, ts ORDER BY flag_key"
               ).rows
               |> Enum.map(&Map.new(Enum.zip(~w(flag_key variant source evals ts), &1)))

      assert n == "10"
    end
  end

  describe "batcher" do
    test "flushes by size at a record boundary, then on WAL notifications", ctx do
      pos = for _ <- 1..7, do: Log.append(ctx.env, [ev("$pageview")])
      batcher(:events, max_rows: 5, flush_ms: 60_000)

      assert_receive {:insert, :events, :ok, 5}, 5_000
      # the checkpoint is the resume point: the exclusive end of the 5th record
      p5 = Log.end_of(Enum.at(pos, 4))
      assert_received {:checkpoint, :ch_events, ^p5}
      assert count(ctx) == 5

      # 2 rows are buffered; 3 more arrive through {:wal_committed, ...}
      pos = pos ++ for(_ <- 1..3, do: Log.append(ctx.env, [ev("$pageview")]))
      assert_receive {:insert, :events, :ok, 5}, 5_000
      last = Log.end_of(List.last(pos))
      assert_received {:checkpoint, :ch_events, ^last}
      assert count(ctx) == 10
    end

    test "flushes by time", ctx do
      pos = for _ <- 1..3, do: Log.append(ctx.env, [ev("$pageview"), ev("$pageview")])
      batcher(:events, flush_ms: 50)

      assert_receive {:insert, :events, :ok, 6}, 5_000
      last = Log.end_of(List.last(pos))
      assert_received {:checkpoint, :ch_events, ^last}
      assert count(ctx) == 6
    end

    @tag capture_log: true
    test "while ClickHouse refuses inserts it retries, holds the checkpoint and stops reading ahead",
         ctx do
      Ch.query!(@pool, "RENAME TABLE events TO events_down")

      on_exit(fn ->
        {:ok, c} = Ch.start_link(@conn ++ [database: ctx.db])
        if Ch.query!(c, "EXISTS TABLE events_down").rows == [[1]], do: Ch.query!(c, @restore)
      end)

      # read in one go: batch 1 in flight, batch 2 buffered, records 7..10 left in the WAL
      for _ <- 1..10, do: Log.append(ctx.env, [ev("$pageview")])
      pid = batcher(:events, max_rows: 3, flush_ms: 20)

      assert_receive {:insert, :events, :error, 3}, 5_000
      assert_receive {:insert, :events, :error, 3}, 5_000
      assert Log.checkpoints()[:ch_events] == {0, 0}
      st = :sys.get_state(pid)
      assert st.inflight.batch.rows == 3 and st.buf.rows == 3
      # readiness: busy without a completed insert past the threshold
      assert {:stuck, stuck} = Batcher.health(1)
      assert :events in stuck

      Ch.query!(@pool, @restore)
      await_checkpoint(:ch_events, Log.head())
      assert count(ctx) == 10
      assert Batcher.health(60_000) == :ok
      Ch.query!(@pool, "OPTIMIZE TABLE events FINAL")
      assert count(ctx) == 10
    end

    # review fix (#200): while frozen a retry starts no insert, so nothing lands behind a migration's copy
    @tag capture_log: true
    test "a frozen batcher's retry waits for the unfreeze", ctx do
      Ch.query!(@pool, "RENAME TABLE events TO events_down")
      on_exit(fn -> :persistent_term.erase(@freeze) end)

      on_exit(fn ->
        {:ok, c} = Ch.start_link(@conn ++ [database: ctx.db])
        if Ch.query!(c, "EXISTS TABLE events_down").rows == [[1]], do: Ch.query!(c, @restore)
      end)

      for _ <- 1..3, do: Log.append(ctx.env, [ev("$pageview")])
      pid = batcher(:events, max_rows: 3, flush_ms: 20)
      assert_receive {:insert, :events, :error, 3}, 5_000

      :persistent_term.put(@freeze, %{by: "test", since: DateTime.utc_now()})
      assert :ok = GenServer.call(pid, :quiesce, 30_000)
      Ch.query!(@pool, @restore)

      send(pid, :retry)
      assert :sys.get_state(pid).inflight.task == nil
      assert count(ctx) == 0

      :persistent_term.erase(@freeze)
      send(pid, :retry)
      assert_receive {:insert, :events, :ok, 3}, 5_000
      assert count(ctx) == 3
    end

    @tag capture_log: true
    test "a crash between insert and checkpoint re-inserts the same range without duplicates",
         ctx do
      pos = for _ <- 1..4, do: Log.append(ctx.env, [ev("$pageview")])

      # registered up front, so the crash hits the checkpoint after the insert, not the batcher's first one
      :ok = Log.checkpoint(:ch_events, {0, 0})
      Log.crash_checkpoints(1, :ch_events)
      batcher(:events, max_rows: 4, flush_ms: 60_000)

      # the first insert's checkpoint raised; the restarted batcher replays the same range with the same token
      assert_receive {:insert, :events, :ok, 4}, 5_000
      last = Log.end_of(List.last(pos))
      assert_received {:checkpoint, :ch_events, ^last}
      assert count(ctx) == 4

      # a replay cut differently (other token) lands as duplicates that ReplacingMergeTree collapses
      batcher(:events, consumer: :replay, max_rows: 2, flush_ms: 60_000)
      await_checkpoint(:replay, Log.head())
      Ch.query!(@pool, "OPTIMIZE TABLE events FINAL")
      assert count(ctx) == 4
    end

    @tag capture_log: true
    test "bad data never blocks the table: bad events are skipped, rejected rows bisected out",
         ctx do
      Log.append(ctx.env, [ev("$pageview"), {"broken"}])
      Log.append("env_bogus", [ev("$pageview")])
      Log.append(ctx.env, [ev("$pageview"), ev("bad", props: "{not json"), ev("$pageview")])

      # 101 months in one insert block: ClickHouse refuses it (too many partitions), its halves go in
      Log.append(ctx.env, for(m <- 0..100, do: ev("m", ts: @ts + m * 31 * 86_400_000)))
      Log.append(ctx.env, [ev("$pageview", set: false)])

      batcher(:events, flush_ms: 20)
      await_checkpoint(:ch_events, Log.head())

      assert count(ctx) == 1 + 2 + 101 + 1
      assert_received {:dropped, :events, :encode, 1}
      assert_received {:dropped, :events, :encode, 1}
      assert_received {:dropped, :events, :rejected, 1}
      refute_received {:dropped, _, _, _}

      # each drop is an ingest warning (written in the background)
      assert eventually(fn ->
               q(
                 "SELECT code, count FROM ingest_warnings WHERE env_id = '#{ctx.env_uuid}' ORDER BY code"
               ) == [["batch_rejected", 1], ["encode_failed", 1]]
             end)
    end

    @tag capture_log: true
    test "a crash between insert and checkpoint replays the same cut: no duplicates in any table",
         ctx do
      heat = fn ->
        ev("$heatmap", props: ~s({"$viewport_width":400,"$heatmap_points":[[1,2,1]]}))
      end

      flag = fn -> ev("$flag_exposure", props: ~s({"$flag":"f"})) end
      two = fn -> for _ <- 1..2, do: Log.append(ctx.env, [heat.(), flag.()]) end

      two.()

      for t <- [:heatmap_points, :flag_exposures] do
        # registered up front, so the crash hits the checkpoint after the insert
        :ok = Log.checkpoint(:"ch_#{t}", {0, 0})
        Log.crash_checkpoints(1, :"ch_#{t}", true)
        batcher(t, flush_ms: 20)

        # more records arrive before the crash: a replay read in one go would be a bigger batch, a new token
        assert_receive {:crashing, pid}, 5_000
        two.()
        send(pid, :go)
        await_checkpoint(:"ch_#{t}", Log.head())
      end

      # the heatmap batcher read the flag phase's records too
      await_checkpoint(:ch_heatmap_points, Log.head())

      assert q("SELECT count() FROM heatmap_points WHERE env_id = '#{ctx.env_uuid}'") == [[6]]

      assert q("SELECT sum(exposures) FROM flag_exposures WHERE env_id = '#{ctx.env_uuid}'") ==
               [[6]]
    end

    test "each table's batcher takes its own rows and checkpoints ranges without any", ctx do
      heat = ev("$heatmap", props: ~s({"$viewport_width":400,"$heatmap_points":[[1,2,1]]}))
      flag = ev("$flag_exposure", props: ~s({"$flag":"f"}))
      Log.append(ctx.env, [ev("$pageview"), heat, flag])
      Log.append(ctx.env, [ev("$pageview")])

      for t <- Rows.tables(), do: batcher(t, flush_ms: 20)
      for t <- Rows.tables(), do: await_checkpoint(:"ch_#{t}", Log.head())

      assert count(ctx) == 2
      assert q("SELECT count() FROM heatmap_points WHERE env_id = '#{ctx.env_uuid}'") == [[1]]
      assert q("SELECT count() FROM flag_exposures WHERE env_id = '#{ctx.env_uuid}'") == [[1]]
    end
  end

  describe "batcher on the real WAL log" do
    @describetag :tmp_dir
    @describetag :capture_log

    setup %{tmp_dir: dir} do
      start_supervised!({RealLog, dir: dir, disk_free: fn _ -> nil end})
      :ok
    end

    # regression: the checkpoint is the log's exclusive resume point, so a restart neither skips nor repeats a record
    test "a restart resumes exactly at the checkpoint", ctx do
      for _ <- 1..5, do: {:ok, _} = RealLog.append(ctx.env, [ev("$pageview")])
      real_batcher(max_rows: 2, flush_ms: 20)
      await_caught_up(:ch_events)
      stop_supervised!({Batcher, :events})

      for _ <- 1..5, do: {:ok, _} = RealLog.append(ctx.env, [ev("$pageview")])
      real_batcher(max_rows: 3, flush_ms: 20)
      await_caught_up(:ch_events)

      # no OPTIMIZE: every row landed exactly once
      assert count(ctx) == 10
      assert q("SELECT uniqExact(uuid) FROM events WHERE env_id = '#{ctx.env_uuid}'") == [[10]]
    end

    test "a graceful stop flushes the buffered rows and checkpoints them", ctx do
      for _ <- 1..3, do: {:ok, _} = RealLog.append(ctx.env, [ev("$pageview")])
      pid = real_batcher(flush_ms: 60_000)
      assert :sys.get_state(pid).buf.rows == 3
      assert RealLog.checkpoints()[:ch_events] == {0, 0}

      stop_supervised!({Batcher, :events})
      assert count(ctx) == 3
      assert RealLog.checkpoints()[:ch_events] == head()
    end

    # review fix (#200): a node stopped while frozen leaves its buffer to the WAL instead of writing the old backend
    test "a graceful stop while frozen flushes nothing", ctx do
      for _ <- 1..3, do: {:ok, _} = RealLog.append(ctx.env, [ev("$pageview")])
      pid = real_batcher(flush_ms: 60_000)
      assert :sys.get_state(pid).buf.rows == 3

      :persistent_term.put(@freeze, %{by: "test", since: DateTime.utc_now()})
      on_exit(fn -> :persistent_term.erase(@freeze) end)
      stop_supervised!({Batcher, :events})
      assert count(ctx) == 0
      assert RealLog.checkpoints()[:ch_events] == {0, 0}
    end
  end

  defp real_batcher(opts) do
    start_supervised!({Batcher, [table: :events, log: RealLog, conn: @pool] ++ opts})
  end

  defp head do
    {:ok, head} = RealLog.subscribe(self())
    head
  end

  defp await_caught_up(consumer) do
    if Map.get(RealLog.checkpoints(), consumer) == head() do
      :ok
    else
      assert_receive {:insert, _, :ok, _}, 10_000
      await_caught_up(consumer)
    end
  end

  defp batcher(table, opts) do
    opts = [table: table, log: Log, conn: @pool] ++ opts
    start_supervised!(Supervisor.child_spec({Batcher, opts}, id: make_ref()))
  end

  defp await_checkpoint(consumer, pos) do
    receive do
      {:checkpoint, ^consumer, ^pos} -> :ok
      {:checkpoint, ^consumer, _} -> await_checkpoint(consumer, pos)
    after
      10_000 -> flunk("no checkpoint #{inspect(pos)} for #{consumer}")
    end
  end

  defp ev(name, opts \\ []) do
    {name, Keyword.get(opts, :ts, @ts), Keyword.get(opts, :anon, "anon-1"), opts[:app],
     opts[:session], nil, Keyword.get(opts, :consent, 0), :crypto.strong_rand_bytes(16),
     Keyword.get(opts, :props, "{}"), opts[:set], opts[:set_once], Keyword.get(opts, :unset, []),
     [], Keyword.get(opts, :verified, false)}
  end

  defp insert!(table, env, events) do
    {_n, data} = Rows.encode(table, env, events)

    :ok =
      Ket.CH.insert_rowbinary(Atom.to_string(table), Rows.columns(table), data,
        conn: @pool,
        settings: Rows.settings(table)
      )
  end

  # every column as its ClickHouse string form, keyed by name
  defp select(ctx, table, order) do
    cols = Rows.columns(table)
    exprs = Enum.map_join(cols, ", ", &"toString(#{&1})")
    sql = "SELECT #{exprs} FROM #{table} WHERE env_id = '#{ctx.env_uuid}' ORDER BY #{order}"
    rows = Ch.query!(@pool, sql, [], settings: [json_type_escape_dots_in_keys: 1]).rows
    for r <- rows, do: Map.new(Enum.zip(cols, r))
  end

  defp count(ctx) do
    [[n]] = q("SELECT count() FROM events WHERE env_id = '#{ctx.env_uuid}'")
    n
  end

  defp q(sql), do: Ch.query!(@pool, sql).rows

  # a background write: poll (bounded) instead of sleeping for a fixed time
  defp eventually(fun, n \\ 100) do
    cond do
      fun.() ->
        true

      n == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(fun, n - 1)
    end
  end

  defp uuid(bin), do: Ecto.UUID.cast!(bin)

  defp user(env, kind, id) do
    {:ok, {"usr", bin}} = env |> Ket.ID.derive_user(kind, id) |> Ket.ID.decode()
    uuid(bin)
  end
end
