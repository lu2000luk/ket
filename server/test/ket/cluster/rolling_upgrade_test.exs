defmodule Ket.Cluster.RollingUpgradeTest do
  # 08 §6 (#126 "rolling upgrade under load loses no events"): writers post batches through the real edge router
  # into the disk WAL, retrying refused ones like the SDKs do. Mid-run the node drains (SIGTERM's first step),
  # the log stops gracefully (the old pod goes) and a new log opens the same directory (the new pod on the
  # StatefulSet's PVC) and serves again. Every batch answered 200 is in the WAL exactly once.
  # Swaps the node's WAL sink and starts the named log: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Cluster.Drain
  alias Ket.Ingest.{RateLimit, WAL}
  alias Ket.Ingest.WAL.Log
  alias Ket.{Keys, Tenancy}

  @moduletag :tmp_dir
  @moduletag :capture_log
  @writers 4
  @per_batch 5

  setup %{tmp_dir: dir} do
    ingest = Application.get_env(:ket, :ingest)
    Application.put_env(:ket, :ingest, Keyword.put(ingest, :wal, WAL.Disk))
    on_exit(fn -> Application.put_env(:ket, :ingest, ingest) end)
    on_exit(fn -> Drain.reset() end)

    {:ok, org} = Tenancy.create_org(%{slug: "roll", name: "Roll"})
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
    %{sk: sk, dir: dir}
  end

  defp start_log(dir, id),
    do:
      start_supervised!(
        Supervisor.child_spec({Log, [dir: dir, disk_free: fn _ -> nil end, consumers: []]},
          id: id,
          restart: :temporary
        )
      )

  test "drain, stop and replay on the same volume lose no acknowledged event", ctx do
    start_log(ctx.dir, :old_pod)
    stop = :atomics.new(1, [])
    acked_batches = :atomics.new(1, [])

    writers =
      for _ <- 1..@writers, do: Task.async(fn -> write(ctx.sk, stop, acked_batches, [], []) end)

    # load durations, not waits for an event
    Process.sleep(300)
    before_drain = :atomics.get(acked_batches, 1)
    assert before_drain > 0

    # SIGTERM: readiness goes down, new batches are refused with a retry hint
    Drain.begin()
    assert {:draining, _} = List.keyfind(Ket.Health.checks(), :draining, 0)

    assert {false, %{draining: :down}} =
             Ket.Health.ready(Keyword.take(Ket.Health.checks(), [:draining]))

    refused = post(ctx.sk, batch())
    assert refused.status == 503 and get_resp_header(refused, "retry-after") == ["1"]

    # the drain delay lets accepted requests finish, then the release stops: the log commits what is pending
    Process.sleep(100)
    stop_supervised!(:old_pod)
    refute Process.whereis(Log)

    # the new pod: same volume, replays the segments, serves again
    start_log(ctx.dir, :new_pod)
    Drain.reset()
    at_restart = :atomics.get(acked_batches, 1)
    Process.sleep(300)

    :atomics.put(stop, 1, 1)
    {acked, statuses} = writers |> Enum.map(&Task.await(&1, 30_000)) |> Enum.unzip()
    acked = List.flatten(acked)
    statuses = List.flatten(statuses)

    assert :atomics.get(acked_batches, 1) > at_restart, "the new node took no batches"
    assert 503 in statuses, "no writer hit the drain"
    assert Enum.all?(statuses, &(&1 in [200, 429, 503])), inspect(Enum.frequencies(statuses))

    {:ok, entries, :eof} = Log.read_range(:start, :end, 1_000_000)

    in_wal =
      for {_pos, _env, events} <- entries, {ev, _meta} <- events, do: Ecto.UUID.cast!(elem(ev, 7))

    assert length(in_wal) == length(Enum.uniq(in_wal)), "duplicates in the WAL"
    missing = MapSet.difference(MapSet.new(acked), MapSet.new(in_wal))
    assert MapSet.size(missing) == 0, "#{MapSet.size(missing)} acknowledged events lost"
    assert length(acked) >= before_drain * @per_batch
  end

  defp batch, do: for(_ <- 1..@per_batch, do: Ecto.UUID.generate())

  defp post(sk, uuids) do
    events =
      for u <- uuids, do: %{"event" => "$pageview", "anonymous_id" => "roller", "uuid" => u}

    :post
    |> conn("/i/v1/batch", Jason.encode!(%{"events" => events}))
    |> put_req_header("authorization", "Bearer " <> sk)
    |> put_req_header("content-type", "application/json")
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  # a writer sends one batch until it is answered 200 (an SDK's retry), then the next; stops between attempts
  defp write(sk, stop, counter, acked, statuses),
    do: send_batch(sk, stop, counter, batch(), acked, statuses)

  defp send_batch(sk, stop, counter, uuids, acked, statuses) do
    if :atomics.get(stop, 1) == 1 do
      {acked, statuses}
    else
      conn = post(sk, uuids)

      if conn.status == 200 and Jason.decode!(conn.resp_body)["accepted"] == @per_batch do
        :atomics.add(counter, 1, 1)
        write(sk, stop, counter, [uuids | acked], [200 | statuses])
      else
        Process.sleep(5)
        send_batch(sk, stop, counter, uuids, acked, [conn.status | statuses])
      end
    end
  end
end
