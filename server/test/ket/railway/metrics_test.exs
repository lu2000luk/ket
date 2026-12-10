defmodule Ket.Railway.MetricsTest do
  # Railway metrics as KRM metrics (#564, 27 §6–§8) against Ket.Test.FakeRailway: the §7.2 mapping per measurement
  # and unit, service and replica monitors with the state mapping, retirement and self-monitor adoption, the
  # poller's streams (per replica, the DEPLOYMENT_ID fallback, the environment-wide query and its per-service
  # fallback, overlap windows, service sums, counters by accumulation), the budget of the default schedule, the
  # backfill cursor and the railway_services / railway_metrics Ops. Node-global app env: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Integrations, Ops, Railway, Tenancy}
  alias Ket.Krm.{IngestState, Monitor}
  alias Ket.Krm.Self, as: KrmSelf
  alias Ket.Ops.Railway.ReplicasList
  alias Ket.Railway.{Budget, Env, Mapping, Monitors, Poller}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeRailway

  @env_fixture Path.expand("../../fixtures/railway/env/new.json", __DIR__)
  @project "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10"
  @environment "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71"
  @service "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6"
  @r1 "0f1e2d3c-4b5a-4968-8776-655443322110"
  @r2 "11111111-aaaa-4bbb-8ccc-dddddddddddd"
  @pg1 "22222222-aaaa-4bbb-8ccc-dddddddddddd"
  @eu "europe-west4-drams3a"
  @us "us-west2"

  setup do
    saved = Application.get_env(:ket, Ket.Railway)
    fake = FakeRailway.start()
    rw = @env_fixture |> File.read!() |> Jason.decode!() |> Env.read()
    Application.put_env(:ket, Ket.Railway, env: rw, api_url: fake.url, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      FakeRailway.stop(fake)
      Application.put_env(:ket, Ket.Railway, saved || [])
    end)

    IngestState.reset()
    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    token = "rw-metrics-" <> suffix

    FakeRailway.put_token(fake, token, %{
      kind: :project,
      project_id: @project,
      environment_id: @environment,
      service_id: @service,
      workspace_id: "ws-acme"
    })

    {:ok, org} = Tenancy.create_org(%{slug: "rw-" <> suffix, name: "Acme"})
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
        # the edge stream (#567) has its own tests (Ket.Railway.EdgeTest)
        %{token: token, env_id: env.id, services: ["svc-pg"], edge_sync: "off"},
        check,
        "test"
      )

    # live streams only unless a test backfills
    {:ok, i} = Poller.cancel_backfill(i, i.config["services"])
    on_exit(fn -> Budget.reset(Budget.key(token)) end)

    state = start_supervised!({Agent, fn -> world() end})
    handlers(fake, state)

    %{
      fake: fake,
      state: state,
      i: i,
      org: org.id,
      env: env,
      owner: %Actor{kind: :member, id: m.id, org_id: org.id},
      now: System.system_time(:millisecond)
    }
  end

  # --- the fake world: services, deployments and replicas over time -------------------------------------------------

  defp world,
    do: %{
      replica_tags: true,
      env_wide: :ok,
      services: %{
        @service => %{
          name: "ket",
          region: @eu,
          deployment: "dep-1",
          domain: true,
          instances: [
            %{"id" => @r1, "region" => @eu, "status" => "RUNNING"},
            %{"id" => @r2, "region" => @us, "status" => "RUNNING"}
          ]
        },
        "svc-pg" => %{
          name: "Postgres",
          region: @eu,
          deployment: "dep-pg",
          domain: false,
          instances: [%{"id" => @pg1, "region" => @eu, "status" => "RUNNING"}]
        }
      },
      volumes: [
        %{
          "id" => "vi-1",
          "volumeId" => "vol-pg",
          "serviceId" => "svc-pg",
          "mountPath" => "/var/lib/postgresql/data",
          "currentSizeMB" => 1200.0,
          "sizeMB" => 5000,
          "region" => @eu,
          "state" => "READY",
          "volume" => %{"id" => "vol-pg", "name" => "pg-data"}
        }
      ]
    }

  defp set(c, fun), do: Agent.update(c.state, fun)

  defp handlers(fake, state) do
    FakeRailway.respond(fake, "KetInstances", fn vars, _ ->
      w = Agent.get(state, & &1)

      edges =
        for {sid, s} <- w.services do
          %{
            "node" => %{
              "serviceId" => sid,
              "serviceName" => s.name,
              "region" => s.region,
              "numReplicas" => length(s.instances),
              "domains" => %{
                "serviceDomains" =>
                  if(s.domain, do: [%{"domain" => "#{s.name}.up.railway.app"}], else: []),
                "customDomains" => []
              },
              "latestDeployment" => %{
                "id" => s.deployment,
                "status" => "SUCCESS",
                "createdAt" => "2026-12-10T09:00:00Z",
                "instances" => s.instances
              }
            }
          }
        end

      # `paged`: one service instance per page
      conn =
        cond do
          not Map.get(w, :paged, false) ->
            %{"edges" => edges}

          vars["after"] == nil ->
            %{
              "edges" => Enum.take(edges, 1),
              "pageInfo" => %{"hasNextPage" => true, "endCursor" => "p2"}
            }

          true ->
            %{
              "edges" => Enum.drop(edges, 1),
              "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
            }
        end

      %{
        "environment" => %{
          "id" => @environment,
          "name" => "production",
          "serviceInstances" => conn
        }
      }
    end)

    FakeRailway.respond(fake, "KetMetrics", fn vars, _ ->
      metrics(Agent.get(state, & &1), vars)
    end)

    FakeRailway.respond(fake, "KetVolumes", fn _vars, _ ->
      w = Agent.get(state, & &1)

      %{
        "environment" => %{
          "volumeInstances" => %{"edges" => for(v <- w.volumes, do: %{"node" => v})}
        }
      }
    end)

    FakeRailway.respond(fake, "KetVolumeMetrics", fn vars, _ ->
      %{
        "metrics" => [
          %{
            "measurement" => "DISK_USAGE_GB",
            "tags" => %{"volumeId" => vars["volumeId"]},
            "values" => values(vars, 1.25)
          },
          %{
            "measurement" => "BACKUP_USAGE_GB",
            "tags" => %{"volumeId" => vars["volumeId"]},
            "values" => values(vars, 0.4)
          }
        ]
      }
    end)

    FakeRailway.respond(fake, "KetHttpMetrics", fn vars, _ ->
      step = Map.put(vars, "sampleRateSeconds", vars["stepSeconds"])

      %{
        "httpMetricsGroupedByStatus" => [
          %{"statusCode" => 200, "samples" => values(step, 30.0)},
          %{"statusCode" => 502, "samples" => values(step, 1.0)}
        ],
        "httpDurationMetrics" => %{
          "samples" =>
            for(
              %{"ts" => ts} <- values(step, 0),
              do: %{"ts" => ts, "p50" => 12.0, "p90" => 40.0, "p95" => 55.0, "p99" => 120.0}
            )
        }
      }
    end)
  end

  # CPU 0.25 vCPU, memory 0.5 GB, network 0.001 GB per sample, ephemeral disk 1 or 2 GB per replica
  defp metrics(w, vars) do
    if w.env_wide == :error and vars["serviceId"] == nil,
      do: {:error, "Problem processing request"},
      else: %{"metrics" => results(w, vars)}
  end

  defp results(w, vars) do
    by = vars["groupBy"] || []
    sids = if vars["serviceId"], do: [vars["serviceId"]], else: Map.keys(w.services)
    per_replica = "DEPLOYMENT_INSTANCE_ID" in by and w.replica_tags
    tag_service = "SERVICE_ID" in by and w.env_wide != :untagged

    for sid <- sids,
        s = w.services[sid],
        {group, n} <- groups(s, per_replica),
        {m, v} <- measurements(group) do
      tags = tags(s, sid, group, per_replica, tag_service)
      %{"measurement" => m, "tags" => tags, "values" => values(vars, v * n)}
    end
  end

  defp measurements(group),
    do: [
      {"CPU_USAGE", 0.25},
      {"MEMORY_USAGE_GB", 0.5},
      {"NETWORK_RX_GB", 0.001},
      {"EPHEMERAL_DISK_USAGE_GB", if(group["id"] == @r2, do: 2.0, else: 1.0)},
      {"CPU_USAGE_2", 9.9}
    ]

  defp tags(s, sid, group, per_replica, tag_service) do
    tags = %{"deploymentId" => s.deployment, "region" => group["region"]}
    tags = if per_replica, do: Map.put(tags, "deploymentInstanceId", group["id"]), else: tags
    if tag_service, do: Map.put(tags, "serviceId", sid), else: tags
  end

  # per replica: one group per instance; per deployment: one group carrying the replica count
  defp groups(s, true), do: for(i <- s.instances, do: {i, 1})
  defp groups(s, false), do: [{%{"region" => s.region}, length(s.instances)}]

  defp values(vars, v) do
    {:ok, from, _} = DateTime.from_iso8601(vars["startDate"])
    {:ok, to, _} = DateTime.from_iso8601(vars["endDate"])
    step = vars["sampleRateSeconds"] || 30
    first = div(DateTime.to_unix(from) + step - 1, step) * step
    for ts <- first..DateTime.to_unix(to)//step, do: %{"ts" => ts, "value" => v}
  end

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp poll(c, now, opts \\ []) do
    me = self()

    sink = fn env_id, entries ->
      send(me, {:wal, env_id, entries})
      :ok
    end

    nodes = Keyword.get(opts, :nodes, [node_a(now)])
    Poller.poll(c.i.id, now, [sink: sink, nodes: nodes, force: true] ++ opts)
  end

  defp node_a(now),
    do: %{
      replica_id: @r1,
      region: @eu,
      deployment_id: "dep-1",
      hostname: "ket-host-a",
      started_ms: now - 60_000
    }

  defp samples do
    receive do
      {:wal, _env, entries} -> for({:krm_sample, s} <- entries, do: s) ++ samples()
    after
      0 -> []
    end
  end

  defp monitors(c),
    do: Repo.all(from m in Monitor, where: m.env_id == ^c.env.id, order_by: m.name)

  defp monitor(c, name), do: Enum.find(monitors(c), &(&1.name == name))
  defp mid(m), do: elem(Ket.ID.decode(m.id, "krm"), 1)

  defp of(samples, m, metric),
    do: Enum.filter(samples, &(&1.monitor_id == mid(m) and &1.metric == metric))

  defp cursor(c), do: Repo.get!(Ket.Integrations.Integration, c.i.id).cursor
  defp calls(c, op), do: for(%{op: ^op, vars: v} <- FakeRailway.calls(c.fake), do: v)

  # --- mapping ------------------------------------------------------------------------------------------------------

  describe "mapping (27 §7.2)" do
    test "every measurement: name, unit, kind, scale and labels" do
      svc = %{id: "s1", name: "api", project: "shop", environment: "production", region: @eu}

      results =
        for m <-
              ~w(CPU_USAGE CPU_LIMIT MEMORY_USAGE_GB MEMORY_LIMIT_GB NETWORK_RX_GB NETWORK_TX_GB
                     EPHEMERAL_DISK_USAGE_GB CPU_USAGE_2 AGENT_SPEND_USD) do
          %{
            "measurement" => m,
            "tags" => %{
              "serviceId" => "s1",
              "deploymentInstanceId" => "r-1",
              "deploymentId" => "d-1",
              "region" => @us
            },
            "values" => [%{"ts" => 1_796_464_800, "value" => 2.0}]
          }
        end

      series = Mapping.metrics(results, %{"s1" => svc})

      golden =
        for s <- series, into: %{} do
          {{elem(s.monitor, 0), s.name, s.labels["network.io.direction"]},
           {s.unit, s.kind, s.acc, s.points}}
        end

      assert golden == %{
               {:replica, "container.cpu.usage", nil} =>
                 {"{cpu}", "gauge", false, [{1_796_464_800_000, 2.0}]},
               {:replica, "railway.cpu.limit", nil} =>
                 {"{cpu}", "gauge", false, [{1_796_464_800_000, 2.0}]},
               {:replica, "container.memory.usage", nil} =>
                 {"By", "gauge", false, [{1_796_464_800_000, 2.0e9}]},
               {:replica, "railway.memory.limit", nil} =>
                 {"By", "gauge", false, [{1_796_464_800_000, 2.0e9}]},
               {:replica, "railway.memory.utilization", nil} =>
                 {"1", "gauge", false, [{1_796_464_800_000, 1.0}]},
               {:replica, "container.network.io", "receive"} =>
                 {"By", "counter", true, [{1_796_464_800_000, 2.0e9}]},
               {:replica, "container.network.io", "transmit"} =>
                 {"By", "counter", true, [{1_796_464_800_000, 2.0e9}]},
               {:replica, "container.filesystem.usage", nil} =>
                 {"By", "gauge", false, [{1_796_464_800_000, 2.0e9}]},
               {:service, "container.cpu.usage", nil} =>
                 {"{cpu}", "gauge", false, [{1_796_464_800_000, 2.0}]},
               {:service, "railway.cpu.limit", nil} =>
                 {"{cpu}", "gauge", false, [{1_796_464_800_000, 2.0}]},
               {:service, "container.memory.usage", nil} =>
                 {"By", "gauge", false, [{1_796_464_800_000, 2.0e9}]},
               {:service, "railway.memory.limit", nil} =>
                 {"By", "gauge", false, [{1_796_464_800_000, 2.0e9}]},
               {:service, "railway.memory.utilization", nil} =>
                 {"1", "gauge", false, [{1_796_464_800_000, 1.0}]},
               {:service, "container.network.io", "receive"} =>
                 {"By", "counter", true, [{1_796_464_800_000, 2.0e9}]},
               {:service, "container.network.io", "transmit"} =>
                 {"By", "counter", true, [{1_796_464_800_000, 2.0e9}]},
               {:service, "container.filesystem.usage", nil} =>
                 {"By", "gauge", false, [{1_796_464_800_000, 2.0e9}]}
             }

      replica =
        Enum.find(series, &(&1.monitor == {:replica, "r-1"} and &1.name == "container.cpu.usage"))

      assert replica.labels == %{
               "railway.project" => "shop",
               "railway.environment" => "production",
               "railway.service" => "api",
               "railway.service_id" => "s1",
               "railway.region" => @us,
               "railway.replica_id" => "r-1",
               "railway.deployment_id" => "d-1"
             }

      sum =
        Enum.find(series, &(&1.monitor == {:service, "s1"} and &1.name == "container.cpu.usage"))

      assert sum.labels["railway.region"] == @eu and
               not Map.has_key?(sum.labels, "railway.replica_id")
    end

    test "service sums replicas, max for ephemeral disk; untracked services and other measurements are skipped" do
      svc = %{id: "s1", name: "api"}

      v = fn iid, m, x ->
        %{
          "measurement" => m,
          "tags" => %{"serviceId" => "s1", "deploymentInstanceId" => iid},
          "values" => [%{"ts" => 10, "value" => x}]
        }
      end

      results = [
        v.("a", "CPU_USAGE", 0.5),
        v.("b", "CPU_USAGE", 0.25),
        v.("a", "EPHEMERAL_DISK_USAGE_GB", 1.0),
        v.("b", "EPHEMERAL_DISK_USAGE_GB", 3.0),
        %{
          "measurement" => "CPU_USAGE",
          "tags" => %{"serviceId" => "other"},
          "values" => [%{"ts" => 10, "value" => 7.0}]
        }
      ]

      series =
        Mapping.metrics(results, %{
          "s1" => Map.put(svc, :measurements, ["CPU_USAGE", "EPHEMERAL_DISK_USAGE_GB"])
        })

      sum = fn name ->
        Enum.find(series, &(&1.monitor == {:service, "s1"} and &1.name == name)).points
      end

      assert sum.("container.cpu.usage") == [{10_000, 0.75}]
      assert sum.("container.filesystem.usage") == [{10_000, 3.0e9}]
      assert length(series) == 6

      only_cpu = Mapping.metrics(results, %{"s1" => Map.put(svc, :measurements, ["CPU_USAGE"])})
      assert Enum.all?(only_cpu, &(&1.name == "container.cpu.usage"))
      refute Mapping.per_replica?([%{"tags" => %{"deploymentId" => "d"}}])
    end

    test "volumes, backups, size and utilization; HTTP requests by status and duration quantiles" do
      svc = %{id: "pg", name: "Postgres"}

      vi = %{
        "volumeId" => "vol-1",
        "sizeMB" => 2000,
        "region" => @eu,
        "volume" => %{"name" => "pg-data"}
      }

      results = [
        %{"measurement" => "DISK_USAGE_GB", "values" => [%{"ts" => 60, "value" => 0.5}]},
        %{"measurement" => "BACKUP_USAGE_GB", "values" => [%{"ts" => 60, "value" => 0.1}]}
      ]

      by = Map.new(Mapping.volume(results, vi, svc, 99_000), &{&1.name, &1})
      assert by["railway.volume.usage"].points == [{60_000, 5.0e8}]
      assert by["railway.backup.usage"].points == [{60_000, 1.0e8}]
      assert by["railway.volume.size"].points == [{99_000, 2.0e9}]
      assert by["railway.volume.utilization"].points == [{60_000, 0.25}]
      assert by["railway.volume.utilization"].unit == "1"
      assert by["railway.volume.usage"].labels["railway.volume"] == "pg-data"
      assert by["railway.volume.usage"].labels["railway.volume_id"] == "vol-1"

      data = %{
        "httpMetricsGroupedByStatus" => [
          %{"statusCode" => 503, "samples" => [%{"ts" => 60, "value" => 4.0}]}
        ],
        "httpDurationMetrics" => %{
          "samples" => [%{"ts" => 60, "p50" => 1.0, "p90" => 2.0, "p95" => 3.0, "p99" => 4.0}]
        }
      }

      http = Mapping.http(data, svc)
      req = Enum.find(http, &(&1.name == "railway.http.requests"))
      assert {req.unit, req.kind, req.acc} == {"{request}", "counter", true}
      assert req.labels["http.response.status_code"] == "503"

      assert for(
               s <- http,
               s.name == "railway.http.duration",
               into: %{},
               do: {s.labels["quantile"], {s.unit, s.points}}
             ) ==
               %{
                 "0.5" => {"ms", [{60_000, 1.0}]},
                 "0.9" => {"ms", [{60_000, 2.0}]},
                 "0.95" => {"ms", [{60_000, 3.0}]},
                 "0.99" => {"ms", [{60_000, 4.0}]}
               }
    end
  end

  # --- monitors -----------------------------------------------------------------------------------------------------

  describe "monitors (27 §6.2)" do
    test "service and replica monitors appear, Ket's replica is the self-monitor matched by replica id",
         c do
      assert {:ok, %{errors: errors}} = poll(c, c.now)
      assert errors == %{}

      names = Enum.map(monitors(c), & &1.name)

      assert names == [
               "ket@ket-host-a",
               "rw.ket",
               "rw.ket.11111111",
               "rw.postgres",
               "rw.postgres.22222222"
             ]

      self = monitor(c, "ket@ket-host-a")
      assert self.self and self.platform == "railway" and self.group_key == "railway:" <> @service
      assert self.platform_ref["replica_id"] == @r1 and self.platform_ref["status"] == "RUNNING"
      assert self.state == "online"

      svc = monitor(c, "rw.ket")
      assert svc.platform_ref["kind"] == "service" and svc.platform_ref["project"] == "shop"
      assert svc.state == "online"
      assert monitor(c, "rw.postgres").group_key == "railway:svc-pg"
    end

    test "service instances are read across pages; a service past the first page is present", c do
      set(c, &Map.put(&1, :paged, true))
      assert {:ok, %{errors: errors}} = poll(c, c.now)
      assert errors == %{}

      assert Enum.count(FakeRailway.calls(c.fake), &(&1.op == "KetInstances")) == 2
      assert monitor(c, "rw.postgres").state == "online"
      assert monitor(c, "rw.postgres.22222222").state == "online"
    end

    test "states follow Railway; replicas retire when removed or gone for 10 minutes, then are deleted",
         c do
      set(c, fn w ->
        put_in(w, [:services, @service, :instances], [
          %{"id" => @r1, "region" => @eu, "status" => "RUNNING"},
          %{"id" => @r2, "region" => @us, "status" => "INITIALIZING"}
        ])
      end)

      {:ok, _} = poll(c, c.now)
      assert monitor(c, "rw.ket.11111111").state == "pending"

      set(c, &put_in(&1, [:services, @service, :instances, Access.at(1), "status"], "CRASHED"))
      {:ok, _} = poll(c, c.now + 60_000)
      assert monitor(c, "rw.ket.11111111").state == "degraded"

      # a new deployment: r3 replaces both; r1 (self) and r2 stay until 10 minutes have passed
      r3 = "33333333-aaaa-4bbb-8ccc-dddddddddddd"

      set(c, fn w ->
        w
        |> put_in([:services, @service, :deployment], "dep-2")
        |> put_in([:services, @service, :instances], [
          %{"id" => r3, "region" => @eu, "status" => "RUNNING"}
        ])
      end)

      {:ok, _} = poll(c, c.now + 120_000, nodes: [])
      assert monitor(c, "rw.ket.11111111").state == "degraded"
      assert monitor(c, "rw.ket.33333333").platform_ref["deployment_id"] == "dep-2"

      {:ok, _} = poll(c, c.now + 120_000 + 11 * 60_000, nodes: [])
      assert monitor(c, "rw.ket.11111111").state == "retired"
      assert monitor(c, "ket@ket-host-a").state == "retired"
      assert monitor(c, "rw.ket").state == "online"

      set(c, &put_in(&1, [:services, @service, :instances, Access.at(0), "status"], "REMOVED"))
      {:ok, _} = poll(c, c.now + 15 * 60_000, nodes: [])
      assert monitor(c, "rw.ket.33333333").state == "retired"
      assert monitor(c, "rw.ket").state == "offline"

      # retired monitors do not count toward the cap and are deleted after railway.retired_keep
      assert Monitors.delete_retired(DateTime.add(DateTime.utc_now(), 29 * 86_400), 30) == 0
      assert Monitors.delete_retired(DateTime.add(DateTime.utc_now(), 31 * 86_400), 30) == 3
      assert Enum.map(monitors(c), & &1.name) == ["rw.ket", "rw.postgres", "rw.postgres.22222222"]
    end

    test "the self-monitor fallback: region and first sight; an existing ket@host takes the Railway fields",
         c do
      {:ok, _} = poll(c, c.now, nodes: [])
      assert monitor(c, "rw.ket.0f1e2d3c")

      # no replica id: the US replica first seen closest to the node's start
      node = %{
        replica_id: nil,
        region: @us,
        deployment_id: "dep-1",
        hostname: "Ket-Host-B",
        started_ms: c.now
      }

      {:ok, _} = poll(c, c.now + 60_000, nodes: [node])
      b = monitor(c, "ket@ket-host-b")
      assert b.self and b.platform_ref["replica_id"] == @r2
      refute monitor(c, "rw.ket.11111111")

      # KRM already runs on node a: its self-monitor adopts the replica, the rw monitor goes
      target = Monitors.target(c.env.id)
      {:ok, own} = Ket.Krm.create_monitor(target, %{name: "ket@ket-host-a", self: true}, "test")
      {:ok, _} = poll(c, c.now + 120_000)
      a = Repo.get!(Monitor, own.id)

      assert a.platform == "railway" and a.platform_ref["replica_id"] == @r1 and
               a.group_key == "railway:" <> @service

      refute monitor(c, "rw.ket.0f1e2d3c")
    end
  end

  describe "per-replica nodes (27 §15, #572)" do
    test "an adopted replica keeps the node's Erlang name and roles", c do
      node = Map.merge(node_a(c.now), %{node: :"ket@10.250.0.4", roles: ["edge", "api"]})
      {:ok, _} = poll(c, c.now, nodes: [node])

      ref = monitor(c, "ket@ket-host-a").platform_ref
      assert ref["node"] == "ket@10.250.0.4" and ref["roles"] == ["edge", "api"]
    end

    test "krm_self adopts the poller's replica monitor by RAILWAY_REPLICA_ID", c do
      {:ok, _} = poll(c, c.now, nodes: [])
      rw = monitor(c, "rw.ket.0f1e2d3c")

      assert {:ok, m} = KrmSelf.ensure_monitor(c.env, "ket@ket-host-z", @r1)
      assert m.id == rw.id and m.name == "ket@ket-host-z" and m.self and m.enabled
      assert m.platform == "railway" and m.platform_ref["replica_id"] == @r1
      refute monitor(c, "rw.ket.0f1e2d3c")

      # another replica id, none of the poller's: a new self-monitor
      assert {:ok, other} = KrmSelf.ensure_monitor(c.env, "ket@ket-host-y", "nope")
      assert other.platform == nil and other.self
    end

    test "railway_replicas.list merges Railway's instances: nodes get their monitor, unanswered replicas list",
         c do
      {:ok, _} = poll(c, c.now, nodes: [])
      replicas = Monitors.own_replicas(c.org)
      assert Enum.sort(Enum.map(replicas, & &1.replica_id)) == Enum.sort([@r1, @r2])
      assert Enum.all?(replicas, &(&1.live and &1.status == "RUNNING"))
      assert Monitors.own_replicas("org_01h455vb4pex5vsknk084sn02q") == []

      info = %{
        replica_id: @r1,
        region: @eu,
        deployment_id: "dep-1",
        roles: ["edge"],
        hostname: "ket-host-a",
        started_ms: c.now
      }

      rows = ReplicasList.rows(%{node() => info}, nil, c.now + 30_000, replicas)
      [me, other] = rows

      assert %{
               state: "clustered",
               replica_id: @r1,
               railway_status: "RUNNING",
               hostname: "ket-host-a"
             } =
               me

      assert me.monitor_name == "rw.ket.0f1e2d3c"

      assert %{node: nil, replica_id: @r2, state: "joining", via: ["railway"], region: @us} =
               other

      later = ReplicasList.rows(%{node() => info}, nil, c.now + 120_000, replicas)
      assert List.last(later).state == "not_clustered"

      assert {:ok, out} = Ops.run("railway_replicas.list", c.owner, %{"org_id" => c.org})
      assert Enum.any?(out.items, &(&1.replica_id == @r2 and &1.node == nil))

      assert {:ok, %{items: [_], next: next}} =
               Ops.run("railway_replicas.list", c.owner, %{"org_id" => c.org, "limit" => 1})

      assert {:ok, %{items: [_ | _]}} =
               Ops.run("railway_replicas.list", c.owner, %{
                 "org_id" => c.org,
                 "after" => next
               })
    end

    test "krm_monitors.list hides retired replicas on request, unless the state filter asks", c do
      {:ok, _} = poll(c, c.now, nodes: [])
      {:ok, _} = Ket.Krm.set_state(monitor(c, "rw.ket.11111111"), "retired", "test")

      names = fn input ->
        {:ok, out} =
          Ops.run(
            "krm_monitors.list",
            c.owner,
            Map.merge(%{"org_id" => c.org, "env_id" => c.env.id}, input)
          )

        Enum.map(out.monitors, & &1.name)
      end

      assert "rw.ket.11111111" in names.(%{})
      refute "rw.ket.11111111" in names.(%{"hide_retired" => true})
      assert names.(%{"hide_retired" => true, "state" => "retired"}) == ["rw.ket.11111111"]
    end

    test "cluster_nodes: every node of the node info group that runs on Railway" do
      infos = %{
        :"ket@10.0.0.2" => %{
          replica_id: "b",
          region: @us,
          deployment_id: "d",
          roles: [],
          hostname: "h2",
          started_ms: 2
        },
        :"ket@10.0.0.1" => %{
          replica_id: "a",
          region: @eu,
          deployment_id: "d",
          roles: ["api"],
          hostname: "h1",
          started_ms: 1
        },
        :ket@laptop => %{
          replica_id: nil,
          region: nil,
          deployment_id: nil,
          roles: [],
          hostname: "l",
          started_ms: 0
        }
      }

      assert [%{node: :"ket@10.0.0.1", replica_id: "a", hostname: "h1"}, %{node: :"ket@10.0.0.2"}] =
               Monitors.from_infos(infos)

      # this test node publishes info without Railway facts (no RAILWAY_* in its OS env): no adoption candidates
      assert Monitors.cluster_nodes() == []
    end
  end

  # --- poller -------------------------------------------------------------------------------------------------------

  describe "poller (27 §7)" do
    test "per-replica series under the replica monitors, sums under the service, through the krm WAL kind",
         c do
      {:ok, %{ran: ran}} = poll(c, c.now)
      assert ran == ["instances", "ket_metrics", "service_metrics", "volumes", "http", "usage"]
      s = samples()

      self = monitor(c, "ket@ket-host-a")
      svc = monitor(c, "rw.ket")
      cpu = of(s, self, "container.cpu.usage")
      assert cpu != [] and Enum.all?(cpu, &(&1.value == 0.25))
      assert hd(cpu).labels["railway.replica_id"] == @r1
      assert hd(cpu).labels["railway.environment"] == "production"
      assert Enum.all?(of(s, svc, "container.cpu.usage"), &(&1.value == 0.5))
      assert Enum.all?(of(s, svc, "container.filesystem.usage"), &(&1.value == 2.0e9))
      assert Enum.all?(of(s, self, "container.memory.usage"), &(&1.value == 5.0e8))
      assert of(s, self, "railway.cpu_usage_2") == []

      # network: a counter accumulated from per-sample increments
      net = of(s, svc, "container.network.io") |> Enum.sort_by(& &1.ts) |> Enum.map(& &1.value)
      assert net == Enum.map(1..length(net), &(&1 * 2.0e6))
      assert hd(of(s, svc, "container.network.io")).kind == "counter"

      # the first window is the last 10 minutes at 30 s samples
      [v | _] = calls(c, "KetMetrics")
      {:ok, from, _} = DateTime.from_iso8601(v["startDate"])
      assert DateTime.to_unix(from, :millisecond) == c.now - 10 * 60_000

      assert v["sampleRateSeconds"] == 30 and
               v["groupBy"] == ~w(DEPLOYMENT_INSTANCE_ID REGION DEPLOYMENT_ID)

      # the volume of Postgres and the HTTP metrics of the service with a public domain
      pg = monitor(c, "rw.postgres")
      assert [%{value: 5.0e9}] = of(s, pg, "railway.volume.size")
      assert Enum.all?(of(s, pg, "railway.volume.utilization"), &(&1.value == 0.25))
      assert of(s, svc, "railway.http.duration") != []
      assert [_ | _] = calls(c, "KetHttpMetrics")
      assert Enum.all?(calls(c, "KetHttpMetrics"), &(&1["serviceId"] == @service))
    end

    test "the next window overlaps 5 minutes: gauges are re-sent, counters are not re-added", c do
      {:ok, _} = poll(c, c.now)
      first = samples()
      svc = monitor(c, "rw.ket")
      last_net = of(first, svc, "container.network.io") |> Enum.max_by(& &1.ts)

      {:ok, _} = poll(c, c.now + 60_000)
      second = samples()
      v = calls(c, "KetMetrics") |> Enum.filter(&(&1["serviceId"] == @service)) |> List.last()
      {:ok, from, _} = DateTime.from_iso8601(v["startDate"])
      assert DateTime.to_unix(from, :millisecond) == c.now - 5 * 60_000

      overlap = for x <- of(second, svc, "container.cpu.usage"), x.ts <= last_net.ts, do: x
      assert overlap != []

      net = of(second, svc, "container.network.io") |> Enum.sort_by(& &1.ts)
      assert Enum.all?(net, &(&1.ts > last_net.ts))
      assert hd(net).value == last_net.value + 2.0e6
    end

    test "without replica tags the service falls back to DEPLOYMENT_ID grouping and sums only",
         c do
      set(c, &%{&1 | replica_tags: false})
      {:ok, _} = poll(c, c.now)
      s = samples()

      groups = for v <- calls(c, "KetMetrics"), v["serviceId"] == @service, do: v["groupBy"]
      assert groups == [~w(DEPLOYMENT_INSTANCE_ID REGION DEPLOYMENT_ID), ~w(DEPLOYMENT_ID REGION)]
      assert cursor(c)["per_replica"][@service]["ok"] == false
      assert Enum.all?(of(s, monitor(c, "rw.ket"), "container.cpu.usage"), &(&1.value == 0.5))
      assert of(s, monitor(c, "ket@ket-host-a"), "container.cpu.usage") == []

      # the next run asks per deployment right away
      {:ok, _} = poll(c, c.now + 60_000)

      assert List.last(
               for v <- calls(c, "KetMetrics"), v["serviceId"] == @service, do: v["groupBy"]
             ) == ~w(DEPLOYMENT_ID REGION)
    end

    test "other services: one environment-wide query, per service when refused or untagged", c do
      {:ok, _} = poll(c, c.now)
      env_wide = for v <- calls(c, "KetMetrics"), v["serviceId"] == nil, do: v
      assert [%{"groupBy" => ["SERVICE_ID" | _]}] = env_wide
      assert of(samples(), monitor(c, "rw.postgres.22222222"), "container.cpu.usage") != []

      for mode <- [:error, :untagged] do
        set(c, &%{&1 | env_wide: mode})
        before = length(calls(c, "KetMetrics"))
        {:ok, %{errors: errors}} = poll(c, c.now + 60_000)
        refute Map.has_key?(errors, "service_metrics")
        new = calls(c, "KetMetrics") |> Enum.drop(before)
        assert Enum.any?(new, &(&1["serviceId"] == "svc-pg")), "#{mode}: no per-service query"
        assert of(samples(), monitor(c, "rw.postgres"), "container.cpu.usage") != []
      end
    end

    test "a 429 stops the run before anything is written", c do
      FakeRailway.throttle(c.fake, 1, 30)
      assert {:ok, %{stopped: true, errors: %{"instances" => _}}} = poll(c, c.now)
      assert monitors(c) == []
    end

    test "backfill: 6-hour chunks at 300 s through the cursor, 4 per run, then done", c do
      {:ok, i} = Poller.backfill(c.i, [@service], 2, c.now)
      assert i.cursor["backfill"][@service]["next"] == c.now - 2 * 86_400_000

      {:ok, _} = poll(c, c.now)
      chunks = for v <- calls(c, "KetMetrics"), v["sampleRateSeconds"] == 300, do: v
      assert length(chunks) == 4
      assert cursor(c)["backfill"][@service]["next"] == c.now - 2 * 86_400_000 + 4 * 6 * 3_600_000

      backfilled = for x <- samples(), x.ts < c.now - 86_400_000, do: x
      assert backfilled != []

      {:ok, _} = poll(c, c.now + 60_000)
      assert cursor(c)["backfill"] == %{}
      assert length(for v <- calls(c, "KetMetrics"), v["sampleRateSeconds"] == 300, do: v) == 8
    end
  end

  describe "review fixes (#564)" do
    test "a backfill requested or cancelled while a poll runs survives the poll's save" do
      start = %{
        "backfill" => %{"a" => %{"next" => 1, "to" => 9}, "c" => %{"next" => 1, "to" => 9}}
      }

      stored = %{
        "backfill" => %{"a" => %{"next" => 1, "to" => 9}, "b" => %{"next" => 0, "to" => 5}}
      }

      ours = %{
        "w" => 1,
        "backfill" => %{"a" => %{"next" => 4, "to" => 9}, "c" => %{"next" => 2, "to" => 9}}
      }

      assert Poller.merge_backfill(stored, start, ours) == %{
               "w" => 1,
               "backfill" => %{"a" => %{"next" => 4, "to" => 9}, "b" => %{"next" => 0, "to" => 5}}
             }
    end

    test "backfill/4 on a stale install keeps the poll's cursor", c do
      {:ok, _} = poll(c, c.now)
      watermarks = Map.delete(cursor(c), "backfill")
      {:ok, _} = Poller.backfill(c.i, [@service], 1, c.now)
      assert Map.delete(cursor(c), "backfill") == watermarks
      assert cursor(c)["backfill"][@service]["days"] == 1
    end

    test "a disabled monitor keeps its state and gets no data", c do
      {:ok, _} = poll(c, c.now)
      _ = samples()
      {:ok, _} = Ket.Krm.set_enabled(monitor(c, "rw.postgres.22222222"), false)
      {:ok, _} = Ket.Krm.set_enabled(monitor(c, "rw.postgres"), false)

      {:ok, _} = poll(c, c.now + 60_000)
      pg = monitor(c, "rw.postgres.22222222")
      svc = monitor(c, "rw.postgres")
      assert pg.state == "disabled" and svc.state == "disabled"
      got = samples()
      assert got != [] and Enum.all?(got, &(&1.monitor_id not in [mid(pg), mid(svc)]))
    end

    test "moving a service to another env retires its monitors in the old env", c do
      {:ok, _} = poll(c, c.now)

      {:ok, env2} =
        Tenancy.create_environment(%{
          project_id: c.env.project_id,
          slug: "stg",
          name: "S",
          kind: :development
        })

      org = %{"org_id" => c.org, "id" => c.i.id}

      assert {:ok, _} =
               Ops.run(
                 "railway_services.update",
                 c.owner,
                 Map.merge(org, %{"service_id" => "svc-pg", "env_id" => env2.id})
               )

      assert Enum.all?(Monitors.group(c.env.id, "svc-pg"), &(&1.state == "retired"))
    end
  end

  # --- budget -------------------------------------------------------------------------------------------------------

  describe "budget (27 §7.3)" do
    test "the default schedule of five services in one environment fits a Hobby token's share; Free stretches",
         c do
      config = %{
        c.i.config
        | "services" => [@service, "svc-pg", "svc-ch", "svc-app", "svc-redis"]
      }

      i = %{c.i | config: config}
      {:ok, inst} = Integrations.resolved(i, nil)
      ctx = Poller.context(i, inst, c.now, nodes: [])
      cursor = %{"volumes" => %{"vol-pg" => "pg-data"}}

      {streams, throttled} = Poller.plan(ctx, cursor, 1000)
      refute throttled
      hourly = Enum.reduce(streams, 0, &(&2 + &1.calls * 3600 / (&1.every_s * &1.stretch)))
      assert hourly <= 500, "#{hourly} calls per hour"
      assert Enum.all?(streams, &(&1.stretch == 1))

      {free, throttled} = Poller.plan(ctx, cursor, 100)
      assert throttled
      stretch = Map.new(free, &{&1.name, &1.stretch})
      assert stretch["http"] == 16 and stretch["volumes"] == 16
      assert stretch["instances"] < stretch["service_metrics"]
    end
  end

  # --- ops ----------------------------------------------------------------------------------------------------------

  describe "ops" do
    test "railway_services.list, track, update and untrack; Ket's own service stays", c do
      org = %{"org_id" => c.org, "id" => c.i.id}

      assert {:ok, %{reachable: true, services: services}} =
               Ops.run("railway_services.list", c.owner, org)

      by = Map.new(services, &{&1.service_id, &1})
      assert by[@service].own and by[@service].tracked and by[@service].env_id == c.env.id
      assert by["svc-pg"].tracked and not by["svc-pg"].own

      assert {:ok, out} =
               Ops.run(
                 "railway_services.track",
                 c.owner,
                 Map.merge(org, %{
                   "service_id" => "svc-redis",
                   "sample_s" => 60,
                   "backfill_days" => 3
                 })
               )

      assert out.tracked and out.sample_s == 60
      assert cursor(c)["backfill"]["svc-redis"]["days"] == 3

      assert {:ok, out} =
               Ops.run(
                 "railway_services.update",
                 c.owner,
                 Map.merge(org, %{
                   "service_id" => "svc-redis",
                   "http_metrics" => false,
                   "measurements" => ["CPU_USAGE"]
                 })
               )

      assert out.sample_s == 60 and out.http_metrics == false and
               out.measurements == ["CPU_USAGE"]

      # an unknown env_id fails the Op's scope lookup first
      assert {:error, %Ket.Error{code: :not_found}} =
               Ops.run(
                 "railway_services.update",
                 c.owner,
                 Map.merge(org, %{
                   "service_id" => "svc-redis",
                   "env_id" => "env_01h455vb4pex5vsknk084sn02q"
                 })
               )

      {:ok, _} = poll(c, c.now)

      assert {:ok, %{tracked: false}} =
               Ops.run("railway_services.untrack", c.owner, Map.put(org, "service_id", "svc-pg"))

      assert Enum.all?(Monitors.group(c.env.id, "svc-pg"), &(&1.state == "retired"))
      refute "svc-pg" in Repo.get!(Ket.Integrations.Integration, c.i.id).config["services"]

      assert {:error, %Ket.Error{code: :conflict, details: %{reason: "own_service"}}} =
               Ops.run("railway_services.untrack", c.owner, Map.put(org, "service_id", @service))

      assert {:error, %Ket.Error{code: :not_found}} =
               Ops.run("railway_services.update", c.owner, Map.put(org, "service_id", "svc-pg"))
    end

    test "railway_metrics.backfill and railway_metrics.streams", c do
      org = %{"org_id" => c.org, "id" => c.i.id}

      assert {:ok, out} =
               Ops.run("railway_metrics.backfill", c.owner, Map.merge(org, %{"days" => 30}))

      assert out.services == [@service, "svc-pg"] and out.days == 30

      assert {:error, %Ket.Error{code: :not_found}} =
               Ops.run("railway_metrics.backfill", c.owner, Map.put(org, "service_id", "nope"))

      {:ok, _} = poll(c, c.now)
      assert {:ok, view} = Ops.run("railway_metrics.streams", c.owner, org)
      refute view.throttled

      assert Enum.map(view.streams, & &1.name) ==
               ~w(instances ket_metrics service_metrics volumes http usage)

      assert Enum.all?(view.streams, &(&1.last_run_at != nil and &1.error == nil))
      ket = Enum.find(view.services, &(&1.service_id == @service))
      assert ket.per_replica and ket.replicas == 2 and ket.watermark
      assert ket.backfill.days == 30 and ket.backfill.progress > 0
    end
  end
end
