defmodule Ket.Railway.ExtrasTest do
  # Railway extras (#573, 27 §16 ideas 1–6 and 9) against Ket.Test.FakeRailway: deploy events through the inbound
  # endpoint (401 without the secret; annotation, webhook events and the railway.deployChanged hook once per
  # deployment and status; the poller's fallback), notificationRuleCreate registration, usage and cost series and
  # the railway.cost alert, deploy and build log import paging, recommended settings and limits in one update, the
  # deployments list and the "Railway tracing" otlp preset exporting to a fake collector. Node-global app env, the
  # hook registry and Oban: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, AlertRules, Integrations, Ops, Railway, Tenancy}
  alias Ket.AlertRules.{Incident, NodeMetrics, Rule}
  alias Ket.Annotations.Annotation
  alias Ket.Integrations.Integration
  alias Ket.Integrations.Jobs.Receive
  alias Ket.Railway.{Budget, Deploys, Env, Logs, Mapping, Poller}
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.{FakeObs, FakeRailway}
  alias KetWeb.PathDispatch

  @env_fixture Path.expand("../../fixtures/railway/env/new.json", __DIR__)
  @project "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10"
  @environment "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71"
  @service "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6"
  @nodes :railway_extras_test_nodes

  @hooks """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks, do: [{"railway.deployChanged", []}]

    @impl true
    def handle("railway.deployChanged", ctx, _api) do
      send(:ket_railway_extras_test, {:hook, ctx})
      {:ok, nil, []}
    end
  end
  """

  setup do
    Process.register(self(), :ket_railway_extras_test)
    saved = Application.get_env(:ket, Ket.Railway)
    fake = FakeRailway.start()
    rw = @env_fixture |> File.read!() |> Jason.decode!() |> Env.read()
    Application.put_env(:ket, Ket.Railway, env: rw, api_url: fake.url, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      FakeRailway.stop(fake)
      Application.put_env(:ket, Ket.Railway, saved || [])
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})
    start_supervised!({NodeMetrics, name: @nodes, every: false, subscribe: false, events: false})

    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    token = "rw-extras-" <> suffix

    FakeRailway.put_token(fake, token, %{
      kind: :project,
      project_id: @project,
      environment_id: @environment,
      service_id: @service,
      workspace_id: "ws-acme"
    })

    {:ok, org} = Tenancy.create_org(%{slug: "rwx-" <> suffix, name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    m = Repo.insert!(%Member{email: "o-#{suffix}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    check = %{kind: "project", project_id: @project, environment_id: @environment, workspaces: []}

    {:ok, i, _} =
      Railway.connect(
        %{org_id: org.id},
        %{token: token, env_id: env.id, services: ["svc-pg"]},
        check,
        "test"
      )

    {:ok, i} = Poller.cancel_backfill(i, i.config["services"])
    on_exit(fn -> Budget.reset(Budget.key(token)) end)

    {:ok, v} =
      ElixirHooks.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "railway-deploys", files: %{"hooks.ex" => @hooks}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(prj.id, v.id)

    {:ok, hooks} =
      ElixirHooks.handlers(v.id, %{deployment_id: "dpl_railway"}, script: "railway-deploys")

    :ok =
      Dispatch.install(env.id, %{version: 1, project_id: prj.id, org_id: org.id, hooks: hooks})

    state = start_supervised!({Agent, fn -> %{status: "SUCCESS", deployment: "dep-1"} end})
    handlers(fake, state)

    %{
      fake: fake,
      state: state,
      rw: rw,
      i: i,
      org: org.id,
      prj: prj.id,
      env: env,
      owner: %Actor{kind: :member, id: m.id, org_id: org.id},
      now: System.system_time(:millisecond)
    }
  end

  # --- the fake: Ket's service with one deployment whose status the test moves ---------------------------------------

  defp handlers(fake, state) do
    FakeRailway.respond(fake, "KetInstances", fn _vars, _ ->
      w = Agent.get(state, & &1)

      node = fn sid, name, dep, status ->
        %{
          "node" => %{
            "serviceId" => sid,
            "serviceName" => name,
            "region" => "europe-west4-drams3a",
            "numReplicas" => 1,
            "domains" => %{"serviceDomains" => [], "customDomains" => []},
            "latestDeployment" => %{
              "id" => dep,
              "status" => status,
              "createdAt" => "2026-12-10T09:00:00Z",
              "meta" => %{
                "commitHash" => "9f3c2a1b7e6d5c4b",
                "commitMessage" => "Bump",
                "branch" => "main"
              },
              "instances" => [
                %{"id" => "r-#{name}", "region" => "europe-west4-drams3a", "status" => "RUNNING"}
              ]
            }
          }
        }
      end

      %{
        "environment" => %{
          "id" => @environment,
          "name" => "production",
          "serviceInstances" => %{
            "edges" => [
              node.(@service, "ket", w.deployment, w.status),
              node.("svc-pg", "Postgres", "dep-pg", "SUCCESS")
            ]
          }
        }
      }
    end)

    FakeRailway.respond(fake, "KetMetrics", fn _vars, _ -> %{"metrics" => []} end)

    FakeRailway.respond(fake, "KetVolumes", fn _vars, _ ->
      %{"environment" => %{"volumeInstances" => %{"edges" => []}}}
    end)

    FakeRailway.respond(fake, "KetDeploymentLogs", fn vars, _ ->
      %{"deploymentLogs" => lines(vars, 1200, "deploy")}
    end)

    FakeRailway.respond(fake, "KetBuildLogs", fn vars, _ ->
      %{"buildLogs" => lines(vars, 10, "build")}
    end)
  end

  # `n` lines one second apart ending 1 minute before the window's end, from startDate (inclusive) on, at most `limit`
  defp lines(vars, n, kind) do
    {:ok, to, _} = DateTime.from_iso8601(vars["endDate"])
    last = DateTime.to_unix(to) - 60
    from = if vars["startDate"], do: elem(DateTime.from_iso8601(vars["startDate"]), 1), else: nil

    for k <- (n - 1)..0//-1,
        ts = DateTime.from_unix!(last - k),
        from == nil or DateTime.compare(ts, from) != :lt do
      %{
        "timestamp" => DateTime.to_iso8601(ts),
        "message" => "#{kind} line #{n - k}",
        "severity" => if(rem(k, 100) == 0, do: "error", else: "info"),
        "attributes" => [%{"key" => "level", "value" => "x"}],
        "tags" => %{"deploymentInstanceId" => "r-ket"}
      }
    end
    |> Enum.take(vars["limit"] || 500)
  end

  defp set(c, map), do: Agent.update(c.state, &Map.merge(&1, map))

  defp poll(c, now, opts \\ []) do
    me = self()

    sink = fn _env_id, entries ->
      send(me, {:wal, entries})
      :ok
    end

    logs = fn _i, env_id, req, token ->
      send(me, {:logs, env_id, req, token})
      {:ok, %{}}
    end

    Poller.poll(c.i.id, now, [sink: sink, nodes: [], force: true, log_sink: logs] ++ opts)
  end

  defp samples do
    receive do
      {:wal, entries} -> for({:krm_sample, s} <- entries, do: s) ++ samples()
    after
      0 -> []
    end
  end

  defp log_pages do
    receive do
      {:logs, env, req, token} -> [{env, req, token} | log_pages()]
    after
      0 -> []
    end
  end

  defp calls(c, op), do: for(%{op: ^op, vars: v} <- FakeRailway.calls(c.fake), do: v)
  defp install(c), do: Repo.get!(Integration, c.i.id)
  defp op(c, name, input), do: Ops.run(name, c.owner, Map.put(input, "org_id", c.org))

  defp annotations(c),
    do: Repo.all(from a in Annotation, where: a.project_id == ^c.prj and a.kind == "deploy")

  defp events(type),
    do:
      for(
        j <- Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Ket.Webhooks.Dispatch),
        j.args["type"] == type,
        do: j.args
      )

  defp post_hook(c, auth, body) do
    e = Integrations.inbound(install(c))

    conn =
      conn(:post, "/i/v1/hooks/" <> e.id, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")

    conn = if auth, do: put_req_header(conn, "authorization", auth), else: conn
    PathDispatch.call(conn, PathDispatch.init([]))
  end

  defp deploy_payload(dep, status),
    do: %{
      "type" => "Deployment.#{String.downcase(status)}",
      "timestamp" => "2026-12-10T10:00:00Z",
      "details" => %{"status" => status, "commitHash" => "abcdef1234567", "branch" => "main"},
      "resource" => %{
        "project" => %{"id" => @project},
        "service" => %{"id" => @service, "name" => "ket"},
        "deployment" => %{"id" => dep}
      }
    }

  defp receive_all do
    for j <- Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Receive) do
      :ok = Oban.Testing.perform_job(Receive, j.args, repo: Repo.impl())
      Repo.delete_all(from o in Oban.Job, where: o.id == ^j.id)
    end
  end

  # --- deploy events --------------------------------------------------------------------------------------------------

  describe "deploy events (27 §16 idea 1)" do
    test "a missing or wrong secret is 401; a valid delivery annotates, queues events and fires the hook once",
         c do
      secret = Integrations.inbound(install(c)).secret
      body = deploy_payload("dep-9", "FAILED")

      assert post_hook(c, nil, body).status == 401
      assert post_hook(c, "Bearer wrong-secret", body).status == 401
      assert Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Receive) == []

      assert post_hook(c, "Bearer " <> secret, body).status == 202
      receive_all()

      assert [a] = annotations(c)
      assert a.source_ref == "railway:dep-9" and a.env_id == c.env.id
      assert a.text == "Deploy ket abcdef1 failed"
      assert "status:FAILED" in a.tags and "railway" in a.tags

      assert [ev] = events("railway.deploy_changed")
      assert ev["object"]["status"] == "FAILED" and ev["object"]["source"] == "webhook"
      assert ev["object"]["id"] == @service and ev["env_id"] == c.env.id
      assert [_] = events("railway.deploy_failed")
      assert events("railway.deploy_succeeded") == []

      # #565's RailwayDeployContext (Ket.Railway.Hooks), fired once from here
      assert_receive {:hook, %{"deploymentId" => "dep-9", "service" => svc} = d}, 5_000
      assert d["status"] == "FAILED" and d["commit"] == "abcdef1234567" and svc["id"] == @service

      # Railway's retry: nothing new
      assert post_hook(c, "Bearer " <> secret, body).status == 202
      receive_all()
      assert [_] = events("railway.deploy_changed")
      refute_receive {:hook, _}, 300

      # an untracked service or a payload that is not a deployment is ignored
      other = put_in(body, ["resource", "service", "id"], "svc-other")
      assert {:ok, %{"result" => "ignored"}} = Deploys.receive(c.i, Jason.encode!(other))
      assert {:ok, %{"result" => "ignored"}} = Deploys.receive(c.i, ~s({"type":"Volume.alert"}))

      # the next status of the deployment is a new event; SUCCESS queues the recovery
      assert {:ok, %{"result" => "recorded"}} =
               Deploys.receive(c.i, Jason.encode!(deploy_payload("dep-9", "SUCCESS")))

      assert [a] = annotations(c)
      assert a.text =~ "succeeded" and "status:SUCCESS" in a.tags

      assert [%{"object" => %{"previous_status" => "FAILED"}}] =
               events("railway.deploy_succeeded")
    end

    test "the railway.deploy_failed alert opens per service and railway.deploy_succeeded resolves it",
         c do
      {:ok, rule} =
        op(c, "alert_rules.create", %{
          "name" => "deploys",
          "kind" => "event",
          "metric" => "railway.deploy_failed"
        })

      object = %{"id" => @service, "service" => "ket", "status" => "FAILED"}
      bus = %{org_id: c.org, project_id: c.prj, env_id: c.env.id}

      :ok = AlertRules.on_event(Map.merge(bus, %{type: "railway.deploy_failed", object: object}))

      assert [%Incident{state: :firing}] =
               Repo.all(from i in Incident, where: i.rule_id == ^rule.id)

      :ok =
        AlertRules.on_event(
          Map.merge(bus, %{
            type: "railway.deploy_succeeded",
            object: %{object | "status" => "SUCCESS"}
          })
        )

      assert [%Incident{state: :resolved}] =
               Repo.all(from i in Incident, where: i.rule_id == ^rule.id)
    end

    test "the poller's fallback: a status change between polls is an event, the first sight is not",
         c do
      {:ok, _} = poll(c, c.now)
      assert annotations(c) == []

      set(c, %{deployment: "dep-2", status: "BUILDING"})
      {:ok, _} = poll(c, c.now + 60_000)
      assert [a] = annotations(c)
      assert a.source_ref == "railway:dep-2" and a.text == "Deploy ket 9f3c2a1 building"
      assert [%{"object" => %{"source" => "poll"}}] = events("railway.deploy_changed")

      assert_receive {:hook, %{"deploymentId" => "dep-2", "status" => "BUILDING"}}, 5_000

      # the webhook of the same status changes nothing
      assert {:ok, %{"result" => "duplicate"}} =
               Deploys.receive(c.i, Jason.encode!(deploy_payload("dep-2", "BUILDING")))

      set(c, %{status: "SUCCESS"})
      {:ok, _} = poll(c, c.now + 120_000)

      assert [%{"object" => %{"previous_status" => "BUILDING"}}] =
               events("railway.deploy_succeeded")
    end

    test "railway_events.register creates the notification rule with the endpoint's secret", c do
      {:ok, _, _} =
        Integrations.update(%{org_id: c.org}, c.i.id, %{config: %{"workspace_id" => "ws-acme"}})

      FakeRailway.respond(c.fake, "KetNotificationRuleCreate", fn vars, _ ->
        %{
          "notificationRuleCreate" => %{
            "id" => "rule-1",
            "eventTypes" => vars["input"]["eventTypes"]
          }
        }
      end)

      assert {:ok, out} = op(c, "railway_events.register", %{"id" => "railway"})
      assert out.rule_id == "rule-1" and out.event_types == Deploys.event_types()
      e = Integrations.inbound(install(c))
      assert String.ends_with?(out.url, "/i/v1/hooks/" <> e.id)

      assert [%{"input" => input}] = calls(c, "KetNotificationRuleCreate")
      assert input["workspaceId"] == "ws-acme" and input["projectId"] == @project

      assert [%{"type" => "webhook", "headers" => %{"Authorization" => auth}}] =
               input["channelConfigs"]

      assert auth == "Bearer " <> e.secret
      assert install(c).config["events_rule_id"] == "rule-1"
      assert calls(c, "KetNotificationRuleDelete") == []

      # registering again (e.g. after a secret rotation) deletes the replaced rule at Railway
      FakeRailway.respond(c.fake, "KetNotificationRuleCreate", fn _vars, _ ->
        %{"notificationRuleCreate" => %{"id" => "rule-2", "eventTypes" => []}}
      end)

      FakeRailway.respond(c.fake, "KetNotificationRuleDelete", fn _vars, _ ->
        %{"notificationRuleDelete" => true}
      end)

      assert {:ok, %{rule_id: "rule-2"}} = op(c, "railway_events.register", %{"id" => "railway"})
      assert [%{"id" => "rule-1"}] = calls(c, "KetNotificationRuleDelete")
      assert install(c).config["events_rule_id"] == "rule-2"

      # no workspace known: refused before any call
      {:ok, _, _} =
        Integrations.update(%{org_id: c.org}, c.i.id, %{config: %{"workspace_id" => nil}})

      assert {:error, %Ket.Error{code: :invalid_input, details: %{reason: "no_workspace"}}} =
               op(c, "railway_events.register", %{"id" => "railway"})
    end

    test "railway_deployments.list pages Railway's deployments of tracked services", c do
      FakeRailway.respond(c.fake, "KetDeployments", fn vars, _ ->
        edges =
          for {id, sid, st} <- [
                {"dep-3", @service, "SUCCESS"},
                {"dep-x", "svc-untracked", "SUCCESS"},
                {"dep-2", @service, "FAILED"}
              ],
              do: %{
                "node" => %{
                  "id" => id,
                  "status" => st,
                  "serviceId" => sid,
                  "createdAt" => "2026-12-10T09:00:00Z",
                  "canRollback" => true,
                  "meta" => %{"commitHash" => "c0ffee", "commitAuthor" => "dana"},
                  "instances" => []
                }
              }

        %{
          "deployments" => %{
            "edges" => Enum.take(edges, vars["first"]),
            "pageInfo" => %{"hasNextPage" => vars["after"] == nil, "endCursor" => "cur-1"}
          }
        }
      end)

      FakeRailway.respond(c.fake, "KetDeploymentEvents", fn _vars, _ ->
        %{
          "deploymentEvents" => %{
            "edges" => [%{"node" => %{"id" => "e1", "step" => "BUILD_IMAGE", "createdAt" => "x"}}]
          }
        }
      end)

      assert {:ok, %{deployments: [d], next: "cur-1"}} =
               op(c, "railway_deployments.list", %{
                 "id" => "railway",
                 "limit" => 1,
                 "events" => true
               })

      assert d.id == "dep-3" and d.commit_sha == "c0ffee" and d.author == "dana" and
               d.can_rollback

      assert [%{step: "BUILD_IMAGE"}] = d.events

      assert {:ok, %{deployments: rows, next: nil}} =
               op(c, "railway_deployments.list", %{"id" => "railway", "after" => "cur-1"})

      assert Enum.map(rows, & &1.id) == ["dep-3", "dep-2"]

      assert {:error, %Ket.Error{code: :not_found}} =
               op(c, "railway_deployments.list", %{"id" => "railway", "service_id" => "nope"})
    end
  end

  # --- usage and cost -------------------------------------------------------------------------------------------------

  describe "usage and cost (27 §16 idea 2)" do
    test "usage fixtures become series and the summary; the railway.cost alert fires", c do
      {:ok, %{ran: ran}} = poll(c, c.now)
      assert "usage" in ran
      s = samples()

      [v] = calls(c, "KetUsage")
      assert v["projectId"] == @project and String.ends_with?(v["startDate"], "-01T00:00:00Z")

      # per service (Ket 4.10, Postgres 0.82) and the project's total
      current = for(x <- s, x.metric == "railway.cost.current", do: x.value) |> Enum.sort()
      assert length(current) == 3

      for {v, want} <- Enum.zip(current, [0.8167, 4.1, 4.9167]),
          do: assert_in_delta(v, want, 0.001)

      assert [est] = for(x <- s, x.metric == "railway.cost.estimated", do: x)
      assert_in_delta est.value, 14.75, 0.001
      assert est.labels["railway.scope"] == "project"

      assert Enum.any?(
               s,
               &(&1.metric == "railway.usage" and &1.labels["railway.measurement"] == "cpu")
             )

      assert {:ok, %{projects: [p]}} = op(c, "railway_usage.get", %{"id" => "railway"})
      assert p.project_id == @project and p.current_usd == 4.92 and p.estimated_usd == 14.75
      by = Map.new(p.services, &{&1.service_id, &1.current_usd})
      assert by[@service] == 4.1 and by["svc-pg"] == 0.82

      assert %{measurement: "cpu", estimated_usd: 8.0} =
               Enum.find(p.measurements, &(&1.measurement == "cpu"))

      {:ok, rule} =
        op(c, "alert_rules.create", %{
          "name" => "Railway bill",
          "metric" => "railway.cost",
          "op" => ">",
          "threshold" => 10,
          "group_by" => ["connection"]
        })

      rule = Repo.get!(Rule, rule.id)
      AlertRules.evaluate_rule(rule, DateTime.utc_now(), nodes: @nodes)

      assert [%Incident{labels: %{"connection" => "railway"}, value: value}] =
               Repo.all(from i in Incident, where: i.rule_id == ^rule.id)

      assert_in_delta value, 14.75, 0.001

      # refresh reads Railway now, on demand
      assert {:ok, %{projects: [_]}} =
               op(c, "railway_usage.get", %{"id" => "railway", "refresh" => true})

      assert length(calls(c, "KetUsage")) == 2
    end

    test "Mapping.usage prices measurements and skips unknown ones" do
      data = %{
        "usage" => [
          %{"measurement" => "CPU_USAGE", "value" => 43_200.0, "tags" => %{"serviceId" => "s1"}},
          %{"measurement" => "AGENT_SPEND_USD", "value" => 9.0, "tags" => %{"serviceId" => "s1"}},
          %{"measurement" => "NETWORK_TX_GB", "value" => 10, "tags" => %{"serviceId" => "s2"}}
        ],
        "estimatedUsage" => [%{"measurement" => "CPU_USAGE", "estimatedValue" => 86_400.0}]
      }

      svc = %{id: "s1", name: "api", project: "shop"}
      {series, summary} = Mapping.usage(data, %{"s1" => svc}, svc, 1_796_464_800_000)

      assert_in_delta summary["current_usd"], 20.5, 1.0e-9
      assert_in_delta summary["estimated_usd"], 40.0, 1.0e-9
      assert summary["services"] == %{"s1" => 20.0, "s2" => 0.5}
      # s2 is not tracked: no series of its own
      refute Enum.any?(series, &(&1.monitor == {:service, "s2"}))
      assert Enum.map(summary["measurements"], & &1["measurement"]) == ["cpu", "network_egress"]
    end
  end

  # --- logs -----------------------------------------------------------------------------------------------------------

  describe "log import (27 §16 idea 3)" do
    test "deploy logs page through 500-line reads from the watermark; build logs until done", c do
      {:ok, _} = poll(c, c.now)
      assert log_pages() == []
      assert calls(c, "KetDeploymentLogs") == []

      {:ok, _} =
        op(c, "railway_services.update", %{
          "id" => "railway",
          "service_id" => @service,
          "logs" => true,
          "build_logs" => true
        })

      {:ok, %{ran: ran}} = poll(c, c.now)
      assert "logs" in ran
      pages = log_pages() |> Enum.reverse()
      {deploy, build} = Enum.split_with(pages, fn {_, _, t} -> t =~ "railway-logs:deploy" end)

      # 10 minutes back at first sight: about 540 lines, in pages of 500 (the page boundary is read twice)
      reads = calls(c, "KetDeploymentLogs")

      assert length(reads) == 2 and
               Enum.all?(reads, &(&1["limit"] == 500 and &1["deploymentId"] == "dep-1"))

      [{env, req, _} | _] = deploy
      assert env == c.env.id

      records =
        for {_, r, _} <- deploy,
            rl <- r["resourceLogs"],
            sl <- rl["scopeLogs"],
            rec <- sl["logRecords"],
            do: rec

      distinct = records |> Enum.map(& &1["timeUnixNano"]) |> Enum.uniq() |> length()
      assert distinct in 540..541

      [rl] = req["resourceLogs"]
      attrs = Map.new(rl["resource"]["attributes"], &{&1["key"], &1["value"]["stringValue"]})
      assert attrs["service.name"] == "ket"
      rec = hd(hd(rl["scopeLogs"])["logRecords"])

      assert rec["body"]["stringValue"] =~ "deploy line" and
               rec["severityText"] in ["info", "error"]

      rattrs = Map.new(rec["attributes"], &{&1["key"], &1["value"]["stringValue"]})
      assert rattrs["railway.log"] == "deploy" and rattrs["railway.replica_id"] == "r-ket"

      assert [{_, _, _}] = build
      assert %{"done" => true} = install(c).cursor["build_logs"][@service]
      wm = install(c).cursor["logs"][@service]["wm"]
      assert wm >= c.now - 5 * 60_000

      # the next run starts at the watermark; build logs are done
      {:ok, _} = poll(c, c.now + 60_000)
      reads = calls(c, "KetDeploymentLogs")
      {:ok, from, _} = DateTime.from_iso8601(List.last(reads)["startDate"])
      assert DateTime.to_unix(from, :millisecond) == wm
      assert length(calls(c, "KetBuildLogs")) == 1
      assert Logs.calls(%{services: [%{logs: true, build_logs: false}]}) == 1
    end
  end

  describe "log import: one crowded millisecond" do
    test "a full page whose lines share one timestamp moves the next read past it", c do
      stamp = c.now - 120_000
      at = stamp |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

      FakeRailway.respond(c.fake, "KetDeploymentLogs", fn vars, _ ->
        from =
          if vars["startDate"],
            do:
              vars["startDate"]
              |> DateTime.from_iso8601()
              |> elem(1)
              |> DateTime.to_unix(:millisecond)

        crowd =
          for n <- 1..600, do: %{"timestamp" => at, "message" => "line #{n}", "attributes" => []}

        %{"deploymentLogs" => if(from && from > stamp, do: [], else: Enum.take(crowd, 500))}
      end)

      {:ok, _} =
        op(c, "railway_services.update", %{
          "id" => "railway",
          "service_id" => @service,
          "logs" => true
        })

      {:ok, _} = poll(c, c.now)
      [_first, second] = calls(c, "KetDeploymentLogs")
      {:ok, from, _} = DateTime.from_iso8601(second["startDate"])
      assert DateTime.to_unix(from, :millisecond) == stamp + 1
    end
  end

  # --- settings, limits -----------------------------------------------------------------------------------------------

  describe "recommended settings and limits (27 §16 ideas 5, 6)" do
    setup c do
      FakeRailway.respond(c.fake, "KetServiceSettings", fn vars, _ ->
        %{
          "serviceInstance" => %{
            "id" => "si-1",
            "serviceId" => vars["serviceId"],
            "serviceName" => "ket",
            "healthcheckPath" => nil,
            "drainingSeconds" => 10,
            "overlapSeconds" => 30,
            "restartPolicyType" => "ON_FAILURE",
            "sleepApplication" => false,
            "tracingEnabled" => true,
            "numReplicas" => 2,
            "region" => "europe-west4-drams3a",
            "usesConfigAsCode" => false
          }
        }
      end)

      FakeRailway.respond(c.fake, "KetServiceInstanceUpdate", fn _vars, _ ->
        %{"serviceInstanceUpdate" => true}
      end)

      FakeRailway.respond(c.fake, "KetServiceInstanceLimitsUpdate", fn _vars, _ ->
        %{"serviceInstanceLimitsUpdate" => true}
      end)

      :ok
    end

    test "check diffs, apply sends one update, limits update", c do
      assert {:ok, view} = op(c, "railway_settings.check", %{})
      by = Map.new(view.checks, &{&1.key, &1})
      refute by["healthcheck_path"].ok or by["draining_seconds"].ok or by["restart_policy"].ok
      assert by["overlap_seconds"].ok and by["sleep"].ok and by["tracing"].ok and by["volume"].ok
      refute by["volume"].applicable
      assert view.replicas == 2 and view.service_id == @service

      assert {:ok, out} = op(c, "railway_settings.apply_recommended", %{})
      assert Enum.sort(out.applied) == ~w(draining_seconds healthcheck_path restart_policy)

      assert [%{"serviceId" => @service, "environmentId" => @environment, "input" => input}] =
               calls(c, "KetServiceInstanceUpdate")

      assert input == %{
               "healthcheckPath" => "/_health/ready",
               "drainingSeconds" => 30,
               "restartPolicyType" => "ALWAYS"
             }

      assert {:error, %Ket.Error{code: :invalid_input}} =
               op(c, "railway_settings.apply_recommended", %{"keys" => ["volume"]})

      assert {:ok, %{vcpus: vcpus, memory_gb: memory}} =
               op(c, "railway_limits.update", %{"vcpus" => 2, "memory_gb" => 4})

      assert vcpus == 2 and memory == 4

      assert [%{"input" => %{"serviceId" => @service, "vCPUs" => v, "memoryGB" => m}}] =
               calls(c, "KetServiceInstanceLimitsUpdate")

      assert v == 2 and m == 4

      assert {:error, %Ket.Error{code: :invalid_input}} = op(c, "railway_limits.update", %{})
    end
  end

  # --- the tracing preset ---------------------------------------------------------------------------------------------

  describe "the Railway tracing preset (27 §16 idea 4)" do
    test "exports to Railway's receiver with its headers; refused while tracing is off", c do
      assert {:error, %Ket.Error{details: %{reason: "no_tracing"}}} =
               op(c, "railway_tracing.preset", %{"project_id" => c.prj})

      obs = FakeObs.start()
      on_exit(fn -> FakeObs.stop(obs) end)
      saved = Application.get_env(:ket, Ket.Integrations.Kinds.Otlp)
      Application.put_env(:ket, Ket.Integrations.Kinds.Otlp, allow_hosts: ["127.0.0.1"])
      on_exit(fn -> Application.put_env(:ket, Ket.Integrations.Kinds.Otlp, saved || []) end)

      rw = %{
        c.rw
        | tracing: true,
          otlp_endpoint: obs.url,
          otlp_headers: "x-railway-token=t%3D1, foo=bar"
      }

      Application.put_env(
        :ket,
        Ket.Railway,
        Keyword.put(Application.get_env(:ket, Ket.Railway), :env, rw)
      )

      assert {:ok, out} = op(c, "railway_tracing.preset", %{"project_id" => c.prj})
      assert out.kind == "otlp" and out.name == "railway-tracing"
      assert out.config["endpoint"] == obs.url and out.config["protocol"] == "http/protobuf"
      assert out.config["signals"] == ~w(request_traces script_spans ai_spans)
      assert out.credential_keys == ["headers"]

      assert {:ok, _} = op(c, "integrations.test", %{"project_id" => c.prj, "id" => out.id})
      assert [%{path: "/v1/traces", headers: h}] = FakeObs.posts(obs)
      assert h["x-railway-token"] == "t=1" and h["foo"] == "bar"

      assert Railway.otlp_headers("a=1,=x,b") == %{"a" => "1"}
    end
  end
end
