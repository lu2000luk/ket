defmodule Ket.Railway.AlertsScriptsTest do
  # #565 (27 §8.3, §18) against Ket.Test.FakeRailway: the poller's instances stream fires railway.deployChanged and
  # railway.replicasChanged into an installed Elixir hook module; the alert metrics railway.deploy, railway.cluster
  # and railway.budget fire and resolve on the monitors and cursor it keeps (railway.cost: the KRM alert test, it
  # reads analytics); the Railway rules are seeded disabled; utils.railway answers with `railway: "read"`, refuses
  # without it, and scale.apply needs `railway: "admin"`, which capabilities("all") never grants; the Railway
  # catalog entries carry the Prometheus names of the PromQL API. Node-global app env and hook registry: not async.
  use Ket.RepoCase, async: false

  alias Ket.{AlertRules, Railway, Tenancy}
  alias Ket.AlertRules.{Incident, Metrics, Rule}
  alias Ket.Audit.Entry
  alias Ket.Integrations.Integration
  alias Ket.Krm.{IngestState, Monitor}
  alias Ket.Krm.Metrics, as: KrmMetrics
  alias Ket.Obs.PromQL.Compile
  alias Ket.Obs.PromQL.Krm, as: PromKrm
  alias Ket.Railway.{Budget, Env, Monitors, Poller, Scale}
  alias Ket.Scripts.Bridge.Dispatch, as: Bridge
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Capabilities, Dispatch, ElixirHooks}
  alias Ket.Test.FakeRailway

  @env_fixture Path.expand("../../fixtures/railway/env/new.json", __DIR__)
  @project "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10"
  @environment "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71"
  @service "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6"
  @r1 "0f1e2d3c-4b5a-4968-8776-655443322110"
  @r2 "11111111-aaaa-4bbb-8ccc-dddddddddddd"
  @eu "europe-west4-drams3a"
  @us "us-west2"
  @t0 ~U[2026-12-10 10:00:00Z]

  @hooks """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks,
      do: [
        {"railway.deployChanged", []},
        {"railway.replicasChanged.background", []},
        {"railway.scaleApplied", []}
      ]

    @impl true
    def handle(id, ctx, _api) do
      send(:ket_railway_hooks_test, {id, ctx})
      {:ok, nil, []}
    end
  end
  """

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
    Process.register(self(), :ket_railway_hooks_test)
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    token = "rw-565-" <> suffix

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

    check = %{kind: "project", project_id: @project, environment_id: @environment, workspaces: []}

    {:ok, i, _} =
      Railway.connect(%{org_id: org.id}, %{token: token, env_id: env.id}, check, "test")

    {:ok, i} = Poller.cancel_backfill(i, i.config["services"])
    on_exit(fn -> Budget.reset(Budget.key(token)) end)

    {:ok, v} =
      ElixirHooks.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "railway-hooks", files: %{"hooks.ex" => @hooks}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(prj.id, v.id)

    {:ok, hooks} =
      ElixirHooks.handlers(v.id, %{deployment_id: "dpl_railwayhooks"}, script: "railway-hooks")

    :ok =
      Dispatch.install(env.id, %{version: 1, project_id: prj.id, org_id: org.id, hooks: hooks})

    state =
      start_supervised!(
        {Agent,
         fn ->
           %{
             deployment: "dep-1",
             status: "SUCCESS",
             instances: [
               %{"id" => @r1, "region" => @eu, "status" => "RUNNING"},
               %{"id" => @r2, "region" => @us, "status" => "RUNNING"}
             ]
           }
         end}
      )

    respond(fake, state)

    %{
      fake: fake,
      state: state,
      i: i,
      org: org.id,
      project: prj.id,
      env: env.id,
      now: System.system_time(:millisecond)
    }
  end

  defp respond(fake, state) do
    FakeRailway.respond(fake, "KetInstances", fn _vars, _ ->
      w = Agent.get(state, & &1)

      node = %{
        "serviceId" => @service,
        "serviceName" => "ket",
        "region" => @eu,
        "numReplicas" => length(w.instances),
        "domains" => %{"serviceDomains" => [], "customDomains" => []},
        "latestDeployment" => %{
          "id" => w.deployment,
          "status" => w.status,
          "createdAt" => "2026-12-10T09:00:00Z",
          "meta" => %{"commitHash" => "3f2a1c9", "commitAuthor" => "ada", "branch" => "main"},
          "instances" => w.instances
        }
      }

      %{
        "environment" => %{
          "id" => @environment,
          "name" => "production",
          "serviceInstances" => %{"edges" => [%{"node" => node}]}
        }
      }
    end)

    FakeRailway.respond(fake, "KetMetrics", fn _, _ -> %{"metrics" => []} end)

    FakeRailway.respond(fake, "KetVolumes", fn _, _ ->
      %{"environment" => %{"volumeInstances" => %{"edges" => []}}}
    end)
  end

  defp poll(c, dt \\ 0),
    do:
      {:ok, _} = Poller.poll(c.i.id, c.now + dt, force: true, nodes: [], sink: fn _, _ -> :ok end)

  defp rule!(_c, scope, attrs) do
    {:ok, r} =
      AlertRules.create_rule(
        scope,
        Map.merge(%{"name" => "r", "op" => ">", "threshold" => 0, "resolve_after" => 1}, attrs),
        "test"
      )

    r
  end

  defp env_scope(c), do: %{org_id: c.org, project_id: c.project, env_id: c.env}
  defp eval(rule, at \\ @t0), do: AlertRules.evaluate_rule(Repo.get!(Rule, rule.id), at)

  defp open(rule),
    do:
      Repo.all(
        from i in Incident,
          where: i.rule_id == ^rule.id and i.state in [:pending, :firing],
          order_by: i.dedup_key
      )

  defp replica(c, rid) do
    name = Monitors.replica_name(%{id: @service, name: "ket"}, rid)
    Repo.one!(from m in Monitor, where: m.env_id == ^c.env and m.name == ^name)
  end

  test "deploys and replicas fire their hooks; railway.deploy fires on a failed deploy and resolves",
       c do
    poll(c)

    # first sight: both replicas appear, the deployment is only recorded
    for _ <- 1..2 do
      assert_receive {"railway.replicasChanged.background",
                      %{"change" => "appeared", "replica" => %{"status" => "RUNNING"}} = ctx},
                     5_000

      assert %{"service" => %{"name" => "ket", "own" => true}, "previous" => nil} = ctx
    end

    refute_receive {"railway.deployChanged", _}, 200

    rule = rule!(c, env_scope(c), %{"metric" => "railway.deploy", "group_by" => ["service"]})
    :ok = eval(rule)
    assert open(rule) == []

    Agent.update(c.state, fn w ->
      %{
        w
        | deployment: "dep-2",
          status: "FAILED",
          instances: [
            %{"id" => @r1, "region" => @eu, "status" => "CRASHED"},
            Enum.at(w.instances, 1)
          ]
      }
    end)

    poll(c, 60_000)

    assert_receive {"railway.deployChanged", deploy}, 5_000

    assert %{
             "deploymentId" => "dep-2",
             "status" => "FAILED",
             "previous" => "SUCCESS",
             "previousDeploymentId" => "dep-1",
             "commit" => "3f2a1c9",
             "author" => "ada",
             "branch" => "main",
             "service" => %{"id" => @service, "own" => true}
           } = deploy

    assert_receive {"railway.replicasChanged.background",
                    %{"change" => "status", "previous" => "RUNNING", "replica" => r}},
                   5_000

    assert %{"id" => @r1, "status" => "CRASHED", "clustered" => false} = r

    :ok = eval(rule)
    assert [%{labels: %{"service" => "ket"}, value: 1.0, state: :firing}] = open(rule)

    Agent.update(c.state, &%{&1 | deployment: "dep-3", status: "SUCCESS"})
    poll(c, 120_000)

    assert_receive {"railway.deployChanged", %{"status" => "SUCCESS", "previous" => "FAILED"}},
                   5_000

    :ok = eval(rule, DateTime.add(@t0, 60))
    assert open(rule) == []
  end

  test "railway.cluster counts running replicas of Ket's service outside the cluster", c do
    poll(c)

    rule =
      rule!(c, env_scope(c), %{
        "metric" => "railway.cluster",
        "group_by" => ["replica"]
      })

    :ok = eval(rule)
    assert [%{labels: %{"replica" => @r1}}, %{labels: %{"replica" => @r2}}] = open(rule)

    # the cluster strategy (#569) marks its members; a Ket node's adoption (`self`) counts too
    m1 = replica(c, @r1)

    {:ok, _} =
      m1
      |> Ecto.Changeset.change(platform_ref: Map.put(m1.platform_ref, "clustered", true))
      |> Repo.update()

    {:ok, _} = c |> replica(@r2) |> Ecto.Changeset.change(self: true) |> Repo.update()

    :ok = eval(rule, DateTime.add(@t0, 60))
    assert open(rule) == []
  end

  test "railway.budget fires while the token's budget throttles the streams", c do
    rule = rule!(c, %{org_id: c.org}, %{"metric" => "railway.budget", "group_by" => ["name"]})

    set = fn throttled ->
      i = Repo.get!(Integration, c.i.id)

      i
      |> Ecto.Changeset.change(cursor: Map.put(i.cursor || %{}, "throttled", throttled))
      |> Repo.update!()
    end

    set.(true)
    :ok = eval(rule)
    assert [%{labels: %{"name" => name}, value: 1.0}] = open(rule)
    assert name == c.i.name

    set.(false)
    :ok = eval(rule, DateTime.add(@t0, 60))
    assert open(rule) == []
  end

  test "the Railway rules are seeded disabled and their metrics are in the catalog", c do
    :ok = AlertRules.seed(c.org)

    rules = Repo.all(from r in Rule, where: r.org_id == ^c.org and like(r.name, "Railway %"))
    assert length(rules) == 5
    refute Enum.any?(rules, & &1.enabled)

    assert ~w(railway.budget railway.cluster railway.cost railway.deploy) --
             Enum.map(Metrics.catalog(), & &1.key) == []
  end

  describe "utils.railway" do
    defp call(c, caps),
      do: %{
        inv: "inv_rw565_" <> Base.encode16(:crypto.strong_rand_bytes(3)),
        variant: :sync,
        capabilities: caps,
        org_id: c.org,
        project_id: c.project,
        env_id: c.env,
        scv_id: "scv_test",
        trace: nil
      }

    test "read answers status and replicas; it is refused without the capability", c do
      poll(c)
      read = call(c, Capabilities.grants(%{"railway" => "read"}))

      assert {:ok, %{"detected" => true, "connected" => true, "service" => "ket"}} =
               Bridge.run(read, "railway.status", %{})

      assert {:ok, [_, _] = replicas} =
               Bridge.run(read, "railway.replicas", %{"service" => "ket"})

      assert %{"service" => "ket", "clustered" => false, "status" => "RUNNING"} = hd(replicas)
      assert {:ok, []} = Bridge.run(read, "railway.replicas", %{"service" => "postgres"})

      none = call(c, Capabilities.grants(%{"metrics" => "read"}))

      assert {:error, :forbidden_capability, _, _} = Bridge.run(none, "railway.status", %{})
      assert {:error, :forbidden_capability, _, _} = Bridge.run(read, "railway_scale.apply", %{})

      # the #571 handlers: read may preview, only admin may apply; a missing layout is refused before Railway
      assert {:error, :invalid_input, _, _} = Bridge.run(read, "railway_scale.preview", %{})

      assert {:error, :invalid_input, _, _} =
               Bridge.run(read, "railway_scale.preview", %{"service" => 42})

      admin = call(c, Capabilities.grants(%{"railway" => "admin"}))
      assert {:error, :invalid_input, _, _} = Bridge.run(admin, "railway_scale.apply", %{})
      assert {:ok, _} = Bridge.run(admin, "railway.status", %{})
    end

    test "scale.apply stores the change audited as the script; railway.scaleApplied fires manual and autoscale",
         c do
      start_supervised!(
        {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
      )

      admin = call(c, Capabilities.grants(%{"railway" => "admin"}))
      scale_in = Path.expand("../../fixtures/railway/scale/scale_in_in_place.json", __DIR__)
      old_dep = "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d"

      nodes = %{
        :"ket@10.0.0.1" => %{replica_id: @r1, region: @eu, deployment_id: old_dep, roles: ["api"]}
      }

      drive = fn id ->
        FakeRailway.put_answers(
          c.fake,
          "KetScaleWatch",
          scale_in |> File.read!() |> Jason.decode!()
        )

        t = System.system_time(:millisecond)
        assert Scale.step(id, now: t) == {:again, 10}
        assert Scale.step(id, now: t + 10_000, nodes: nodes) == {:again, 10}
        assert Scale.step(id, now: t + 80_000, nodes: nodes) == :done
      end

      assert {:ok, %{"id" => id, "state" => "pending", "after" => %{@eu => 1}}} =
               Bridge.run(admin, "railway_scale.apply", %{
                 "layout" => %{@eu => 1},
                 "reason" => "quiet"
               })

      assert [%Entry{actor_kind: "script", actor_id: "scv_test", resource_id: ^id}] =
               Repo.all(from e in Entry, where: e.op == "railway_scale.apply")

      drive.(id)
      assert_receive {"railway.scaleApplied", %{"source" => "manual", "change" => manual}}, 5_000
      assert manual["id"] == id and manual["state"] == "done" and manual["after"] == %{@eu => 1}

      {:ok, t} = Railway.own_service()
      {:ok, auto} = Scale.apply_layout(t, %{@eu => 1}, %{actor: "railway_autoscale:r1"})
      drive.(auto.id)

      assert_receive {"railway.scaleApplied",
                      %{"source" => "autoscale", "change" => %{"id" => auto_id}}},
                     5_000

      assert auto_id == auto.id

      # a layout with warnings is refused on the script path (no accept_warnings there)
      FakeRailway.put_answers(c.fake, "KetScaleState", [
        Path.expand("../../fixtures/railway/KetScaleState.json", __DIR__)
        |> File.read!()
        |> String.replace("{{service_id}}", @service)
        |> String.replace("{{project_id}}", @project)
        |> String.replace("{{environment_id}}", @environment)
        |> Jason.decode!()
        |> put_in(["serviceInstance", "sleepApplication"], true)
      ])

      assert {:error, :conflict, _, _} =
               Bridge.run(admin, "railway_scale.apply", %{"layout" => %{@eu => 1}})
    end

    test "capabilities(\"all\") gives railway read, never admin" do
      all = Capabilities.grants(%{"all" => true})
      assert "railway:read" in all
      refute "railway:admin" in all

      assert Capabilities.escalation(%{"railway" => "read"}, %{"railway" => "admin"}) == [
               "railway: admin"
             ]

      assert {:error, _} = Capabilities.validate(%{"railway" => "write"})
    end
  end

  test "the platform catalog entries (Railway, Cloudflare) carry the PromQL API's Prometheus names" do
    platform =
      Path.expand("../../../priv/krm/platform_catalog.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    rows =
      for m <- platform["metrics"],
          do: [
            m["name"],
            if(m["kind"] == "counter", do: "sum", else: "gauge"),
            m["unit"],
            if(m["kind"] == "counter", do: 1, else: 0)
          ]

    for {m, f} <- Enum.zip(platform["metrics"], Compile.families(rows)),
        do: assert(f.prom == m["prometheus"], m["name"])

    catalog = KrmMetrics.catalog()
    assert Enum.any?(catalog["collectors"], &(&1["name"] == "railway"))
    assert Enum.any?(catalog["collectors"], &(&1["name"] == "cloudflare"))

    assert Enum.count(catalog["metrics"], &(&1["collector"] in ~w(railway cloudflare))) ==
             length(rows)

    assert PromKrm.help("railway.memory.utilization") =~ "limit"
  end
end
