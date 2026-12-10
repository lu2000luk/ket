defmodule Ket.AlertRules.KrmTest do
  # #556 (26 §14): the KRM series metrics of ops alert rules on every shared-suite backend (ClickHouse, DuckDB; Doris
  # through the statement goldens in test/ket/krm/read_golden_test.exs): krm.metric fires and resolves per group
  # with label filters, a stopped metric on a reachable monitor alerts while an offline monitor's keeps its state
  # (one outage pages once, through krm.offline), krm.check counts down checks of reachable monitors, and the
  # alert_rules.metrics pickers read krm_series.
  use Ket.AnalyticsCase, repo: true

  alias Ket.AlertRules
  alias Ket.AlertRules.{Incident, Rule}
  alias Ket.AlertRules.Railway, as: RailwayRules
  alias Ket.Ingest.Rows
  alias Ket.Krm.{Ingest, IngestState, Monitor}
  alias Ket.Ops
  alias Ket.QueryFixture, as: F
  alias Ket.Test.ConnectorsFixture

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    c = ConnectorsFixture.tenancy()
    IngestState.reset()
    :ok = AlertRules.seed(c.org)
    # whole seconds: the samples sit on a 10 s grid before `now`
    now = System.os_time(:second) * 1000
    Map.merge(c, %{fx: fx, now: now, opts: [conn: fx.w, database: fx.db]})
  end

  defp monitor!(c, name, attrs \\ %{}) do
    Repo.insert!(
      struct(
        %Monitor{
          org_id: c.org,
          project_id: c.project,
          env_id: c.env,
          name: name,
          state: "online"
        },
        attrs
      )
    )
  end

  # one gauge series of `m` with `labels`, a point every 10 s in [from, to) (ms) at value `v`
  defp gauge!(c, m, metric, labels, {from, to}, v) do
    [h] = Ket.Wire.krm_series_hashes([{metric, Enum.to_list(Map.put(labels, "monitor", m.name))}])
    d = %{name: metric, kind: "gauge", unit: "1", labels: labels, hash: h}
    items = for ts <- from..(to - 1)//10_000, do: {d, {ts, v, nil, nil, nil, nil}}
    {entries, _} = Ingest.samples(m, items, c.now)

    for {table, es} <- Enum.group_by(entries, &Rows.table/1) do
      {_n, data} = Rows.encode(table, c.env, es)

      :ok =
        Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
          columns: Rows.columns(table),
          conn: c.fx.w
        )
    end
  end

  defp ago(c, s), do: c.now - s * 1000
  defp at(c, s), do: DateTime.from_unix!(c.now + s * 1000, :millisecond)

  defp rule!(c, attrs) do
    {:ok, r} =
      AlertRules.create_rule(
        %{org_id: c.org, project_id: c.project, env_id: c.env},
        Map.merge(%{"name" => "r", "window_s" => 300, "resolve_after" => 1}, attrs),
        "test"
      )

    r
  end

  defp eval(c, rule, s \\ 0),
    do: AlertRules.evaluate_rule(Repo.get!(Rule, rule.id), at(c, s), c.opts)

  defp open(rule),
    do:
      Repo.all(
        from i in Incident,
          where: i.rule_id == ^rule.id and i.state in [:pending, :firing],
          order_by: i.dedup_key
      )

  test "krm.metric fires per monitor and label, filters by label, resolves once the window is clean",
       c do
    web = monitor!(c, "web-1", %{labels: %{"role" => "web"}})
    db = monitor!(c, "db-1", %{labels: %{"role" => "db"}})
    hot = {ago(c, 600), ago(c, 300)}
    cool = {ago(c, 300), c.now}

    # the agent puts the monitor's static labels on every series
    fs = fn m, mount, range, v ->
      labels = Map.put(m.labels, "mountpoint", mount)
      gauge!(c, m, "system.filesystem.utilization", labels, range, v)
    end

    fs.(web, "/", hot, 0.95)
    fs.(web, "/", cool, 0.5)
    fs.(web, "/data", hot, 0.97)
    fs.(web, "/data", cool, 0.97)
    fs.(db, "/", hot, 0.99)
    fs.(db, "/", cool, 0.4)

    rule =
      rule!(c, %{
        "metric" => "krm.metric",
        "filters" => %{"metric" => "system.filesystem.utilization", "role" => "web"},
        "aggregation" => "max",
        "op" => ">",
        "threshold" => 0.9,
        "group_by" => ["monitor", "mountpoint"]
      })

    assert rule.no_data == :alert

    # five minutes ago: both of web-1's mounts were hot; db-1 is filtered out by its label
    :ok = eval(c, rule, -300)

    assert [
             %{state: :firing, labels: %{"monitor" => "web-1", "mountpoint" => "/"}, value: v1},
             %{labels: %{"monitor" => "web-1", "mountpoint" => "/data"}, value: v2}
           ] = open(rule)

    assert_in_delta v1, 0.95, 1.0e-9
    assert_in_delta v2, 0.97, 1.0e-9

    # now: / cooled down and resolves, /data stays firing
    :ok = eval(c, rule)
    assert [%{labels: %{"mountpoint" => "/data"}}] = open(rule)

    # aggregations over the window: avg, min, last, p95, sum of a group without group_by
    for {agg, want} <- [{"avg", 0.5}, {"min", 0.5}, {"last", 0.5}, {"p95", 0.5}] do
      r =
        rule!(c, %{
          "metric" => "krm.metric",
          "filters" => %{
            "metric" => "system.filesystem.utilization",
            "mountpoint" => "/",
            "monitor" => "web-*"
          },
          "aggregation" => agg,
          "op" => ">",
          "threshold" => 0,
          "group_by" => ["monitor"]
        })

      assert {:ok, %{groups: groups}} =
               AlertRules.test_rule(
                 %{org_id: c.org, project_id: c.project, env_id: c.env},
                 %{"id" => r.id},
                 Keyword.put(c.opts, :now, at(c, 0))
               )

      %{value: v} = Enum.find(groups, &(&1.labels["monitor"] == "web-1"))
      assert_in_delta v, want, 1.0e-9, agg
    end
  end

  test "one outage pages once: an offline monitor's stopped metric keeps its state, a reachable one's alerts",
       c do
    up = monitor!(c, "web-1")
    down = monitor!(c, "web-2")

    # both sent CPU before the rule's window, nothing in it
    for m <- [up, down],
        do:
          gauge!(
            c,
            m,
            "system.cpu.utilization",
            %{"state" => "user"},
            {ago(c, 500), ago(c, 310)},
            0.3
          )

    Repo.update_all(from(m in Monitor, where: m.id == ^down.id), set: [state: "offline"])

    cpu =
      rule!(c, %{
        "metric" => "krm.metric",
        "filters" => %{"metric" => "system.cpu.utilization"},
        "op" => ">",
        "threshold" => 0.9,
        "group_by" => ["monitor"]
      })

    offline =
      rule!(c, %{
        "metric" => "krm.offline",
        "op" => ">",
        "threshold" => 0,
        "group_by" => ["monitor"]
      })

    :ok = eval(c, cpu)
    :ok = eval(c, offline)

    # web-1 is online and its metric stopped: no data alerts; web-2 is offline: only krm.offline fires
    assert [%{labels: %{"monitor" => "web-1"}, summary: "no data", value: nil}] = open(cpu)
    assert [%{labels: %{"monitor" => "web-2"}, value: 1.0}] = open(offline)

    # back online with data: both resolve
    Repo.update_all(from(m in Monitor, where: m.id == ^down.id), set: [state: "online"])

    for m <- [up, down],
        do:
          gauge!(c, m, "system.cpu.utilization", %{"state" => "user"}, {ago(c, 200), c.now}, 0.2)

    :ok = eval(c, cpu)
    :ok = eval(c, offline)
    assert open(cpu) == []
    assert open(offline) == []
  end

  test "krm.check counts down checks of reachable monitors per check and resolves", c do
    ms = for n <- ~w(web-1 web-2 web-3), do: monitor!(c, n)
    gone = monitor!(c, "web-4", %{state: "offline"})
    api = %{"check" => "api", "kind" => "http"}

    for {m, up} <- Enum.zip(ms, [0.0, 0.0, 1.0]),
        do: gauge!(c, m, "krm.check.up", api, {ago(c, 120), c.now}, up)

    gauge!(c, gone, "krm.check.up", api, {ago(c, 120), c.now}, 0.0)

    rule =
      rule!(c, %{
        "metric" => "krm.check",
        "op" => ">=",
        "threshold" => 2,
        "group_by" => ["check"]
      })

    :ok = eval(c, rule)
    assert [%{labels: %{"check" => "api"}, value: 2.0, state: :firing}] = open(rule)

    share =
      rule!(c, %{
        "metric" => "krm.check",
        "aggregation" => "ratio",
        "filters" => %{"kind" => "http"},
        "op" => ">",
        "threshold" => 0.5
      })

    :ok = eval(c, share)
    assert [%{value: v}] = open(share)
    assert_in_delta v, 2 / 3, 1.0e-9

    # the checks recover: both resolve
    for m <- ms, do: gauge!(c, m, "krm.check.up", api, {c.now, c.now + 60_000}, 1.0)
    :ok = eval(c, rule, 120)
    :ok = eval(c, share, 120)
    assert open(rule) == []
    assert open(share) == []
  end

  test "alert_rules.metrics lists the KRM catalog and, on request, metric names and labels", c do
    m = monitor!(c, "web-1")

    gauge!(
      c,
      m,
      "system.filesystem.utilization",
      %{"mountpoint" => "/"},
      {ago(c, 60), c.now},
      0.4
    )

    gauge!(
      c,
      m,
      "system.filesystem.utilization",
      %{"mountpoint" => "/data"},
      {ago(c, 60), c.now},
      0.4
    )

    gauge!(c, m, "system.cpu.utilization", %{"state" => "user"}, {ago(c, 60), c.now}, 0.4)

    {:ok, krm} =
      AlertRules.krm_catalog(
        %{org_id: c.org, project_id: c.project, env_id: c.env},
        "system.filesystem.utilization",
        c.opts
      )

    assert krm.metrics == ["system.cpu.utilization", "system.filesystem.utilization"]

    assert [%{key: "monitor", values: ["web-1"]}, %{key: "mountpoint", values: ["/", "/data"]}] =
             krm.labels

    # the Op: the catalog entries with any_label; no krm key without the flags
    assert {:ok, %{metrics: metrics} = out} =
             Ops.run("alert_rules.metrics", c.admin, %{org_id: c.org, kind: "threshold"})

    refute Map.has_key?(out, :krm)

    assert %{source: "krm", scope: "env", any_label: true, default: "avg"} =
             Enum.find(metrics, &(&1.key == "krm.metric"))

    assert ~w(krm.offline krm.check krm.buffer krm.config) --
             Enum.map(metrics, & &1.key) == []
  end

  # #565 (27 §8.3): railway.cost reads the newest railway.cost.estimated point per Railway service
  test "railway.cost fires per service over the threshold and resolves when the estimate drops",
       c do
    api = monitor!(c, "rw.api", %{platform: "railway", group_key: "railway:s1"})
    pg = monitor!(c, "rw.postgres", %{platform: "railway", group_key: "railway:s2"})

    cost = fn m, svc, range, v ->
      gauge!(c, m, "railway.cost.estimated", %{"railway.service" => svc}, range, v)
    end

    cost.(api, "api", {ago(c, 600), ago(c, 300)}, 42.0)
    cost.(api, "api", {ago(c, 300), c.now}, 12.0)
    cost.(pg, "postgres", {ago(c, 600), c.now}, 3.5)

    rule =
      rule!(c, %{
        "metric" => "railway.cost",
        "op" => ">",
        "threshold" => 20,
        "group_by" => ["service"]
      })

    :ok = eval(c, rule, -301)
    assert [%{labels: %{"service" => "api"}, value: 42.0, state: :firing}] = open(rule)

    only_pg =
      rule!(c, %{
        "metric" => "railway.cost",
        "filters" => %{"service" => "post*"},
        "op" => ">",
        "threshold" => 1
      })

    :ok = eval(c, only_pg)
    assert [%{value: 3.5}] = open(only_pg)

    # the newest estimate is under the threshold
    :ok = eval(c, rule)
    assert open(rule) == []
  end

  # per service (series) and per connection/project (usage) are two modes: mixing them is refused, not dropped
  test "railway.cost refuses service together with connection or project" do
    now = DateTime.utc_now()

    for rule <- [
          %Rule{metric: "railway.cost", group_by: ["service", "project"], filters: %{}},
          %Rule{metric: "railway.cost", group_by: ["connection"], filters: %{"service" => "api"}}
        ] do
      assert {:error, %Ket.Error{code: :invalid_input}} =
               RailwayRules.values(rule, [], now, [])
    end
  end
end
