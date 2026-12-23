defmodule Ket.Obs.KrmTilesTest do
  # #558 (26 §16.2, §16.3): the KRM dashboard tiles through Op obs.tile on every shared-suite backend (node metrics
  # grouped by labels and filtered by matchers and ${monitor}, node_status, top_processes), $monitor and $label
  # variable values (dashboards.variable_values), dashboards.set_live, and the shipped node boards.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Krm, Ops, Repo, Tenancy}
  alias Ket.Ingest.Rows
  alias Ket.Insights.{Dashboards, Templates}
  alias Ket.Krm.{Ingest, IngestState}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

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

    target = %{org_id: org.id, project_id: prj.id, env_id: env.id, env: env}
    {:ok, web} = Krm.create_monitor(target, %{name: "web-1", labels: %{"role" => "web"}}, nil)
    {:ok, db} = Krm.create_monitor(target, %{name: "db-1"}, nil)
    {:ok, _} = Krm.set_state(web, "online", nil)

    now = System.os_time(:millisecond)
    t0 = now - Integer.mod(now, 60_000) - 300_000

    actor = %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    %{fx: fx, org: org, prj: prj, env: env, owner: actor, web: web, db: db, now: now, t0: t0}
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

  defp def_(m, name, labels \\ %{}) do
    [h] = Ket.Wire.krm_series_hashes([{name, Enum.to_list(Map.put(labels, "monitor", m.name))}])
    %{name: name, kind: "gauge", unit: "", labels: labels, hash: h}
  end

  defp point(ts, v), do: {ts, v, nil, nil, nil, nil}

  defp op(c, name, input),
    do: Ops.run(name, c.owner, input, conn: c.fx.r, database: c.fx.db)

  defp tile(c, type, config, params \\ %{}),
    do:
      op(c, "obs.tile", %{
        "env_id" => c.env.id,
        "type" => type,
        "config" => config,
        "from_ms" => c.t0,
        "to_ms" => c.t0 + 120_000,
        # raw samples (rollups start at 60 s)
        "step_s" => 30,
        "params" => params
      })

  test "node metrics: grouped by labels, filtered by matchers and ${monitor}", c do
    load = "system.cpu.load_average.1m"

    write!(c, c.web, [
      {def_(c.web, load), point(c.t0 + 10_000, 1.0)},
      {def_(c.web, load), point(c.t0 + 20_000, 3.0)},
      {def_(c.web, load), point(c.t0 + 70_000, 5.0)}
    ])

    write!(c, c.db, [{def_(c.db, load), point(c.t0 + 10_000, 10.0)}])

    config = %{"signal" => "krm", "name" => load, "aggregation" => "avg", "by" => ["monitor"]}
    assert {:ok, r} = tile(c, "metric", config)
    by = Map.new(r.result["series"], &{&1["labels"]["monitor"], &1["points"]})
    assert by[c.web.id] == [[c.t0, 2.0], [c.t0 + 60_000, 5.0]]
    assert by[c.db.id] == [[c.t0, 10.0]]

    # one ${monitor}: only that node; an unset one matches every node; sum over nodes without by
    picked = Map.put(config, "matchers", [["monitor", "=~", "${monitor}"]])
    assert {:ok, r} = tile(c, "metric", picked, %{"monitor" => c.db.id})
    assert [%{"points" => [[_, 10.0]]}] = r.result["series"]
    assert {:ok, r} = tile(c, "metric", picked)
    assert length(r.result["series"]) == 2

    assert {:ok, r} = tile(c, "metric", Map.merge(config, %{"by" => [], "aggregation" => "max"}))
    assert [%{"labels" => %{}, "points" => [[_, 10.0], [_, 5.0]]}] = r.result["series"]

    # a pattern is not an alternative list; PromQL and node aggregations stay on their side
    assert {:error, %{code: :invalid_input}} =
             tile(c, "metric", Map.put(config, "matchers", [["monitor", "=~", "web.*"]]))

    assert {:error, %{code: :invalid_input}} =
             tile(c, "metric", %{"signal" => "krm", "promql" => "up"})

    assert {:error, %{code: :invalid_input}} =
             tile(c, "metric", %{"name" => load, "aggregation" => "p95"})
  end

  test "node_status lists the env's monitors with state, filtered", c do
    assert {:ok, r} = tile(c, "node_status", %{})
    assert Enum.map(r.result["monitors"], & &1["name"]) == ["db-1", "web-1"]

    assert %{"state" => "online", "labels" => %{"role" => "web"}} =
             List.last(r.result["monitors"])

    assert {:ok, r} = tile(c, "node_status", %{"state" => "online"})
    assert [%{"name" => "web-1"}] = r.result["monitors"]

    assert {:ok, r} =
             tile(c, "node_status", %{"monitor" => "${monitor}"}, %{"monitor" => c.db.id})

    assert [%{"name" => "db-1"}] = r.result["monitors"]

    assert {:ok, r} = tile(c, "node_status", %{"label" => "role=web"})
    assert [%{"name" => "web-1"}] = r.result["monitors"]
  end

  test "top_processes: the latest CPU and memory per process, by CPU or memory", c do
    t = c.t0 + 100_000
    p = fn pid, name -> %{"process.pid" => pid, "process.name" => name} end

    write!(c, c.web, [
      {def_(c.web, "process.cpu.utilization", p.("1", "beam.smp")), point(t - 30_000, 0.1)},
      {def_(c.web, "process.cpu.utilization", p.("1", "beam.smp")), point(t, 0.4)},
      {def_(c.web, "process.cpu.utilization", p.("2", "workerd")), point(t, 0.2)},
      {def_(c.web, "process.memory.usage", p.("1", "beam.smp")), point(t, 100.0)},
      {def_(c.web, "process.memory.usage", p.("2", "workerd")), point(t, 900.0)}
    ])

    assert {:ok, r} = tile(c, "top_processes", %{"by" => "cpu", "limit" => 5})

    assert [
             %{"name" => "beam.smp", "pid" => "1", "cpu" => 0.4, "memory" => 100.0},
             %{"name" => "workerd", "cpu" => 0.2}
           ] = r.result["processes"]

    assert {:ok, r} = tile(c, "top_processes", %{"by" => "memory", "limit" => 1})
    assert [%{"name" => "workerd", "monitor" => monitor}] = r.result["processes"]
    assert monitor == c.web.id

    assert {:ok, r} = tile(c, "top_processes", %{"monitor" => c.db.id})
    assert r.result["processes"] == []
  end

  test "variable values: monitors and label values from the series catalog", c do
    write!(c, c.web, [
      {def_(c.web, "jvm.memory.used", %{"target" => "orders"}), point(c.t0, 1.0)},
      {def_(c.web, "jvm.memory.used", %{"target" => "billing"}), point(c.t0, 1.0)}
    ])

    env = %{"env_id" => c.env.id}

    assert {:ok, %{values: monitors}} =
             op(c, "dashboards.variable_values", Map.put(env, "kind", "krm_monitor"))

    assert Enum.map(monitors, &{&1.value, &1.label}) == [{c.db.id, "db-1"}, {c.web.id, "web-1"}]

    assert {:ok, %{values: values}} =
             op(c, "dashboards.variable_values", %{
               "env_id" => c.env.id,
               "kind" => "krm_label",
               "metric" => "jvm.memory.used",
               "label" => "target"
             })

    assert Enum.map(values, & &1.value) == ["billing", "orders"]

    assert {:error, %{code: :invalid_input}} =
             op(c, "dashboards.variable_values", Map.put(env, "kind", "krm_label"))
  end

  test "dashboards.set_live and the node boards", c do
    run = fn name, input -> op(c, name, Map.put(input, "project_id", c.prj.id)) end

    assert {:ok, d} =
             run.("dashboards.create_from_template", %{"template" => "krm_node_overview"})

    assert d.live and d.live_step == 5 and d.live_window_s == 900
    # the template param's label travels as the picker's title
    assert d.variables["param_sources"]["monitor"] ==
             %{"kind" => "krm_monitor", "multi" => true, "title" => "Node"}

    assert {:ok, d} =
             run.("dashboards.set_live", %{"id" => d.id, "live" => false, "live_step" => 10})

    refute d.live
    assert d.live_step == 10 and d.live_window_s == 900

    assert {:error, %{code: :invalid_input}} =
             run.("dashboards.set_live", %{"id" => d.id, "live" => true, "live_step" => 0})

    # 6 h at 1 s: more than 1000 points per series
    assert {:error, %{code: :invalid_input}} =
             run.("dashboards.set_live", %{
               "id" => d.id,
               "live_step" => 1,
               "live_window_s" => 21_600
             })

    nodes = Enum.filter(Templates.list(), &(&1["category"] == "nodes"))
    # the 14 KRM boards and the Railway service and Cloudflare worker boards
    assert length(nodes) == 16

    for t <- nodes do
      assert {:ok, saved} = Templates.create(c.prj.id, t["key"], %{}, nil)
      assert saved.live

      for %{"type" => "metric", "config" => cfg} <- saved.tiles do
        assert cfg["signal"] == "krm"

        # every node metric tile reads through the KRM reader
        assert {:ok, _} = tile(c, "metric", cfg)
      end
    end

    assert {:error, %{code: :invalid_input}} =
             Dashboards.variables(c.prj.id, d.id, %{
               "param_sources" => %{"m" => %{"kind" => "nope"}}
             })
  end
end
