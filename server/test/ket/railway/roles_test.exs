defmodule Ket.Railway.RolesTest do
  # Region roles (#570, 27 §13): role placement at boot from railway.region_roles, the railway_roles Ops, the
  # far-region warnings, the edge preset and "restart replicas now" through Ket.Test.FakeRailway. Node-global app
  # env: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Railway, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Cluster.NodeInfo
  alias Ket.Railway.{Env, Roles}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeRailway

  @env_fixture Path.expand("../../fixtures/railway/env/new.json", __DIR__)
  @all [:edge, :api, :query, :ai, :scripts, :jobs, :state]
  @pg [app_db_url: "postgres://k@db/ket", analytics_db: :clickhouse]

  setup do
    saved = Application.get_env(:ket, Ket.Railway)
    fake = FakeRailway.start()
    env = @env_fixture |> File.read!() |> Jason.decode!()
    rw = Env.read(env)

    Application.put_env(:ket, Ket.Railway,
      env: rw,
      adaptations: [],
      api_url: fake.url,
      allow_hosts: ["127.0.0.1"]
    )

    on_exit(fn ->
      FakeRailway.stop(fake)
      Application.put_env(:ket, Ket.Railway, saved || [])
    end)

    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    token = "rw-project-" <> suffix

    FakeRailway.put_token(fake, token, %{
      kind: :project,
      project_id: rw.project_id,
      environment_id: rw.environment_id,
      service_id: rw.service_id,
      workspace_id: "ws-acme",
      deny: ["KetProbeUsage"]
    })

    {:ok, org} = Tenancy.create_org(%{slug: "acme-" <> suffix, name: "Acme"})
    m = Repo.insert!(%Member{email: "o-#{suffix}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    %{
      fake: fake,
      env: env,
      token: token,
      org: org.id,
      owner: %Actor{kind: :member, id: m.id, org_id: org.id}
    }
  end

  describe "boot" do
    test "a node in a mapped region starts exactly the mapped roles", c do
      Railway.put_setting("railway.region_roles", %{"europe-west4-drams3a" => "edge,api"})
      assert Roles.boot_region(@pg, c.env) == "europe-west4-drams3a"

      boot = Roles.at_boot(Keyword.put(@pg, :roles, @all), "europe-west4-drams3a")
      assert boot[:roles] == [:edge, :api, :state]
      assert boot[:roles_source] == "region"

      assert for(%{id: id} <- Ket.Roles.child_specs(boot[:roles]), do: id) ==
               [{:role, :state}, {:role, :edge}, {:role, :api}]

      assert %{
               region: "europe-west4-drams3a",
               roles: ["edge", "api", "state"],
               roles_source: "region"
             } =
               NodeInfo.local(boot, c.env)
    end

    test "an unmapped region runs all", c do
      Railway.put_setting("railway.region_roles", %{"us-west2" => "edge"})
      boot = Roles.at_boot(@pg, Roles.boot_region(@pg, c.env))
      assert Enum.sort(boot[:roles]) == Enum.sort(@all)
      assert boot[:roles_source] == "default"
    end

    test "KET_ROLES, KET_RAILWAY=off, no region, no app DB and single-node backends keep the env roles",
         c do
      assert Roles.boot_region(@pg, Map.put(c.env, "KET_ROLES", "api")) == nil
      assert Roles.boot_region(@pg, Map.put(c.env, "KET_RAILWAY", "off")) == nil
      assert Roles.boot_region(@pg, Map.delete(c.env, "RAILWAY_REPLICA_REGION")) == nil
      assert Roles.boot_region([analytics_db: :clickhouse], c.env) == nil
      assert Roles.boot_region([app_db_url: "file:/data/ket.db"], c.env) == nil
      assert Roles.boot_region(Keyword.put(@pg, :analytics_db, :duckdb), c.env) == nil

      assert NodeInfo.local([roles: [:api]], Map.put(c.env, "KET_ROLES", "api")).roles_source ==
               "env"
    end
  end

  describe "ops" do
    test "update merges the mapping, canonicalizes roles, warns about far regions and is audited",
         c do
      assert {:ok, out} =
               Ops.run("railway_roles.update", c.owner, %{
                 "org_id" => c.org,
                 "primary_region" => "europe-west4-drams3a",
                 "region_roles" => %{"us-west2" => "jobs, api", "asia-southeast1-eqsg3a" => "all"}
               })

      assert out.region_roles == %{"us-west2" => "api,jobs", "asia-southeast1-eqsg3a" => "all"}

      assert out.primary_region == "europe-west4-drams3a" and
               out.primary_region_source == "setting"

      assert out.restart == nil

      assert [
               %{region: "asia-southeast1-eqsg3a", roles: ["query", "jobs"]},
               %{region: "us-west2", roles: ["jobs"]}
             ] =
               out.warnings

      west = Enum.find(out.placement, &(&1.region == "us-west2"))
      assert west.mapped and west.roles == ["api", "jobs"]
      assert Enum.find(out.placement, &(&1.region == "europe-west4-drams3a")).primary

      # null removes a region; the primary region stays when the key is absent
      assert {:ok, out} =
               Ops.run("railway_roles.update", c.owner, %{
                 "org_id" => c.org,
                 "region_roles" => %{"asia-southeast1-eqsg3a" => nil}
               })

      assert out.region_roles == %{"us-west2" => "api,jobs"}
      assert out.primary_region == "europe-west4-drams3a"

      assert {:ok, got} = Ops.run("railway_roles.get", c.owner, %{"org_id" => c.org})
      assert got.region_roles == out.region_roles
      assert got.this_node.region == "europe-west4-drams3a"

      assert [_, _] = Repo.all(from e in Entry, where: e.op == "railway_roles.update")
    end

    test "invalid roles and regions are refused and nothing is stored", c do
      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("railway_roles.update", c.owner, %{
                 "org_id" => c.org,
                 "region_roles" => %{"us-west2" => "edge,cron"}
               })

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("railway_roles.update", c.owner, %{
                 "org_id" => c.org,
                 "region_roles" => %{"US West" => "edge"}
               })

      assert Roles.mapping() == %{}
    end

    test "a mapping that leaves no replica running api or jobs is refused", c do
      base = %{"org_id" => c.org, "primary_region" => "us-west2"}

      assert {:error, %Ket.Error{code: :invalid_input, details: %{reason: "no_api"}}} =
               Ops.run(
                 "railway_roles.update",
                 c.owner,
                 Map.put(base, "region_roles", %{"us-west2" => "ai"})
               )

      assert {:error, %Ket.Error{code: :invalid_input, details: %{reason: "no_jobs"}}} =
               Ops.run(
                 "railway_roles.update",
                 c.owner,
                 Map.put(base, "region_roles", %{"us-west2" => "edge,api"})
               )

      assert Roles.mapping() == %{}

      # the regions replicas run in count, and env-pinned nodes keep their roles
      nodes = %{
        :"ket@10.0.0.1" => %{region: "us-west2", roles: ["api"], roles_source: "region"},
        :"ket@10.0.0.2" => %{region: "us-east4-eqdc4a", roles: ["all"], roles_source: "default"}
      }

      assert :ok =
               Roles.coverage(
                 %{"us-west2" => "ai", "us-east4-eqdc4a" => "api,jobs"},
                 "us-west2",
                 nodes
               )

      assert {:error, %Ket.Error{details: %{reason: "no_api"}}} =
               Roles.coverage(
                 %{"us-west2" => "ai", "us-east4-eqdc4a" => "jobs"},
                 "us-west2",
                 nodes
               )

      pinned =
        Map.put(nodes, :"ket@10.0.0.3", %{region: "us-west2", roles: ["api"], roles_source: "env"})

      assert :ok =
               Roles.coverage(
                 %{"us-west2" => "jobs", "us-east4-eqdc4a" => "jobs"},
                 "us-west2",
                 pinned
               )

      assert :ok = Roles.coverage(%{"us-west2" => "ai"}, nil, %{})
    end

    test "the edge preset maps every region outside the primary one", c do
      assert {:ok, out} =
               Ops.run("railway_roles.update", c.owner, %{
                 "org_id" => c.org,
                 "primary_region" => "us-west2",
                 "preset" => "edge"
               })

      assert out.region_roles == %{
               "us-east4-eqdc4a" => "edge,api,ai,scripts",
               "europe-west4-drams3a" => "edge,api,ai,scripts",
               "asia-southeast1-eqsg3a" => "edge,api,ai,scripts"
             }

      assert out.warnings == []
    end

    test "unmapped replicas outside the primary region are warned about; restart_needed per node" do
      Railway.put_setting("railway.primary_region", "europe-west4-drams3a")
      Railway.put_setting("railway.region_roles", %{"us-west2" => "edge,api,ai,scripts"})

      nodes = %{
        :"ket@10.0.0.1" => %{
          region: "us-west2",
          roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
          roles_source: "default"
        },
        :"ket@10.0.0.2" => %{region: "us-east4-eqdc4a", roles: ["api"], roles_source: "env"}
      }

      view = Roles.view(nodes)
      assert [%{region: "us-east4-eqdc4a", roles: ["query", "jobs"]}] = view.warnings
      assert [west, east] = view.nodes
      assert west.restart_needed and west.expected_roles == ["edge", "api", "ai", "scripts"]
      refute east.restart_needed
      assert east.expected_roles == nil
    end

    test "restart replicas now restarts the latest deployment through the fake", c do
      assert {:error, %Ket.Error{code: :conflict, details: %{reason: "not_connected"}}} =
               Ops.run("railway_roles.update", c.owner, %{
                 "org_id" => c.org,
                 "region_roles" => %{"us-west2" => "edge"},
                 "restart" => true
               })

      assert Roles.mapping() == %{}

      assert {:ok, _} =
               Ops.run("railway.connect", c.owner, %{"org_id" => c.org, "token" => c.token})

      # the first connection names the primary region
      assert Roles.primary_region() == "europe-west4-drams3a"

      assert {:ok, out} =
               Ops.run("railway_roles.update", c.owner, %{
                 "org_id" => c.org,
                 "region_roles" => %{"us-west2" => "edge"},
                 "restart" => true
               })

      assert out.restart == %{
               deployment_id: "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d",
               state: "requested"
             }

      assert [
               %{op: "KetLatestDeployment", auth: :project},
               %{
                 op: "KetDeploymentRestart",
                 vars: %{"id" => "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d"}
               }
             ] =
               c.fake
               |> FakeRailway.calls()
               |> Enum.filter(&(&1.op in ["KetLatestDeployment", "KetDeploymentRestart"]))
    end
  end
end
