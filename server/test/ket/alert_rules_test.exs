defmodule Ket.AlertRulesTest do
  # Ops alert rules (12 §4, roadmap #232) through the Ops and the evaluator: rule CRUD and validation at org,
  # project and env level (instance rules need instance:admin), the seeded defaults, a node-metric rule that fires,
  # notifies through an ntfy integration (a local fake), repeats, resolves and reopens, quiet hours (suppress and
  # defer + the summary), flapping, event rules and their recovery, the Oban and integration metrics, settings,
  # incidents (ack, resolve, notify_test), a 429 snooze, utils.notify's bridge op and its capability. Oban, the app
  # env and the telemetry handler are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.{AlertRules, Integrations, Ops}
  alias Ket.AlertRules.{Delivery, Incident, NodeMetrics, Rule}
  alias Ket.AlertRules.Jobs.{Evaluate, Notify}
  alias Ket.Scripts.Bridge
  alias Ket.Scripts.Capabilities
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.ConnectorsFixture

  defmodule Fake do
    @moduledoc false
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      send(:persistent_term.get({__MODULE__, :pid}), {:http, conn.request_path, body})

      if String.starts_with?(conn.request_path, "/limited"),
        do: conn |> put_resp_header("retry-after", "30") |> send_resp(429, ""),
        else: send_resp(conn, 200, "{}")
    end
  end

  @t0 ~U[2026-12-07 10:00:00Z]
  @nodes :alert_rules_test_nodes

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    start_supervised!({NodeMetrics, name: @nodes, every: false, subscribe: false, events: false})
    bandit = start_supervised!({Bandit, plug: Fake, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    base = "http://127.0.0.1:#{port}"
    :persistent_term.put({Fake, :pid}, self())
    Application.put_env(:ket, Ket.Alerts, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Alerts)
      :persistent_term.erase({Fake, :pid})
    end)

    # the defaults are seeded at the first evaluation; these tests turn them off to watch their own rules
    :ok = AlertRules.seed(c.org)
    Repo.update_all(from(r in Rule, where: r.seeded), set: [enabled: false])

    Map.put(c, :base, base)
  end

  defp org(c, extra \\ %{}), do: Map.merge(%{org_id: c.org}, extra)
  defp prj(c, extra \\ %{}), do: Map.merge(%{org_id: c.org, project_id: c.project}, extra)
  defp env(c, extra \\ %{}), do: Map.merge(%{org_id: c.org, env_id: c.env}, extra)
  defp run(c, op, input, actor \\ nil), do: Ops.run(op, actor || c.admin, input)

  defp ntfy!(c, scope, name \\ "ops-ntfy", path \\ "/ntfy") do
    {:ok, _} =
      run(
        c,
        "integrations.create",
        Map.merge(scope, %{
          kind: "ntfy",
          name: name,
          config: %{"url" => c.base <> path, "topic" => "ops"}
        })
      )

    name
  end

  defp rule!(c, scope, attrs) do
    {:ok, r} = run(c, "alert_rules.create", Map.merge(scope, attrs))
    Repo.get!(Rule, r.id)
  end

  defp disk(at, node, v),
    do: NodeMetrics.record(node, at, %{"disk.free_ratio" => [{%{"volume" => "data"}, v}]}, @nodes)

  defp eval(rule, at), do: AlertRules.evaluate_rule(Repo.get!(Rule, rule.id), at, nodes: @nodes)

  defp drain, do: Oban.drain_queue(queue: :webhooks)

  defp deliveries(inc_id),
    do:
      Repo.all(
        from d in Delivery,
          where: d.incident_id == ^inc_id,
          order_by: [asc: d.inserted_at, asc: d.id]
      )

  defp incidents(rule),
    do: Repo.all(from i in Incident, where: i.rule_id == ^rule.id, order_by: i.started_at)

  describe "Ops" do
    test "metrics, create/validate/list/get/update/mute/delete at every level; instance rules need instance:admin",
         c do
      assert {:ok, %{metrics: ms}} = run(c, "alert_rules.metrics", org(c))
      keys = Enum.map(ms, & &1.key)

      assert Enum.all?(
               ~w(script.error_rate ai.latency disk.free_ratio jobs.backlog integration.failing export.failed),
               &(&1 in keys)
             )

      assert {:ok, %{metrics: evs}} = run(c, "alert_rules.metrics", org(c, %{kind: "event"}))
      assert Enum.all?(evs, &(&1.kind == "event"))

      assert {:ok, r} =
               run(
                 c,
                 "alert_rules.create",
                 env(c, %{
                   name: "errors",
                   metric: "script.error_rate",
                   op: ">",
                   threshold: 5,
                   group_by: ["script"],
                   routes: [%{integration: "ops-ntfy"}]
                 })
               )

      assert %{
               scope: "environment",
               aggregation: "ratio",
               routes: [%{"integration" => "ops-ntfy", "min_severity" => "warning"}]
             } = r

      # validation names the problem
      for {attrs, msg} <- [
            {%{metric: "nope", op: ">", threshold: 1}, "unknown metric"},
            {%{metric: "disk.free_ratio", op: "<", threshold: 0.1}, "instance metric"},
            {%{metric: "script.duration", aggregation: "sum", op: ">", threshold: 1},
             "aggregates with"},
            {%{metric: "script.errors"}, "needs op"},
            {%{metric: "script.errors", op: ">", threshold: 1, group_by: ["provider"]},
             "group_by"},
            {%{metric: "export.failed", kind: "event", group_by: ["x"]}, "group_by"},
            {%{
               metric: "script.errors",
               op: ">",
               threshold: 1,
               routes: [%{integration: "bad name"}]
             }, "integration"}
          ] do
        assert {:error, %{code: :invalid_input, message: m}} =
                 run(c, "alert_rules.create", env(c, Map.put(attrs, :name, "x"))),
               inspect(attrs)

        assert m =~ msg
      end

      assert {:ok, %{rules: [%{id: id}]}} = run(c, "alert_rules.list", env(c))
      assert {:ok, %{rules: [_]}} = run(c, "alert_rules.list", prj(c))
      assert {:ok, %{rules: []}} = run(c, "alert_rules.list", env(c, %{env_id: c.staging}))
      assert {:ok, %{id: ^id}} = run(c, "alert_rules.get", env(c, %{id: id}))

      assert {:error, %{code: :not_found}} =
               run(c, "alert_rules.get", env(c, %{env_id: c.staging, id: id}))

      assert {:ok, %{threshold: 10.0, routes: []}} =
               run(c, "alert_rules.update", env(c, %{id: id, threshold: 10, routes: []}))

      assert {:ok, %{muted_until: %DateTime{}}} =
               run(c, "alert_rules.mute", env(c, %{id: id, minutes: 30}))

      assert {:ok, %{muted_until: nil}} =
               run(c, "alert_rules.mute", env(c, %{id: id, minutes: 0}))

      # the org's seeded defaults are instance rules
      assert {:ok, %{rules: seeded}} = run(c, "alert_rules.list", org(c, %{limit: 50}))
      assert length(seeded) == length(AlertRules.defaults())
      assert Enum.all?(seeded, &(&1.seeded and &1.scope == "org"))

      mem = Repo.insert!(%Member{email: "dev@b.c"})
      Repo.insert!(%Membership{org_id: c.org, member_id: mem.id, role: "member"})
      Repo.insert!(%ProjectGrant{project_id: c.project, member_id: mem.id, role: "project_admin"})
      pa = %Ket.Actor{kind: :member, id: mem.id, org_id: c.org}

      assert {:error, %{code: :forbidden}} =
               run(
                 c,
                 "alert_rules.create",
                 org(c, %{name: "x", metric: "vm.memory", op: ">", threshold: 1}),
                 pa
               )

      assert {:ok, %{scope: "project"}} =
               run(
                 c,
                 "alert_rules.create",
                 prj(c, %{name: "p", metric: "script.errors", op: ">", threshold: 1}),
                 pa
               )

      assert {:ok, %{scope: "org"}} =
               run(
                 c,
                 "alert_rules.create",
                 org(c, %{name: "mem", metric: "vm.memory", op: ">", threshold: 1.0e12})
               )

      assert {:ok, %{id: ^id}} = run(c, "alert_rules.delete", env(c, %{id: id}))
      assert {:error, %{code: :not_found}} = run(c, "alert_rules.get", env(c, %{id: id}))
    end

    test "settings: default routes and quiet hours per scope", c do
      assert {:ok, %{scope: "project", default_routes: [], quiet_hours: nil}} =
               run(c, "alert_settings.get", prj(c))

      assert {:ok,
              %{
                default_routes: [%{"integration" => "ops-ntfy"}],
                quiet_hours: %{"mode" => "defer", "days" => days}
              }} =
               run(
                 c,
                 "alert_settings.update",
                 prj(c, %{
                   default_routes: [%{integration: "ops-ntfy"}],
                   quiet_hours: %{from: "22:00", to: "07:00", mode: "defer"}
                 })
               )

      assert length(days) == 7

      assert {:ok, %{quiet_hours: nil, default_routes: [_]}} =
               run(c, "alert_settings.update", prj(c, %{clear_quiet_hours: true}))

      assert {:error, %{code: :invalid_input}} =
               run(
                 c,
                 "alert_settings.update",
                 prj(c, %{quiet_hours: %{from: "22:00", to: "22:00"}})
               )

      assert {:ok, %{scope: "environment", default_routes: []}} =
               run(c, "alert_settings.get", env(c))
    end
  end

  describe "evaluation and notifications" do
    test "a node rule fires, notifies, repeats, resolves after resolve_after and reopens within 5 min",
         c do
      ntfy!(c, org(c))

      r =
        rule!(c, org(c), %{
          name: "Disk low",
          metric: "disk.free_ratio",
          aggregation: "min",
          op: "<",
          threshold: 0.15,
          window_s: 60,
          group_by: ["node", "volume"],
          severity: "critical",
          repeat_interval_s: 300,
          routes: [%{integration: "ops-ntfy", notify_resolved: true}]
        })

      disk(DateTime.add(@t0, -10), "a@h", 0.08)
      disk(DateTime.add(@t0, -10), "b@h", 0.5)
      assert :ok = eval(r, @t0)
      assert [inc] = incidents(r)

      assert %{
               state: :firing,
               labels: %{"node" => "a@h", "volume" => "data"},
               value: 0.08,
               severity: "critical"
             } = inc

      assert inc.title == "Disk low · node=a@h volume=data"
      assert [%{status: :pending, transition: :firing}] = deliveries(inc.id)

      assert %{success: 1} = drain()
      assert_received {:http, "/ntfy", body}

      assert %{"title" => "Disk low · node=a@h volume=data", "priority" => 5, "message" => msg} =
               Jason.decode!(body)

      assert msg =~ "min disk.free_ratio = 0.08"
      assert [%{status: :sent, attempts: 1}] = deliveries(inc.id)

      # still firing after the repeat interval: a repeat
      t1 = DateTime.add(@t0, 301)
      disk(DateTime.add(t1, -10), "a@h", 0.07)
      :ok = AlertRules.evaluate(t1, nodes: @nodes)
      assert [_, %{transition: :repeat}] = deliveries(inc.id)
      drain()
      assert_received {:http, "/ntfy", body}
      assert %{"title" => "Still firing: Disk low" <> _} = Jason.decode!(body)

      # two clean evaluations resolve it (resolve_after 2), and the resolve is sent
      t2 = DateTime.add(t1, 60)
      disk(DateTime.add(t2, -10), "a@h", 0.5)
      eval(r, t2)
      assert %{state: :firing, ok_count: 1} = Repo.get!(Incident, inc.id)
      t3 = DateTime.add(t2, 60)
      disk(DateTime.add(t3, -10), "a@h", 0.5)
      eval(r, t3)
      assert %{state: :resolved, resolved_at: at} = Repo.get!(Incident, inc.id)
      assert DateTime.compare(at, t3) == :eq
      assert [_, _, %{transition: :resolved}] = deliveries(inc.id)
      drain()
      assert_received {:http, "/ntfy", body}
      assert %{"priority" => 2, "tags" => ["white_check_mark"]} = Jason.decode!(body)

      # bad again within 5 min: the same incident fires again
      t4 = DateTime.add(t3, 60)
      disk(DateTime.add(t4, -10), "a@h", 0.05)
      eval(r, t4)
      assert [%{id: id, state: :firing}] = incidents(r)
      assert id == inc.id
    end

    test "for_s holds a pending incident; a dropped condition clears it silently", c do
      r =
        rule!(c, org(c), %{
          name: "mem",
          metric: "vm.memory",
          aggregation: "max",
          op: ">",
          threshold: 100,
          window_s: 60,
          for_s: 120
        })

      mem = fn at, v -> NodeMetrics.record("a@h", at, %{"vm.memory" => [{%{}, v}]}, @nodes) end

      mem.(DateTime.add(@t0, -5), 500)
      eval(r, @t0)
      assert [%{state: :pending}] = incidents(r)
      t1 = DateTime.add(@t0, 60)
      mem.(DateTime.add(t1, -5), 500)
      eval(r, t1)
      assert [%{state: :pending}] = incidents(r)
      t2 = DateTime.add(@t0, 120)
      mem.(DateTime.add(t2, -5), 500)
      eval(r, t2)
      assert [%{state: :firing, firing_at: at}] = incidents(r)
      assert DateTime.compare(at, t2) == :eq

      r2 =
        rule!(c, org(c), %{
          name: "mem2",
          metric: "vm.memory",
          aggregation: "max",
          op: ">",
          threshold: 100,
          window_s: 60,
          for_s: 600
        })

      eval(r2, t2)
      assert [%{state: :pending}] = incidents(r2)
      t3 = DateTime.add(t2, 60)
      mem.(DateTime.add(t3, -5), 50)
      eval(r2, t3)
      assert [%{state: :resolved, firing_at: nil}] = incidents(r2)
      assert Repo.aggregate(Delivery, :count) == 0
    end

    test "quiet hours: suppress records, defer summarizes when the window ends, critical goes through",
         c do
      ntfy!(c, org(c))
      qh = %{from: "09:00", to: "11:00", mode: "defer"}

      warn =
        rule!(c, org(c), %{
          name: "w",
          metric: "disk.free_ratio",
          aggregation: "min",
          op: "<",
          threshold: 0.15,
          window_s: 60,
          severity: "warning",
          routes: [%{integration: "ops-ntfy", quiet_hours: qh}]
        })

      crit =
        rule!(c, org(c), %{
          name: "c",
          metric: "disk.free_ratio",
          aggregation: "min",
          op: "<",
          threshold: 0.15,
          window_s: 60,
          severity: "critical",
          routes: [%{integration: "ops-ntfy", quiet_hours: qh}]
        })

      quiet =
        rule!(c, org(c), %{
          name: "s",
          metric: "disk.free_ratio",
          aggregation: "min",
          op: "<",
          threshold: 0.15,
          window_s: 60,
          severity: "error",
          routes: [%{integration: "ops-ntfy", quiet_hours: Map.put(qh, :mode, "suppress")}]
        })

      disk(DateTime.add(@t0, -10), "a@h", 0.08)
      for r <- [warn, crit, quiet], do: eval(r, @t0)

      [w] = incidents(warn)
      [k] = incidents(crit)
      [s] = incidents(quiet)
      assert [%{status: :deferred}] = deliveries(w.id)
      assert [%{status: :pending}] = deliveries(k.id)
      assert [%{status: :suppressed}] = deliveries(s.id)
      drain()
      assert_received {:http, "/ntfy", _}
      refute_received {:http, "/ntfy", _}

      # still inside the window: nothing; after it: one summary per integration
      :ok = AlertRules.evaluate(DateTime.add(@t0, 1800), nodes: @nodes)
      assert [%{status: :deferred}] = deliveries(w.id)
      :ok = AlertRules.evaluate(~U[2026-12-07 11:01:00Z], nodes: @nodes)
      assert [%{status: :summarized}, %{transition: :summary}] = deliveries(w.id)
      drain()
      assert_received {:http, "/ntfy", body}

      assert %{
               "title" => "Quiet hours summary: 1 alert",
               "message" => "firing · warning · w" <> _
             } = Jason.decode!(body)

      assert [%{status: :suppressed}] = deliveries(s.id)
    end

    test "settings: default routes apply to rules without their own; env quiet hours beat the org's",
         c do
      ntfy!(c, prj(c))

      {:ok, _} =
        run(
          c,
          "alert_settings.update",
          prj(c, %{default_routes: [%{integration: "ops-ntfy", min_severity: "error"}]})
        )

      {:ok, _} =
        run(c, "alert_settings.update", org(c, %{quiet_hours: %{from: "00:00", to: "23:59"}}))

      r =
        rule!(c, prj(c), %{
          name: "q",
          metric: "integration.failing",
          op: ">",
          threshold: 0,
          severity: "error"
        })

      low =
        rule!(c, prj(c), %{
          name: "low",
          metric: "integration.failing",
          op: ">",
          threshold: 0,
          severity: "warning"
        })

      Repo.update_all(Ket.Integrations.Integration, set: [status: :failing])
      eval(r, @t0)
      eval(low, @t0)
      assert [i] = incidents(r)
      # org quiet hours (all day, suppress) hold it
      assert [%{status: :suppressed}] = deliveries(i.id)
      # min_severity error drops the warning
      assert [l] = incidents(low)
      assert deliveries(l.id) == []
    end

    test "flapping: notified once when it starts, then again when stable for 30 min", c do
      ntfy!(c, org(c))

      r =
        rule!(c, org(c), %{
          name: "flap",
          metric: "vm.memory",
          aggregation: "max",
          op: ">",
          threshold: 100,
          window_s: 60,
          resolve_after: 1,
          routes: [%{integration: "ops-ntfy", notify_resolved: true}]
        })

      times =
        for {v, n} <- Enum.with_index([500, 50, 500, 50, 500, 50]) do
          at = DateTime.add(@t0, n * 60)
          NodeMetrics.record("a@h", DateTime.add(at, -5), %{"vm.memory" => [{%{}, v}]}, @nodes)
          eval(r, at)
          at
        end

      assert [inc] = incidents(r)
      assert inc.flapping
      assert inc.state == :resolved

      # firing, resolved, firing, resolved, firing (flapping starts): five, the sixth transition is held
      assert length(deliveries(inc.id)) == 5

      :ok = AlertRules.evaluate(DateTime.add(List.last(times), 1800), nodes: @nodes)
      assert %{flapping: false} = Repo.get!(Incident, inc.id)
      assert [_, _, _, _, _, %{transition: :resolved}] = deliveries(inc.id)
    end

    test "a 429 with Retry-After snoozes the delivery; a muted rule notifies nobody", c do
      ntfy!(c, org(c), "slow", "/limited")

      r =
        rule!(c, org(c), %{
          name: "m",
          metric: "vm.memory",
          aggregation: "max",
          op: ">",
          threshold: 100,
          window_s: 60,
          routes: [%{integration: "slow"}]
        })

      NodeMetrics.record("a@h", DateTime.add(@t0, -5), %{"vm.memory" => [{%{}, 500}]}, @nodes)
      eval(r, @t0)
      [inc] = incidents(r)
      [d] = deliveries(inc.id)

      assert {:snooze, 30} =
               Oban.Testing.perform_job(Notify, %{"delivery_id" => d.id}, repo: Repo.impl())

      assert %{status: :failed, error: "HTTP 429 (retry after 30 s)"} = Repo.get!(Delivery, d.id)

      {:ok, _} = run(c, "alert_rules.mute", org(c, %{id: r.id, minutes: 60}))
      r2 = Repo.get!(Rule, r.id)
      assert AlertRules.notify(Repo.get!(Incident, inc.id), r2, :repeat, DateTime.utc_now()) == []
    end
  end

  describe "incidents" do
    test "list and filter, get with deliveries, ack, resolve, notify_test; instance incidents need instance:admin",
         c do
      ntfy!(c, prj(c))

      r =
        rule!(c, prj(c), %{
          name: "int",
          metric: "integration.failing",
          op: ">",
          threshold: 0,
          group_by: ["name"],
          routes: [%{integration: "ops-ntfy", notify_resolved: true}]
        })

      Repo.update_all(Ket.Integrations.Integration, set: [status: :failing])
      eval(r, @t0)

      assert {:ok,
              %{
                incidents: [
                  %{id: id, state: "firing", labels: %{"name" => "ops-ntfy"}, source: "ket_rule"}
                ]
              }} =
               run(c, "alert_incidents.list", prj(c, %{state: "firing"}))

      assert {:ok, %{incidents: []}} =
               run(c, "alert_incidents.list", prj(c, %{state: "resolved"}))

      assert {:ok, %{incidents: [_]}} = run(c, "alert_incidents.list", env(c))
      assert {:ok, %{incidents: []}} = run(c, "alert_incidents.list", org(c))

      assert {:ok, %{incidents: [_]}} =
               run(c, "alert_incidents.list", prj(c, %{q: "int", severity: "warning"}))

      assert {:ok, %{deliveries: [%{transition: "firing", status: "pending"}]}} =
               run(c, "alert_incidents.get", prj(c, %{id: id}))

      assert {:ok, %{acked_by: "member:" <> _}} = run(c, "alert_incidents.ack", prj(c, %{id: id}))

      assert {:ok, %{deliveries: [%{transition: "test"}]}} =
               run(c, "alert_incidents.notify_test", prj(c, %{id: id}))

      assert {:ok, %{deliveries: [%{integration: "other"}]}} =
               run(c, "alert_incidents.notify_test", prj(c, %{id: id, integration: "other"}))

      # acked: no repeat even past the interval
      :ok = AlertRules.evaluate(DateTime.add(@t0, 20_000), nodes: @nodes)
      assert {:ok, %{deliveries: ds}} = run(c, "alert_incidents.get", prj(c, %{id: id}))
      refute Enum.any?(ds, &(&1.transition == "repeat"))

      assert {:ok, %{state: "resolved"}} = run(c, "alert_incidents.resolve", prj(c, %{id: id}))
      assert {:error, %{code: :conflict}} = run(c, "alert_incidents.resolve", prj(c, %{id: id}))

      assert {:ok, %{deliveries: [%{transition: "resolved"} | _]}} =
               run(c, "alert_incidents.get", prj(c, %{id: id}))
    end

    test "external incidents dedup by key and resolve by source", c do
      a = %{
        source: "grafana",
        org_id: c.org,
        project_id: c.project,
        env_id: c.env,
        dedup_key: "fp1",
        title: "CPU high"
      }

      assert {:ok, %{id: id, state: :firing}} = AlertRules.open_external(a)
      assert {:ok, %{id: ^id, value: 2.0}} = AlertRules.open_external(a)
      assert AlertRules.resolve_external(c.org, "grafana", "fp1") == 1
      assert %{state: :resolved} = Repo.get!(Incident, id)
    end
  end

  describe "event rules" do
    test "fire per subject on bus events, resolve on the recovery type or after a quiet window",
         c do
      r = rule!(c, prj(c), %{name: "conn", kind: "event", metric: "connector.failing"})

      q =
        rule!(c, env(c), %{
          name: "quar",
          kind: "event",
          metric: "script.quarantined",
          window_s: 60
        })

      ev = %{org_id: c.org, project_id: c.project, env_id: c.env}

      :ok =
        AlertRules.on_event(
          Map.merge(ev, %{type: "connector.failing", object: %{"id" => "con_1"}})
        )

      :ok =
        AlertRules.on_event(
          Map.merge(ev, %{type: "connector.failing", object: %{"id" => "con_1"}})
        )

      assert [%{state: :firing, value: 2.0, labels: %{"subject" => "con_1"}}] = incidents(r)

      # through the bus's telemetry event (Ket.Webhooks.Dispatch), as the app's handler sees it
      :telemetry.execute(
        [:ket, :webhooks, :event],
        %{count: 1},
        Map.merge(ev, %{type: "connector.recovered", object: %{"id" => "con_1"}})
      )

      assert [%{state: :resolved}] = incidents(r)

      :ok =
        AlertRules.on_event(
          Map.merge(ev, %{type: "script.quarantined", object: %{"id" => "scr_1"}})
        )

      assert [%{state: :firing}] = incidents(q)
      :ok = AlertRules.evaluate(DateTime.add(DateTime.utc_now(), 30), nodes: @nodes)
      assert [%{state: :firing}] = incidents(q)
      :ok = AlertRules.evaluate(DateTime.add(DateTime.utc_now(), 120), nodes: @nodes)
      assert [%{state: :resolved}] = incidents(q)

      # another environment's event does not reach the env rule
      :ok =
        AlertRules.on_event(
          Map.merge(ev, %{
            env_id: c.staging,
            type: "script.quarantined",
            object: %{"id" => "scr_2"}
          })
        )

      assert length(incidents(q)) == 1
    end
  end

  describe "evaluate job" do
    test "a tick orphaned in executing (dead node) does not block the next one" do
      {:ok, a} = Oban.insert(Evaluate.new(%{}))
      {:ok, dup} = Oban.insert(Evaluate.new(%{}))
      assert dup.conflict? and dup.id == a.id

      Repo.update_all(from(j in Oban.Job, where: j.id == ^a.id), set: [state: "executing"])
      {:ok, b} = Oban.insert(Evaluate.new(%{}))
      refute b.conflict?
      assert Evaluate.timeout(b) == :timer.seconds(55)
    end
  end

  describe "app metrics" do
    test "job backlog and oldest age per queue", c do
      for _ <- 1..3,
          do: {:ok, _} = Oban.insert(Oban.Job.new(%{}, worker: "Ket.Noop", queue: "imports"))

      Repo.update_all(from(j in Oban.Job, where: j.queue == "imports"),
        set: [state: "available", scheduled_at: DateTime.add(DateTime.utc_now(), -120)]
      )

      backlog =
        rule!(c, org(c), %{
          name: "b",
          metric: "jobs.backlog",
          op: ">",
          threshold: 2,
          group_by: ["queue"],
          filters: %{"queue" => "imp*"}
        })

      age =
        rule!(c, org(c), %{
          name: "a",
          metric: "jobs.oldest_age",
          op: ">",
          threshold: 60,
          group_by: ["queue"]
        })

      now = DateTime.utc_now()
      eval(backlog, now)
      eval(age, now)
      assert [%{labels: %{"queue" => "imports"}, value: 3.0}] = incidents(backlog)
      assert [%{labels: %{"queue" => "imports"}, value: v}] = incidents(age)
      assert v >= 120

      assert {:ok,
              %{
                groups: [
                  %{labels: %{"queue" => "imports"}, value: 3.0, condition: true, state: "firing"}
                ],
                series: [_, _]
              }} =
               run(c, "alert_rules.test", org(c, %{id: backlog.id, points: 1}))

      assert {:ok, %{groups: [%{state: "ok", condition: false}]}} =
               run(
                 c,
                 "alert_rules.test",
                 org(c, %{metric: "jobs.backlog", op: ">", threshold: 10, group_by: ["queue"]})
               )
    end
  end

  describe "utils.notify" do
    test "sends through a granted integration off the request path; failures are results", c do
      ntfy!(c, prj(c))
      ntfy!(c, prj(c), "slow", "/limited")

      call = %{
        org_id: c.org,
        project_id: c.project,
        env_id: c.env,
        request_path: false,
        grants: %{"notify" => ["ops-ntfy", "slow"]}
      }

      args = %{
        "integration" => "ops-ntfy",
        "title" => "Hi",
        "text" => "from a script",
        "severity" => "warning"
      }

      assert {:ok, %{ok: true}} = Bridge.Notify.send(call, args)
      assert_received {:http, "/ntfy", body}
      assert %{"title" => "Hi", "priority" => 3} = Jason.decode!(body)

      assert {:ok, %{ok: false, error: "HTTP 429" <> _}} =
               Bridge.Notify.send(call, %{args | "integration" => "slow"})

      assert {:error, %{code: :not_found}} =
               Bridge.Notify.send(%{call | grants: %{"all" => true}}, %{
                 args
                 | "integration" => "nope"
               })

      assert {:error, %{code: :forbidden_capability, details: %{reason: "notify"}}} =
               Bridge.Notify.send(%{call | request_path: true}, args)

      assert {:error, %{code: :forbidden_capability}} =
               Bridge.Notify.send(%{call | grants: %{"notify" => ["other"]}}, args)

      assert {:error, %{code: :invalid_input}} =
               Bridge.Notify.send(call, %{args | "severity" => "loud"})

      assert {:error, %{code: :invalid_input}} =
               Bridge.Notify.send(call, Map.delete(args, "title"))

      assert "notify.send" in Bridge.Catalog.names()
    end

    test "the notify capability takes names or *, and escalates per name" do
      assert {:ok, %{"notify" => ["a", "b"]}} =
               Capabilities.validate(%{"notify" => ["b", "a", "a"]})

      assert {:ok, %{"notify" => "*"}} = Capabilities.validate(%{"notify" => "*"})

      assert {:error, "capabilities.notify: " <> _} =
               Capabilities.validate(%{"notify" => ["bad name"]})

      assert Capabilities.escalation(%{"notify" => ["a"]}, %{"notify" => ["a", "b"]}) == [
               "notify: b"
             ]

      assert Capabilities.escalation(%{"notify" => "*"}, %{"notify" => ["a"]}) == []
    end
  end

  test "integrations of the new kinds are created and delivered by name", c do
    for {kind, config, creds} <- [
          {"gotify", %{"url" => c.base}, %{"token" => "t"}},
          {"mattermost", %{}, %{"url" => c.base <> "/mm"}},
          {"alertmanager", %{"url" => c.base}, %{}},
          {"grafana_irm", %{}, %{"url" => c.base <> "/irm"}},
          {"matrix", %{"url" => c.base, "room_id" => "!r:h"}, %{"token" => "t"}}
        ] do
      assert {:ok, %{kind: ^kind}} =
               run(
                 c,
                 "integrations.create",
                 prj(c, %{kind: kind, name: kind, config: config, credentials: creds})
               )

      assert :ok =
               Integrations.deliver(prj(c, %{env_id: c.env}), kind, %{
                 title: "T",
                 text: "x",
                 severity: "error",
                 dedup_key: "k"
               })

      assert_received {:http, _, _}
    end
  end
end
