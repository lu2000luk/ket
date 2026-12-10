defmodule Ket.Krm.SelfReportTest do
  # #553 (26 §10.3): Ket's internals under the self-monitor: every group on the test node (BEAM, Ket from the #125
  # Peep source, app DB, workerd), written as KRM samples through the in-memory WAL; the Peep p95; the Doris health
  # rows from recorded SHOW FRONTENDS / SHOW BACKENDS results. Not async: the in-memory WAL and Peep.
  use Ket.RepoCase, async: false

  alias Ket.Analytics.{Doris, DuckDB, Result}
  alias Ket.{IngestWALMemory, Tenancy}
  alias Ket.Krm.{IngestState, Self, SelfReport}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    IngestWALMemory.reset()
    IngestState.reset()
    :erlang.system_flag(:scheduler_wall_time, true)
    on_exit(fn -> :erlang.system_flag(:scheduler_wall_time, false) end)
    %{env: env}
  end

  defp names(points), do: points |> Enum.map(&elem(&1, 0)) |> MapSet.new()

  test "collect: the BEAM, Ket, app DB and workerd groups of 26 §10.3" do
    :telemetry.execute([:ket, :op, :stop], %{duration: 1_000}, %{op: "self_report.test", ok: true})

    :telemetry.execute([:ket, :workerd, :procs], %{count: 2, inflight: 3}, %{
      pool: :default,
      state: :ready
    })

    :telemetry.execute([:ket, :scripts, :breakers], %{open: 1}, %{})

    {_points, state} = SelfReport.collect(SelfReport.init())
    # a second window: scheduler utilization and histogram p95 need the previous one
    slow = System.convert_time_unit(5_000, :millisecond, :native)
    :telemetry.execute([:ket, :op, :stop], %{duration: slow}, %{op: "self_report.test", ok: true})
    {points, _} = SelfReport.collect(state)
    n = names(points)

    for name <-
          ~w(beam.memory beam.run_queue beam.reductions beam.processes beam.processes.limit beam.ports
                   beam.atoms.limit beam.gc beam.io beam.ets.tables beam.ets.memory beam.message_queue.max
                   beam.scheduler.utilization beam.scheduler.utilization.total),
        do: assert(name in n, name)

    for name <-
          ~w(ket.op.calls.total ket.op.duration.ms.count ket.op.duration.ms.p95 ket.workerd.processes
                   ket.workerd.inflight ket.scripts.breakers.open),
        do: assert(name in n, name)

    assert Enum.any?(n, &String.starts_with?(&1, "ket.app_db."))

    assert {"ket.workerd.processes", "gauge", _, %{"pool" => "default", "state" => "ready"}, 2} =
             Enum.find(points, &(elem(&1, 0) == "ket.workerd.processes"))

    assert {_, "counter", _, %{"op" => "self_report.test", "ok" => "true"}, calls} =
             Enum.find(
               points,
               &(elem(&1, 0) == "ket.op.calls.total" and elem(&1, 3)["op"] == "self_report.test")
             )

    assert calls >= 2

    {_, _, "ms", _, p95} =
      Enum.find(
        points,
        &(elem(&1, 0) == "ket.op.duration.ms.p95" and elem(&1, 3)["op"] == "self_report.test")
      )

    # the window held one 5000 ms observation
    assert p95 >= 4_000

    assert Enum.all?(points, fn {_, kind, _, labels, v} ->
             kind in ["gauge", "counter"] and is_map(labels) and is_number(v)
           end)

    assert length(for {"beam.ets.memory", _, _, _, _} <- points, do: 1) <= 20
  end

  test "report writes the samples under the monitor through the KRM write path", %{env: env} do
    {:ok, m} = Self.ensure_monitor(env, "ket@report-test")
    {:ok, _state, fresh} = SelfReport.report(m, SelfReport.init(), app_db: true)
    assert fresh.state == "online"
    {:ok, mid} = Ket.ID.decode(m.id, "krm")

    entries = for {env_id, es} <- IngestWALMemory.appended(), env_id == env.id, e <- es, do: e
    samples = for {:krm_sample, %{monitor_id: ^mid} = s} <- entries, do: s
    series = for {:krm_series, %{monitor_id: ^mid} = s} <- entries, do: s

    assert Enum.any?(samples, &(&1.metric == "beam.memory" and &1.labels == %{"type" => "total"}))
    assert Enum.any?(samples, &String.starts_with?(&1.metric, "ket."))
    assert Enum.all?(samples, &(is_float(&1.value) and &1.retention_h >= 1))
    # the catalog row of each new series
    assert length(series) == length(Enum.uniq_by(samples, & &1.series_hash))
    # the self-report counts as contact
    assert Repo.get!(Ket.Krm.Monitor, m.id).state == "online"
  end

  test "p95 of Peep buckets" do
    assert SelfReport.p95(%{}) == nil
    assert SelfReport.p95(%{"1.0" => 0, :infinity => 0}) == nil
    assert SelfReport.p95(%{"1.0" => 90, "2.0" => 4, "4.0" => 6}) == 4.0
    assert SelfReport.p95(%{"1.0" => 96, "2.0" => 4}) == 1.0
    # observations past the last bound: the largest finite bound
    assert SelfReport.p95(%{"1.0" => 1, :infinity => 99}) == 1.0
  end

  test "DuckDB memory sizes" do
    assert DuckDB.size_bytes("3.7 GiB") == round(3.7 * 1_073_741_824)
    assert DuckDB.size_bytes("512.0 MiB") == 536_870_912
    assert DuckDB.size_bytes("1000 bytes") == 1000
    assert DuckDB.size_bytes("12KB") == 12_000
    assert DuckDB.size_bytes("lots") == nil
  end

  # recorded `SHOW FRONTENDS` / `SHOW BACKENDS` of a Doris 3.0 cluster (columns trimmed to the ones read)
  test "Doris health from SHOW FRONTENDS and SHOW BACKENDS (golden)" do
    fe = %Result{
      columns: ~w(Name Host Role IsMaster Alive Version),
      rows: [
        ["fe_1", "10.0.0.11", "FOLLOWER", "true", "true", "doris-3.0.6-rc01"],
        ["fe_2", "10.0.0.12", "FOLLOWER", "false", "false", "doris-3.0.6-rc01"]
      ]
    }

    be = %Result{
      columns: ~w(BackendId Host Alive TabletNum UsedPct MaxDiskUsedPct Version),
      rows: [["10001", "10.0.0.21", "true", "1250", "41.20 %", "63.50 %", "doris-3.0.6-rc01"]]
    }

    assert Doris.health_rows(fe, be) == [
             {"ket.analytics.node.alive",
              %{"role" => "frontend", "host" => "10.0.0.11", "version" => "doris-3.0.6-rc01"}, 1},
             {"ket.analytics.node.alive",
              %{"role" => "frontend", "host" => "10.0.0.12", "version" => "doris-3.0.6-rc01"}, 0},
             {"ket.analytics.node.alive",
              %{"role" => "backend", "host" => "10.0.0.21", "version" => "doris-3.0.6-rc01"}, 1},
             {"ket.analytics.tablets", %{"host" => "10.0.0.21"}, 1250.0},
             {"ket.analytics.disk.used_ratio", %{"host" => "10.0.0.21"}, 0.635}
           ]

    assert Doris.health_rows(%Result{}, %Result{}) == []
  end

  test "report refuses a disabled or deleted monitor and writes nothing", %{env: env} do
    {:ok, m} = Self.ensure_monitor(env, "ket@gone-test")
    {:ok, _} = Ket.Krm.set_enabled(m, false)
    assert {:error, %{code: :forbidden}} = SelfReport.report(m, SelfReport.init(), app_db: false)

    {:ok, _} = Ket.Krm.delete_monitor(Repo.get!(Ket.Krm.Monitor, m.id))

    assert {:error, %{code: :unauthenticated}} =
             SelfReport.report(m, SelfReport.init(), app_db: false)

    assert IngestWALMemory.appended() == []
  end
end
