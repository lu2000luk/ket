defmodule Ket.Krm.MetricsTest do
  # #554 (26 §15): KRM metrics in queries on every shared-suite backend (ClickHouse, DuckDB; Doris through the
  # goldens of Ket.Krm.MetricsGoldenTest): monitors by name and glob, label filters and group_by, the newest points,
  # the series catalog reads, the Nodes page tables, and the `krm_metric` insight with its Ops and dashboard tile.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Ingest.Rows
  alias Ket.Insights.Saved
  alias Ket.Krm.{Ingest, IngestState, Metrics, Monitor, Rollup}
  alias Ket.Ops.Dashboards.Runner
  alias Ket.QueryFixture, as: F
  alias Ket.Scripts.Bridge.Dispatch, as: Bridge
  alias Ket.Scripts.Capabilities
  alias Ket.Tenancy.{Member, Membership}

  @min 60_000
  @cpu "system.cpu.utilization"

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    IngestState.reset()

    mon = fn name ->
      Repo.insert!(%Monitor{
        id: Ket.ID.encode("krm", <<System.unique_integer([:positive])::128>>),
        org_id: org.id,
        project_id: prj.id,
        env_id: env.id,
        name: name,
        state: "online"
      })
    end

    now = System.os_time(:millisecond)

    c = %{
      fx: fx,
      org: org,
      env: env,
      prj: prj,
      web: mon.("web-1"),
      db: mon.("db-1"),
      now: now,
      # thirty whole minutes before the current one
      base: now - Integer.mod(now, @min) - 30 * @min,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      opts: [conn: fx.w, database: fx.db]
    }

    Map.put(c, :fx_data, fixture!(c))
  end

  defp def_(m, name, labels) do
    [h] = Ket.Wire.krm_series_hashes([{name, Enum.to_list(Map.put(labels, "monitor", m.name))}])
    %{name: name, kind: "gauge", unit: "1", labels: labels, hash: h}
  end

  defp write!(c, m, items) do
    {entries, _} = Ingest.samples(m, items, c.now)

    for {table, es} <- Enum.group_by(entries, &Rows.table/1) do
      {_n, data} = Rows.encode(table, c.env.id, es)

      :ok =
        Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
          columns: Rows.columns(table),
          conn: c.fx.w
        )
    end
  end

  # CPU every 10 s for half an hour: web-1 user and system, db-1 user; a process and a check of web-1 just now
  defp fixture!(c) do
    pts = fn v0 ->
      for {ts, i} <- Enum.with_index(c.base..(c.now - 1)//10_000), do: {ts, v0 + rem(i, 5) / 100}
    end

    series = [
      {c.web, %{"state" => "user"}, pts.(0.3)},
      {c.web, %{"state" => "system"}, pts.(0.1)},
      {c.db, %{"state" => "user"}, pts.(0.6)}
    ]

    for {m, labels, ps} <- series do
      d = def_(m, @cpu, labels)
      write!(c, m, for({ts, v} <- ps, do: {d, {ts, v, nil, nil, nil, nil}}))
    end

    proc = %{"process.pid" => "811", "process.name" => "beam.smp"}
    at = c.now - 20_000

    write!(c, c.web, [
      {def_(c.web, "process.cpu.utilization", proc), {at, 0.42, nil, nil, nil, nil}},
      {def_(c.web, "process.memory.usage", proc), {at, 1000.0, nil, nil, nil, nil}},
      {def_(c.web, "krm.check.up", %{"check" => "api", "kind" => "http"}),
       {at, 1.0, nil, nil, nil, nil}}
    ])

    # one target with one process, one with two, one KRM cannot read
    rt = fn m, target, pid, v ->
      labels = %{"runtime" => "node", "target" => target}
      labels = if pid, do: Map.put(labels, "process.pid", pid), else: labels
      {def_(c.db, "krm.runtime." <> m, labels), {at, v, nil, nil, nil, nil}}
    end

    write!(c, c.db, [
      rt.("up", "api", nil, 1.0),
      rt.("memory.heap", "api", nil, 5.0),
      rt.("memory.usage", "api", "7", 9.0),
      rt.("up", "web", nil, 1.0),
      rt.("memory.usage", "web", "8", 1.0),
      rt.("memory.usage", "web", "9", 2.0),
      rt.("up", "down", nil, 0.0)
    ])

    for m <- [c.web, c.db], do: {:ok, _} = Rollup.reroll(c.env.id, m.id, c.base, c.now, c.opts)
    Map.new(series, fn {m, labels, ps} -> {{m.name, labels["state"]}, ps} end)
  end

  defp q(c, extra),
    do: Map.merge(%{metric: @cpu, step: 10, agg: "avg", from: c.base, to: c.now + 1}, extra)

  test "query: monitors by glob and name, label filters, group_by; latest", c do
    {:ok, r} = Metrics.query(c.env.id, q(c, %{monitors: ["web-*"]}), c.opts)
    assert Enum.map(r.series, & &1.monitor) == ["web-1", "web-1"]
    assert r.truncated == false

    {:ok, r} = Metrics.query(c.env.id, q(c, %{labels: %{"state" => "user"}}), c.opts)

    assert r.series |> Enum.map(&{&1.monitor, &1.labels}) |> Enum.sort() ==
             [{"db-1", %{"state" => "user"}}, {"web-1", %{"state" => "user"}}]

    {:ok, r} = Metrics.query(c.env.id, q(c, %{group_by: ["monitor"], group_agg: "max"}), c.opts)
    assert r.series |> Enum.map(& &1.monitor) |> Enum.sort() == ["db-1", "web-1"]
    web = Enum.find(r.series, &(&1.monitor == "web-1"))
    # web-1's user CPU is above its system CPU in every bucket
    {first_ts, first_v} = hd(c.fx_data[{"web-1", "user"}])
    assert [^first_ts, v0] = hd(web.points)
    assert_in_delta v0, first_v, 1.0e-9

    {:ok, r} = Metrics.query(c.env.id, q(c, %{group_by: []}), c.opts)
    assert [%{monitor: nil, labels: %{}}] = r.series

    assert {:error, %{code: :not_found}} =
             Metrics.query(c.env.id, q(c, %{monitors: ["nope"]}), c.opts)

    {:ok, [p]} = Metrics.latest(c.env.id, %{metric: @cpu, monitors: ["db-1"]}, c.opts)
    {ts, v} = List.last(c.fx_data[{"db-1", "user"}])
    assert %{monitor: "db-1", labels: %{"state" => "user"}, ts: ^ts} = p
    assert_in_delta p.value, v, 1.0e-9
    # each backend's fixture ends at its own wall clock, so only the thirty whole minutes compare
    assert length(web.points) == length(c.fx_data[{"web-1", "user"}])
    whole = Enum.take(web.points, 180)
    parity(Enum.map(whole, fn [t, x] -> [t - c.base, x] end), :group_max)
  end

  test "the series catalog: names, label keys and values, series pages", c do
    {:ok, names} = Metrics.names(c.env.id, %{}, c.opts)
    cpu = Enum.find(names, &(&1.metric == @cpu))
    assert %{series: 3, monitors: 2, catalog: %{"collector" => "cpu"}} = cpu

    assert {:ok, [%{metric: "process.cpu.utilization"}]} =
             Metrics.names(c.env.id, %{q: "PROCESS.CPU"}, c.opts)

    {:ok, keys} = Metrics.labels(c.env.id, %{metric: @cpu}, c.opts)
    assert "monitor" in keys and "state" in keys

    assert {:ok, ["system", "user"]} =
             Metrics.labels(c.env.id, %{metric: @cpu, label: "state"}, c.opts)

    pages =
      Stream.unfold(:start, fn
        nil ->
          nil

        cursor ->
          after_ = if cursor == :start, do: nil, else: cursor
          {:ok, p} = Metrics.series(c.env.id, %{metric: @cpu, limit: 1, after: after_}, c.opts)
          {p.series, p.next}
      end)
      |> Enum.to_list()

    assert pages |> List.flatten() |> Enum.map(&{&1.monitor, &1.labels["state"]}) |> Enum.sort() ==
             [{"db-1", "user"}, {"web-1", "system"}, {"web-1", "user"}]

    assert {:error, %{code: :invalid_input}} =
             Metrics.series(c.env.id, %{after: "not a cursor"}, c.opts)

    # a non-positive limit falls back to the default page instead of a SQL error or a tail slice
    assert {:ok, %{series: [_, _, _], next: nil}} =
             Metrics.series(c.env.id, %{metric: @cpu, limit: -5}, c.opts)

    parity(Enum.map(names, &{&1.metric, &1.series}), :names)
  end

  test "the Nodes page tables: processes and checks", c do
    {:ok, %{rows: [row], truncated: false}} = Metrics.table(c.env.id, "processes", %{}, c.opts)

    assert %{monitor: "web-1", key: %{"process.pid" => "811", "process.name" => "beam.smp"}} = row
    assert row.metrics == %{"process.cpu.utilization" => 0.42, "process.memory.usage" => 1000.0}

    {:ok, %{rows: [check]}} = Metrics.table(c.env.id, "checks", %{}, c.opts)
    assert %{key: %{"check" => "api"}, metrics: %{"krm.check.up" => 1.0}} = check
    assert check.labels["kind"] == "http"

    assert {:ok, %{rows: []}} =
             Metrics.table(c.env.id, "processes", %{monitor_ids: [c.db.id]}, c.opts)

    {:ok, %{rows: runtimes}} = Metrics.table(c.env.id, "runtimes", %{}, c.opts)

    assert for(r <- runtimes, do: {r.key["target"], r.key["process.pid"], r.metrics}) == [
             {"api", "7",
              %{
                "krm.runtime.up" => 1.0,
                "krm.runtime.memory.heap" => 5.0,
                "krm.runtime.memory.usage" => 9.0
              }},
             {"down", nil, %{"krm.runtime.up" => 0.0}},
             {"web", "8", %{"krm.runtime.up" => 1.0, "krm.runtime.memory.usage" => 1.0}},
             {"web", "9", %{"krm.runtime.up" => 1.0, "krm.runtime.memory.usage" => 2.0}}
           ]

    assert {:error, %{code: :invalid_input}} = Metrics.table(c.env.id, "nope", %{}, c.opts)
  end

  test "krm_metrics.* Ops, the krm_metric insight and its dashboard tile", c do
    run = fn op, input ->
      Ops.run(op, c.owner, Map.put(input, "env_id", c.env.id), conn: c.fx.r, database: c.fx.db)
    end

    iso = &(&1 |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601())
    window = %{"from" => iso.(c.base), "to" => iso.(c.base + 10 * @min)}

    {:ok, r} =
      run.(
        "krm_metrics.query",
        Map.merge(window, %{"metric" => @cpu, "monitors" => ["db-1"], "step_s" => 60})
      )

    assert [%{monitor: "db-1", points: points}] = r.series
    assert length(points) == 10 and r.step_s == 60
    assert [%{res: 60}] = r.segments

    {:ok, t} =
      run.(
        "krm_metrics.query",
        Map.merge(window, %{"metric" => @cpu, "group_by" => ["monitor"], "format" => "trends"})
      )

    assert t.kind == "trends" and t.interval == "minute"
    assert t.series |> Enum.map(& &1.label) |> Enum.sort() == ["db-1", "web-1"]

    assert {:ok, %{points: [_, _]}} =
             run.("krm_metrics.latest", %{"metric" => @cpu, "monitors" => ["web-1"]})

    assert {:ok, %{values: ["system", "user"]}} =
             run.("krm_metrics.labels", %{"metric" => @cpu, "label" => "state"})

    assert {:ok, %{rows: [_]}} = run.("krm_metrics.checks", %{})
    assert {:ok, %{metrics: [_ | _]}} = run.("krm_metrics.catalog", %{"collector" => "cpu"})

    {:ok, %{builder: b, query: ketql}} =
      run.("krm_metrics.preset", %{
        "metric" => @cpu,
        "resolution" => "1m",
        "monitors" => ["web-1"]
      })

    assert b["source"] == "krm_rollups" and ketql =~ "FROM krm_rollups"

    query = %{
      "kind" => "krm_metric",
      "metric" => @cpu,
      "group_by" => ["monitor"],
      "aggregation" => "max",
      "interval" => "minute"
    }

    {:ok, ins} = Saved.create(c.prj.id, %{name: "CPU", query: query}, nil)

    assert {:error, %{code: :invalid_input}} =
             Ops.run("insights.create", c.owner, %{
               "project_id" => c.prj.id,
               "name" => "bad",
               "query" => Map.put(query, "aggregation", "median")
             })

    assert {:error, %{code: :invalid_input}} =
             Saved.create(c.prj.id, %{name: "bad", query: Map.delete(query, "metric")}, nil)

    vars = %{"date_from" => window["from"], "date_to" => window["to"]}

    {:ok, r} =
      Ops.run(
        "insights.run",
        c.owner,
        %{"env_id" => c.env.id, "id" => ins.id, "variables" => vars},
        conn: c.fx.r,
        database: c.fx.db
      )

    assert r.kind == "trends"
    assert [%{math: "max", data: data} | _] = r.series
    assert length(data) == 10

    tile = %{"id" => "t1", "type" => "insight", "insight_id" => ins.id}
    target = %{env_id: c.env.id, project_id: c.prj.id}

    assert {:ok, [{"krm_metrics.query", input}]} =
             Runner.tile_calls(tile, %{"range" => "24h"}, target, DateTime.utc_now())

    assert %{"metric" => @cpu, "aggregation" => "max", "format" => "trends", "interval" => "hour"} =
             input

    parity(Enum.map(r.series, &{&1.label, Enum.map(&1.data, fn d -> d.value end)}), :insight)
  end

  test "utils.metrics bridge ops need the metrics capability; capabilities(\"all\") has it", c do
    if :ets.whereis(:ket_bridge_calls) == :undefined,
      do: start_supervised!(Ket.Scripts.Bridge.Registry)

    call = fn caps ->
      %{
        inv: Ket.ID.generate("inv"),
        variant: :background,
        env_id: c.env.id,
        project_id: c.prj.id,
        org_id: c.org.id,
        scv_id: Ket.ID.generate("scv"),
        capabilities: Capabilities.grants(caps)
      }
    end

    assert {:error, :forbidden_capability, msg, _} =
             Bridge.run(call.(%{}), "krm_metrics.query", %{"metric" => @cpu})

    assert msg =~ "metrics:read"

    for op <- ~w(krm_metrics.latest obs.promql krm_monitors.list krm_monitors.get),
        do:
          assert(
            {:error, :forbidden_capability, _, _} = Bridge.run(call.(%{"kv" => "read"}), op, %{})
          )

    assert "metrics:read" in Capabilities.grants(%{"all" => true})

    assert {:ok, %{monitors: ms}} =
             Bridge.run(call.(%{"metrics" => "read"}), "krm_monitors.list", %{})

    assert ms |> Enum.map(& &1.name) |> Enum.sort() == ["db-1", "web-1"]

    assert {:ok, %{name: "web-1"}} =
             Bridge.run(call.(%{"all" => true}), "krm_monitors.get", %{"monitor" => "web-1"})
  end
end
