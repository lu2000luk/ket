defmodule Ket.Ingest.WALChaosTest do
  # Ingest under load through the real edge router into the disk WAL, batchers to a real ClickHouse database;
  # ClickHouse goes away (the events table is renamed), the batchers and the log are killed mid-run, each batcher
  # once exactly between a successful insert and its checkpoint, and poison records land in the WAL. Then
  # everything comes back: every acknowledged event is in `events`, `heatmap_points` and `flag_exposures` exactly
  # once, without OPTIMIZE (02 §6.7: replays reuse their dedup token), and the poison never stops a table.
  #
  # KET_WAL_CHAOS_OUTAGE_S sets the outage (default 3 s), KET_WAL_CHAOS_PAUSE_MS a pause between a writer's
  # batches (default 0: flat out); server/bench/wal_chaos.sh runs the 10-minute version.
  # Swaps the node's WAL sink and starts the named log: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Analytics.CH.Migrator
  alias Ket.Ingest.{Batcher, RateLimit, Rows, WAL}
  alias Ket.Ingest.WAL.Log
  alias Ket.{Keys, Tenancy}

  @outage_s String.to_integer(System.get_env("KET_WAL_CHAOS_OUTAGE_S", "3"))
  @pause_ms String.to_integer(System.get_env("KET_WAL_CHAOS_PAUSE_MS", "0"))
  @writers 4
  # per batch: pageviews, then one $heatmap (one point) and one $flag_exposure (its own flag key)
  @pageviews 18

  @moduletag :wal_chaos
  @moduletag :capture_log
  @moduletag timeout: (@outage_s + 120) * 1000

  @path Path.expand("../../../priv/ch/migrations", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, port: 18_123, username: "ket", password: "ket"]
  @pool :wal_chaos_ch

  defmodule ChaosLog do
    @moduledoc false
    # Ket.Ingest.WAL.Log for the batchers; an armed consumer's next checkpoint (the one after an insert: every
    # record has rows for every table) kills the batcher before it is written
    alias Ket.Ingest.WAL.Log

    def arm(consumers, owner),
      do: :persistent_term.put(__MODULE__, {MapSet.new(consumers), owner})

    defdelegate subscribe(pid), to: Log
    defdelegate checkpoints(), to: Log
    defdelegate read_range(from, to, max), to: Log

    def checkpoint(consumer, pos) do
      {armed, owner} = :persistent_term.get(__MODULE__, {MapSet.new(), nil})

      if MapSet.member?(armed, consumer) do
        arm(MapSet.delete(armed, consumer), owner)
        send(owner, {:killed_before_checkpoint, consumer})
        Process.exit(self(), :kill)
      end

      Log.checkpoint(consumer, pos)
    end
  end

  setup do
    db = "wal_chaos_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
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

    settings = [async_insert: 0, wait_end_of_query: 1]
    start_supervised!({Ch, @conn ++ [name: @pool, database: db, settings: settings]})

    # container-local tmp: fsync on a bind-mounted checkout would be the bottleneck, not the WAL
    dir = Path.join(System.tmp_dir!(), db)
    on_exit(fn -> File.rm_rf!(dir) end)

    ingest = Application.get_env(:ket, :ingest)
    Application.put_env(:ket, :ingest, Keyword.put(ingest, :wal, WAL.Disk))
    on_exit(fn -> Application.put_env(:ket, :ingest, ingest) end)
    on_exit(fn -> :persistent_term.erase(ChaosLog) end)

    spec =
      WAL.pipeline([dir: dir, disk_free: fn _ -> nil end],
        conn: @pool,
        flush_ms: 200,
        log: ChaosLog
      )

    # the run kills a batcher or the log 6 times within seconds, past the default 3 restarts in 5 s
    {m, f, [children, opts]} = spec.start
    pipeline = start_supervised!(%{spec | start: {m, f, [children, opts ++ [max_restarts: 20]]}})

    {:ok, org} = Tenancy.create_org(%{slug: "chaos", name: "Chaos"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    :ets.delete_all_objects(RateLimit.table())

    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      [[:ket, :ingest, :batcher, :insert], [:ket, :ingest, :batcher, :dropped]],
      &__MODULE__.forward/4,
      test
    )

    on_exit(fn -> :telemetry.detach(id) end)

    {:ok, env_bin} = Ket.ID.decode(env.id, "env")
    %{sk: sk, env: env.id, env_uuid: Ecto.UUID.cast!(env_bin), pipeline: pipeline}
  end

  def forward([_, _, _, :insert], _m, %{table: t, result: r}, pid), do: send(pid, {:insert, t, r})
  def forward([_, _, _, :dropped], m, %{reason: r}, pid), do: send(pid, {:dropped, r, m.rows})

  test "every acknowledged event reaches each table exactly once through outages, kills and poison",
       ctx do
    stop = :atomics.new(1, [])
    writers = for w <- 1..@writers, do: Task.async(fn -> write(ctx.sk, w, stop, [], []) end)

    # phases are load durations, not waits for an event
    phase = &Process.sleep/1
    phase.(1_000)

    # poison in the WAL: an event that does not encode, an env that does not decode, a row ClickHouse rejects
    # and one record spanning 101 months (too many partitions for one insert block); the good ones must land
    good = for _ <- 1..3, do: raw_ev("$pageview", nil)

    months =
      for m <- 1..101, do: raw_ev("future", System.os_time(:millisecond) + m * 31 * 86_400_000)

    {:ok, _} =
      Log.append(ctx.env, [Enum.at(good, 0), {"broken"}, raw_ev("bad", nil, "{not json")])

    {:ok, _} = Log.append("env_bogus", [raw_ev("$pageview", nil)])
    {:ok, _} = Log.append(ctx.env, [Enum.at(good, 1), Enum.at(good, 2) | months])
    direct = MapSet.new(good ++ months, &{:events, Ecto.UUID.cast!(elem(&1, 7))})

    # ClickHouse "down" for the events table; batchers and the log die during the outage
    Ch.query!(@pool, "RENAME TABLE events TO events_down")
    phase.(div(@outage_s * 1000, 3))
    kill_batcher(ctx.pipeline, :events)
    phase.(div(@outage_s * 1000, 3))
    kill(Process.whereis(Log))
    phase.(div(@outage_s * 1000, 3))

    # the outage was real: an insert failed while the table was away. A slow host may not finish an insert
    # within the phases, so the table stays away until one has; after the restore only the poison would fail
    assert_receive {:insert, :events, :error}, 60_000
    Ch.query!(@pool, "RENAME TABLE events_down TO events")

    # each batcher dies once between an insert and its checkpoint; then one is killed again while catching up
    ChaosLog.arm([:ch_events, :ch_heatmap_points, :ch_flag_exposures], self())
    phase.(2_000)
    kill_batcher(ctx.pipeline, :heatmap_points)
    phase.(1_000)

    :atomics.put(stop, 1, 1)
    {acked, sent} = writers |> Enum.map(&Task.await(&1, 30_000)) |> Enum.unzip()
    acked = acked |> List.flatten() |> MapSet.new() |> MapSet.union(direct)
    sent = sent |> List.flatten() |> MapSet.new() |> MapSet.union(direct)

    assert MapSet.size(acked) > 0

    for t <- Rows.tables(), do: await_caught_up(:"ch_#{t}")

    for c <- [:ch_events, :ch_heatmap_points, :ch_flag_exposures],
        do: assert_received({:killed_before_checkpoint, ^c})

    assert_received {:dropped, :encode, 1}
    assert_received {:dropped, :encode, 1}
    assert_received {:dropped, :rejected, 1}

    # no OPTIMIZE: a replay after a kill re-inserts the same rows under the same token, which ClickHouse drops
    for table <- [:events, :heatmap_points] do
      stored = uuids(ctx, table)
      assert length(stored) == MapSet.size(MapSet.new(stored)), "duplicates in #{table}"
      check(acked, sent, stored, table)
    end

    # one exposure per flag key: a replayed insert would make a sum of 2
    exposures =
      q(
        ctx,
        "SELECT flag_key, sum(exposures) FROM flag_exposures WHERE env_id = '#{ctx.env_uuid}' GROUP BY flag_key"
      )

    assert Enum.all?(exposures, fn [_, n] -> n == 1 end), "double-counted exposures"
    check(acked, sent, Enum.map(exposures, &hd/1), :flag_exposures)
  end

  # `acked` and `sent` hold {table, uuid}: the event uuid (for flag_exposures, the flag key)
  defp check(acked, sent, stored, table) do
    stored = MapSet.new(stored)
    pick = fn set -> for {^table, u} <- set, into: MapSet.new(), do: u end
    assert MapSet.subset?(pick.(acked), stored), "acknowledged rows missing from #{table}"

    # a request whose append was fsynced but not answered (the log was killed) may land too: never an unknown row
    assert MapSet.subset?(stored, pick.(sent)), "unknown rows in #{table}"
  end

  defp uuids(ctx, table),
    do:
      ctx
      |> q("SELECT toString(uuid) FROM #{table} WHERE env_id = '#{ctx.env_uuid}'")
      |> List.flatten()

  defp q(_ctx, sql), do: Ch.query!(@pool, sql).rows

  # a normalized WAL event (`Ket.Ingest`'s 14-tuple), written to the log directly
  defp raw_ev(name, ts, props \\ "{}"),
    do:
      {name, ts || System.os_time(:millisecond), "anon-direct", nil, nil, nil, 0,
       :crypto.strong_rand_bytes(16), props, nil, nil, [], [], false}

  # -- load: each writer posts batches until stopped; an event counts as acknowledged only with a 200

  defp write(sk, w, stop, acked, sent) do
    if :atomics.get(stop, 1) == 1 do
      {acked, sent}
    else
      pages = for _ <- 1..@pageviews, do: Ecto.UUID.generate()
      heat = Ecto.UUID.generate()

      # letters only: a UUID key is a Luhn-valid card number about once in 10^4 and the PII scan redacts it
      flag = for <<n::4 <- :crypto.strong_rand_bytes(16)>>, into: "flag_", do: <<?a + n>>
      anon = "anon-#{w}"

      events =
        for(u <- pages, do: %{"event" => "$pageview", "anonymous_id" => anon, "uuid" => u}) ++
          [
            %{
              "event" => "$heatmap",
              "anonymous_id" => anon,
              "uuid" => heat,
              "properties" => %{"$viewport_width" => 1280, "$heatmap_points" => [[1, 2, 1]]}
            },
            %{
              "event" => "$flag_exposure",
              "anonymous_id" => anon,
              "uuid" => Ecto.UUID.generate(),
              "properties" => %{"$flag" => flag, "$variant" => "on"}
            }
          ]

      conn =
        :post
        |> conn("/i/v1/batch", Jason.encode!(%{"events" => events}))
        |> put_req_header("authorization", "Bearer " <> sk)
        |> put_req_header("content-type", "application/json")
        |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

      tagged =
        Enum.map(pages, &{:events, &1}) ++ [{:heatmap_points, heat}, {:flag_exposures, flag}]

      acked =
        if conn.status == 200 and Jason.decode!(conn.resp_body)["accepted"] == length(events),
          do: [tagged | acked],
          else: acked

      if @pause_ms > 0, do: Process.sleep(@pause_ms)
      write(sk, w, stop, acked, [tagged | sent])
    end
  end

  # -- chaos

  defp kill_batcher(pipeline, table) do
    {_, pid, _, _} = List.keyfind(Supervisor.which_children(pipeline), {Batcher, table}, 0)
    kill(pid)
  end

  defp kill(pid) when is_pid(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  # the consumer's checkpoint reaches the log's head; each successful insert is a wakeup
  defp await_caught_up(consumer) do
    {:ok, head} = Log.subscribe(self())

    unless Map.get(Log.checkpoints(), consumer) == head do
      assert_receive {:insert, _, :ok}, 60_000
      await_caught_up(consumer)
    end
  end
end
