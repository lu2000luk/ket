defmodule Ket.Ingest.WALChaosTest do
  # Ingest under load through the real edge router into the disk WAL, batchers to a real ClickHouse database;
  # ClickHouse goes away (the events table is renamed), the batchers and the log are killed mid-run, then
  # everything comes back: every acknowledged event is in ClickHouse exactly once after OPTIMIZE FINAL (02 §6.7).
  #
  # KET_WAL_CHAOS_OUTAGE_S sets the outage (default 3 s), KET_WAL_CHAOS_PAUSE_MS a pause between a writer's
  # batches (default 0: flat out); server/bench/wal_chaos.sh runs the 10-minute version.
  # Swaps the node's WAL sink and starts the named log: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.CH.Migrator
  alias Ket.Ingest.{Batcher, RateLimit, WAL}
  alias Ket.Ingest.WAL.Log
  alias Ket.{Keys, Tenancy}

  @outage_s String.to_integer(System.get_env("KET_WAL_CHAOS_OUTAGE_S", "3"))
  @pause_ms String.to_integer(System.get_env("KET_WAL_CHAOS_PAUSE_MS", "0"))
  @writers 4
  @per_batch 20

  @moduletag :wal_chaos
  @moduletag :capture_log
  @moduletag timeout: (@outage_s + 120) * 1000

  @path Path.expand("../../../priv/ch/migrations", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, port: 18_123, username: "ket", password: "ket"]
  @pool :wal_chaos_ch

  setup do
    db = "wal_chaos_#{System.unique_integer([:positive])}"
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

    pipeline =
      start_supervised!(
        WAL.pipeline([dir: dir, disk_free: fn _ -> nil end], conn: @pool, flush_ms: 200)
      )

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
    :telemetry.attach(id, [:ket, :ingest, :batcher, :insert], &__MODULE__.forward/4, test)
    on_exit(fn -> :telemetry.detach(id) end)

    {:ok, env_bin} = Ket.ID.decode(env.id, "env")
    %{sk: sk, env_uuid: Ecto.UUID.cast!(env_bin), pipeline: pipeline}
  end

  def forward(_event, _m, %{table: :events, result: result}, pid),
    do: send(pid, {:insert, result})

  def forward(_event, _m, _meta, _pid), do: :ok

  test "every acknowledged event reaches ClickHouse exactly once through outages and kills",
       ctx do
    stop = :atomics.new(1, [])
    writers = for w <- 1..@writers, do: Task.async(fn -> write(ctx.sk, w, stop, [], []) end)

    # phases are load durations, not waits for an event
    phase = &Process.sleep/1
    phase.(1_000)

    # ClickHouse "down" for the events table; batchers and the log die during the outage
    Ch.query!(@pool, "RENAME TABLE events TO events_down")
    phase.(div(@outage_s * 1000, 3))
    kill_batcher(ctx.pipeline)
    phase.(div(@outage_s * 1000, 3))
    kill(Process.whereis(Log))
    phase.(div(@outage_s * 1000, 3))
    Ch.query!(@pool, "RENAME TABLE events_down TO events")

    # a batcher killed again while it catches up
    phase.(2_000)
    kill_batcher(ctx.pipeline)
    phase.(1_000)

    :atomics.put(stop, 1, 1)
    {acked, sent} = writers |> Enum.map(&Task.await(&1, 30_000)) |> Enum.unzip()
    acked = acked |> List.flatten() |> MapSet.new()
    sent = sent |> List.flatten() |> MapSet.new()

    assert MapSet.size(acked) > 0
    # the outage was real: inserts failed while the table was away
    assert_received {:insert, :error}

    await_caught_up()
    Ch.query!(@pool, "OPTIMIZE TABLE events FINAL")

    stored =
      Ch.query!(@pool, "SELECT toString(uuid) FROM events WHERE env_id = '#{ctx.env_uuid}'").rows
      |> List.flatten()

    stored_set = MapSet.new(stored)
    assert length(stored) == MapSet.size(stored_set), "duplicates after OPTIMIZE FINAL"
    assert MapSet.subset?(acked, stored_set), "acknowledged events missing from ClickHouse"

    # a request whose append was fsynced but not answered (the log was killed) may land too: never an unknown row
    assert MapSet.subset?(stored_set, sent)
  end

  # -- load: each writer posts batches until stopped; an event counts as acknowledged only with a 200

  defp write(sk, w, stop, acked, sent) do
    if :atomics.get(stop, 1) == 1 do
      {acked, sent}
    else
      uuids = for _ <- 1..@per_batch, do: Ecto.UUID.generate()

      events =
        for u <- uuids, do: %{"event" => "$pageview", "anonymous_id" => "anon-#{w}", "uuid" => u}

      conn =
        :post
        |> conn("/i/v1/batch", Jason.encode!(%{"events" => events}))
        |> put_req_header("authorization", "Bearer " <> sk)
        |> put_req_header("content-type", "application/json")
        |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

      acked =
        if conn.status == 200 and Jason.decode!(conn.resp_body)["accepted"] == @per_batch,
          do: [uuids | acked],
          else: acked

      if @pause_ms > 0, do: Process.sleep(@pause_ms)
      write(sk, w, stop, acked, [uuids | sent])
    end
  end

  # -- chaos

  defp kill_batcher(pipeline) do
    {_, pid, _, _} = List.keyfind(Supervisor.which_children(pipeline), {Batcher, :events}, 0)
    kill(pid)
  end

  defp kill(pid) when is_pid(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  # the events batcher's checkpoint reaches the log's head; each successful insert is a wakeup
  defp await_caught_up do
    {:ok, head} = Log.subscribe(self())

    unless Map.get(Log.checkpoints(), :ch_events) == head do
      assert_receive {:insert, :ok}, 60_000
      await_caught_up()
    end
  end
end
