defmodule Ket.Railway.ScaleTest do
  # Scale from Ket (#571, 27 §14): railway_scale.get/preview/apply/rollback/changes against Ket.Test.FakeRailway,
  # every §14.2 refusal and warning from state fixtures, and the watch driven through recorded deployment
  # sequences (test/fixtures/railway/scale/): done only when every new replica runs and is clustered, failed on a
  # failed deployment, a Railway refusal or the 10-minute limit, the redeploy fallback and the staged path.
  # Node-global app env and Oban: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Railway, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Railway.{Env, Scale, ScaleChange}
  alias Ket.Railway.Jobs.ScaleWatch
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeRailway

  @fixtures Path.expand("../../fixtures/railway", __DIR__)
  @eu "europe-west4-drams3a"
  @us "us-west2"
  @old_dep "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d"
  @new_dep "4b3a2c1d-0e9f-4a8b-8c7d-6e5f4a3b2c1d"
  @pg [app_db_url: "postgres://k@db/ket", analytics_db: :clickhouse, storage_url: "s3://ket"]

  setup do
    saved = Application.get_env(:ket, Ket.Railway)
    saved_boot = Application.get_env(:ket, :boot)
    fake = FakeRailway.start()
    env = Path.join(@fixtures, "env/new.json") |> File.read!() |> Jason.decode!()
    rw = Env.read(env)

    Application.put_env(:ket, Ket.Railway,
      env: rw,
      adaptations: [],
      api_url: fake.url,
      allow_hosts: ["127.0.0.1"]
    )

    Application.put_env(:ket, :boot, Keyword.merge(saved_boot || [], @pg))
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    on_exit(fn ->
      FakeRailway.stop(fake)
      Application.put_env(:ket, Ket.Railway, saved || [])
      Application.put_env(:ket, :boot, saved_boot || [])
    end)

    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    token = "rw-project-" <> suffix

    FakeRailway.put_token(fake, token, %{
      kind: :project,
      project_id: rw.project_id,
      environment_id: rw.environment_id,
      service_id: rw.service_id,
      workspace_id: "ws-acme"
    })

    {:ok, org} = Tenancy.create_org(%{slug: "acme-" <> suffix, name: "Acme"})
    m = Repo.insert!(%Member{email: "o-#{suffix}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    owner = %Actor{kind: :member, id: m.id, org_id: org.id}

    %{fake: fake, rw: rw, token: token, org: org.id, owner: owner}
  end

  defp connect(c) do
    assert {:ok, _} =
             Ops.run("railway.connect", c.owner, %{"org_id" => c.org, "token" => c.token})

    {:ok, t} = Railway.own_service()
    t
  end

  # the state fixture with the service id filled in and `fun` applied
  defp state(c, fun) do
    Path.join(@fixtures, "KetScaleState.json")
    |> File.read!()
    |> String.replace("{{service_id}}", c.rw.service_id)
    |> String.replace("{{project_id}}", c.rw.project_id)
    |> String.replace("{{environment_id}}", c.rw.environment_id)
    |> Jason.decode!()
    |> fun.()
  end

  defp put_state(c, fun), do: FakeRailway.put_answers(c.fake, "KetScaleState", [state(c, fun)])

  defp sequence(c, name),
    do:
      FakeRailway.put_answers(
        c.fake,
        "KetScaleWatch",
        Path.join([@fixtures, "scale", name <> ".json"]) |> File.read!() |> Jason.decode!()
      )

  defp preview(c, layout, extra \\ %{}),
    do:
      Ops.run(
        "railway_scale.preview",
        c.owner,
        Map.merge(%{"org_id" => c.org, "layout" => layout}, extra)
      )

  defp apply_change(c, layout, extra \\ %{}),
    do:
      Ops.run(
        "railway_scale.apply",
        c.owner,
        Map.merge(%{"org_id" => c.org, "layout" => layout, "accept_warnings" => true}, extra)
      )

  defp checks(items), do: items |> Enum.map(& &1.check) |> Enum.sort()

  defp calls(c, op), do: c.fake |> FakeRailway.calls() |> Enum.filter(&(&1.op == op))

  # nodes as Ket.Cluster.NodeInfo publishes them
  defp node_info(list) do
    for {name, replica, region, dep} <- list, into: %{} do
      {name, %{replica_id: replica, region: region, deployment_id: dep, roles: ["api"]}}
    end
  end

  defp t0, do: System.system_time(:millisecond)

  describe "get and preview" do
    test "conflict until Ket runs on Railway and is connected", c do
      assert {:error, %Ket.Error{code: :conflict, details: %{reason: "not_connected"}}} =
               Ops.run("railway_scale.get", c.owner, %{"org_id" => c.org})

      assert {:ok, %{items: [], next: nil}} =
               Ops.run("railway_scale.changes", c.owner, %{"org_id" => c.org})
    end

    test "get shows the layout, replicas with their node and cluster state, regions and the plan",
         c do
      t = connect(c)
      {:ok, st} = Scale.read(t)

      nodes =
        node_info([
          {:"ket@10.0.0.1", "0f1e2d3c-4b5a-4968-8776-655443322110", @eu, @old_dep}
        ])

      view = Scale.view(t, st, nodes)
      assert view.layout == %{@eu => 2}
      assert view.running == %{@eu => 2}
      assert view.plan == "pro" and view.max_replicas == 42
      assert length(view.regions) == 4

      assert [%{node: "ket@10.0.0.1", clustered: true}, %{node: nil, clustered: false}] =
               view.replicas

      # through the Op (this test node publishes no replica id)
      assert {:ok, out} = Ops.run("railway_scale.get", c.owner, %{"org_id" => c.org})
      assert out.service_name == "ket" and out.in_flight == nil
      assert out.settings.draining_seconds == 30
    end

    test "a scale-out preview: diff, placement, approximate cost, far-region and WAL warnings",
         c do
      connect(c)
      assert {:ok, p} = preview(c, %{@eu => 2, @us => 1})

      assert p.ok and p.refusals == []
      assert p.before == %{@eu => 2} and p.after == %{@eu => 2, @us => 1}

      assert p.diff == [
               %{region: @eu, before: 2, after: 2, delta: 0},
               %{region: @us, before: 0, after: 1, delta: 1}
             ]

      assert p.total == 3 and p.deployment_id == @old_dep
      assert checks(p.warnings) == ["far_region", "wal"]

      assert [%{region: @eu, replicas: 2}, %{region: @us, replicas: 1, roles: roles}] =
               p.placement

      assert "jobs" in roles

      # 43200 vCPU-min, 86400 GB-min and 12 GB of the fixture at list prices: $40.56 for 2 replicas
      assert p.cost == %{
               approximate: true,
               basis: "project",
               month_usd: 40.56,
               per_replica_usd: 20.28,
               delta_usd: 20.28
             }
    end

    test "every refusal has its fixture", c do
      connect(c)

      cases = [
        {"no_change", %{@eu => 2}, & &1, %{}},
        {"zero_replicas", %{@eu => 0}, & &1, %{}},
        {"unknown_region", %{@eu => 2, "mars-north1" => 1}, & &1, %{}},
        {"plan_max", %{@eu => 7}, &put_in(&1, ["project", "subscriptionType"], "hobby"), %{}},
        {"cluster_max", %{@eu => 40, @us => 30},
         &put_in(&1, ["project", "subscriptionType"], nil), %{}},
        {"volume", %{@eu => 3},
         &put_in(&1, ["environment", "volumeInstances", "edges"], [
           %{
             "node" => %{
               "id" => "vi-1",
               "serviceId" => c.rw.service_id,
               "mountPath" => "/data",
               "region" => @eu
             }
           }
         ]), %{}},
        {"config_as_code", %{@eu => 3},
         fn s ->
           s
           |> put_in(["serviceInstance", "usesConfigAsCode"], true)
           |> put_in(["serviceInstance", "railwayConfigFile"], "railway.json")
           |> put_in(["serviceInstance", "resolvedFileConfig"], %{
             "configFile" => "railway.json",
             "propertyFileMapping" => %{"deploy.numReplicas" => "railway.json"}
           })
         end, %{}}
      ]

      for {check, layout, fun, extra} <- cases do
        put_state(c, fun)
        assert {:ok, p} = preview(c, layout, extra), check
        refute p.ok, check
        assert check in checks(p.refusals), "#{check}: #{inspect(p.refusals)}"

        assert {:error, %Ket.Error{code: :conflict, details: %{reason: "refused"}}} =
                 apply_change(c, layout, extra)
      end

      # a mapping that does not name the replicas does not fix them
      put_state(c, fn s ->
        put_in(s, ["serviceInstance", "resolvedFileConfig"], %{
          "configFile" => "railway.json",
          "propertyFileMapping" => %{"build.builder" => "railway.json"}
        })
      end)

      assert {:ok, %{ok: true}} = preview(c, %{@eu => 3})
      assert Repo.aggregate(ScaleChange, :count) == 0
    end

    test "single-node backends and file:// storage refuse more than one replica, not one", c do
      connect(c)

      for {boot, check} <- [
            {[app_db_url: "file:/data/ket.db"], "app_db"},
            {[analytics_db: :duckdb], "analytics_db"},
            {[storage_url: "file:///data/objects"], "storage"}
          ] do
        Application.put_env(:ket, :boot, Keyword.merge(@pg, boot))
        assert {:ok, p} = preview(c, %{@eu => 3})
        assert check in checks(p.refusals)
        assert {:ok, p} = preview(c, %{@eu => 1})
        refute check in checks(p.refusals)
      end
    end

    test "config as code applies with force, as a warning", c do
      connect(c)

      put_state(c, fn s ->
        s
        |> put_in(["serviceInstance", "usesConfigAsCode"], true)
        |> put_in(["serviceInstance", "railwayConfigFile"], "railway.toml")
      end)

      assert {:ok, p} = preview(c, %{@eu => 3}, %{"force" => true})
      assert p.ok and "config_as_code" in checks(p.warnings)
    end

    test "sleeping and short draining warn; set_draining removes the draining warning", c do
      connect(c)

      put_state(c, fn s ->
        s
        |> put_in(["serviceInstance", "sleepApplication"], true)
        |> put_in(["serviceInstance", "drainingSeconds"], 5)
      end)

      assert {:ok, p} = preview(c, %{@eu => 1})
      assert p.ok and checks(p.warnings) == ["draining", "sleeping"]

      assert {:error, %Ket.Error{code: :conflict, details: %{reason: "confirm_warnings"}}} =
               apply_change(c, %{@eu => 1}, %{"accept_warnings" => false})

      assert {:ok, p} = preview(c, %{@eu => 1}, %{"set_draining" => true})
      assert checks(p.warnings) == ["sleeping"]

      assert {:ok, out} = apply_change(c, %{@eu => 1}, %{"set_draining" => true})
      assert out.set_draining

      assert Scale.step(out.id, now: t0()) == {:again, 10}

      assert [%{vars: %{"input" => %{"numReplicas" => 1, "drainingSeconds" => 30}}}] =
               calls(c, "KetServiceInstanceUpdate")
    end

    test "invalid layouts are invalid_input", c do
      connect(c)
      assert {:error, %Ket.Error{code: :invalid_input}} = preview(c, %{"US West" => 1})
      assert {:error, %Ket.Error{}} = preview(c, %{@eu => 65})
    end
  end

  describe "apply and the watch" do
    test "scale out to a new region: pending, sent, deployment rolls out, done once clustered; audited",
         c do
      connect(c)
      assert {:ok, out} = apply_change(c, %{@eu => 2, @us => 1}, %{"reason" => "US traffic"})
      assert out.state == "pending" and out.before == %{@eu => 2}
      assert out.base_deployment_id == @old_dep
      assert checks(out.warnings) == ["far_region", "wal"]
      assert [_job] = Oban.Testing.all_enqueued(repo: Repo.impl(), worker: ScaleWatch)

      # one change per service at a time
      assert {:ok, p} = preview(c, %{@eu => 1})
      assert "in_flight" in checks(p.refusals)

      sequence(c, "scale_out_new_deployment")
      start = t0()
      assert Scale.step(out.id, now: start) == {:again, 10}

      assert [
               %{
                 vars: %{
                   "input" => %{
                     "multiRegionConfig" => %{
                       @eu => %{"numReplicas" => 2},
                       @us => %{"numReplicas" => 1}
                     }
                   }
                 }
               }
             ] = calls(c, "KetServiceInstanceUpdate")

      assert Repo.get!(ScaleChange, out.id).state == :waiting

      new_nodes =
        node_info([
          {:"ket@10.0.0.11", "a1000000-0000-4000-8000-000000000001", @eu, @new_dep},
          {:"ket@10.0.0.12", "a1000000-0000-4000-8000-000000000002", @eu, @new_dep}
        ])

      # old deployment still running, then the new one initializing
      assert Scale.step(out.id, now: start + 10_000, nodes: %{}) == {:again, 10}
      assert Scale.step(out.id, now: start + 20_000, nodes: new_nodes) == {:again, 10}
      row = Repo.get!(ScaleChange, out.id)
      assert row.deployment_id == @new_dep and row.status["deployment_status"] == "DEPLOYING"

      # all three RUNNING, but the US replica has not joined: still waiting
      assert Scale.step(out.id, now: start + 30_000, nodes: new_nodes) == {:again, 10}
      row = Repo.get!(ScaleChange, out.id)
      assert row.state == :waiting
      assert row.status["running"] == %{@eu => 2, @us => 1}
      assert row.status["clustered"] == %{@eu => 2}

      # it joined (matched by deployment and region; no replica id published)
      joined =
        Map.put(new_nodes, :"ket@10.0.0.13", %{
          replica_id: nil,
          region: @us,
          deployment_id: @new_dep,
          roles: ["api"]
        })

      assert Scale.step(out.id, now: start + 40_000, nodes: joined) == :done
      row = Repo.get!(ScaleChange, out.id)
      assert row.state == :done and row.finished_at != nil and row.error == nil
      assert row.redeployed_at == nil
      assert Scale.step(out.id) == :done

      assert [%Entry{changes: %{"state" => [_, "done"]}}] =
               Repo.all(from e in Entry, where: e.op == "railway_scale.finished")

      assert [%Entry{actor_id: actor}] =
               Repo.all(from e in Entry, where: e.op == "railway_scale.apply")

      assert actor == c.owner.id

      assert {:ok, %{items: [listed], next: nil}} =
               Ops.run("railway_scale.changes", c.owner, %{"org_id" => c.org, "state" => "done"})

      assert listed.id == out.id and listed.reason == "US traffic"
    end

    test "a failed deployment fails the change; rollback applies the before layout", c do
      connect(c)
      assert {:ok, out} = apply_change(c, %{@eu => 3})
      sequence(c, "deployment_failed")
      start = t0()
      assert Scale.step(out.id, now: start) == {:again, 10}
      assert Scale.step(out.id, now: start + 10_000, nodes: %{}) == {:again, 10}
      assert Scale.step(out.id, now: start + 20_000, nodes: %{}) == :done

      row = Repo.get!(ScaleChange, out.id)
      assert row.state == :failed and row.error =~ "ended FAILED"

      # Railway now runs the default fixture (two in Amsterdam): rolling back to that layout is no change
      assert {:error, %Ket.Error{code: :conflict, details: %{reason: "refused"}}} =
               Ops.run("railway_scale.rollback", c.owner, %{"org_id" => c.org, "id" => out.id})

      # the layout went through after all: three replicas; the rollback goes back to two
      put_state(
        c,
        &put_in(&1, ["environment", "config", "services", c.rw.service_id, "deploy"], %{
          "multiRegionConfig" => %{@eu => %{"numReplicas" => 3}}
        })
      )

      assert {:ok, rb} =
               Ops.run("railway_scale.rollback", c.owner, %{
                 "org_id" => c.org,
                 "id" => out.id,
                 "accept_warnings" => true
               })

      assert rb.rollback_of == out.id and rb.after == %{@eu => 2} and rb.before == %{@eu => 3}
      assert rb.reason == "rollback of #{out.id}"

      # an open change does not roll back
      assert {:error, %Ket.Error{code: :conflict, details: %{reason: "not_rollbackable"}}} =
               Ops.run("railway_scale.rollback", c.owner, %{"org_id" => c.org, "id" => rb.id})

      # done: Railway runs two in Amsterdam on the old deployment again
      default_watch =
        Path.join(@fixtures, "KetScaleWatch.json") |> File.read!() |> Jason.decode!()

      FakeRailway.put_answers(c.fake, "KetScaleWatch", [default_watch])

      nodes =
        node_info([
          {:"ket@10.0.0.1", "0f1e2d3c-4b5a-4968-8776-655443322110", @eu, @old_dep},
          {:"ket@10.0.0.2", "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d", @eu, @old_dep}
        ])

      assert Scale.step(rb.id, now: start) == {:again, 10}
      assert Scale.step(rb.id, now: start + 10_000, nodes: nodes) == :done
      assert Repo.get!(ScaleChange, rb.id).state == :done
      assert Repo.get!(ScaleChange, out.id).state == :rolled_back

      assert {:error, %Ket.Error{code: :not_found}} =
               Ops.run("railway_scale.rollback", c.owner, %{
                 "org_id" => c.org,
                 "id" => "rsc_01jf3k8m2xq7v9w4b6n5t0r1ya"
               })
    end

    test "scale in, in place; the redeploy fallback when the update alone rolls nothing", c do
      connect(c)

      nodes =
        node_info([{:"ket@10.0.0.1", "0f1e2d3c-4b5a-4968-8776-655443322110", @eu, @old_dep}])

      # the replicas drop in place on the same deployment
      assert {:ok, out} = apply_change(c, %{@eu => 1})
      sequence(c, "scale_in_in_place")
      start = t0()
      assert Scale.step(out.id, now: start) == {:again, 10}
      assert Scale.step(out.id, now: start + 10_000, nodes: nodes) == {:again, 10}
      assert Scale.step(out.id, now: start + 80_000, nodes: nodes) == :done
      assert calls(c, "KetServiceInstanceRedeploy") == []

      # nothing moves for a minute: one redeploy, then the new layout shows up
      [only_one] =
        Path.join([@fixtures, "scale", "scale_in_in_place.json"])
        |> File.read!()
        |> Jason.decode!()
        |> Enum.take(-1)

      unchanged = state(c, & &1) |> Map.take(["serviceInstance"])
      FakeRailway.put_answers(c.fake, "KetScaleWatch", [unchanged, unchanged, only_one])

      assert {:ok, again} = apply_change(c, %{@eu => 1})
      assert Scale.step(again.id, now: start) == {:again, 10}
      assert Scale.step(again.id, now: start + 10_000, nodes: nodes) == {:again, 10}
      assert Scale.step(again.id, now: start + 70_000, nodes: nodes) == {:again, 10}
      assert [_] = calls(c, "KetServiceInstanceRedeploy")
      assert Repo.get!(ScaleChange, again.id).redeployed_at != nil
      assert Scale.step(again.id, now: start + 80_000, nodes: nodes) == :done
      assert [_] = calls(c, "KetServiceInstanceRedeploy")
    end

    test "the 10-minute limit fails the change with the last Railway status", c do
      connect(c)
      assert {:ok, out} = apply_change(c, %{@eu => 3})
      start = t0()
      assert Scale.step(out.id, now: start) == {:again, 10}
      assert Scale.step(out.id, now: start + Scale.deadline_ms(), nodes: %{}) == :done

      row = Repo.get!(ScaleChange, out.id)
      assert row.state == :failed
      assert row.error =~ "Not done after 10 minutes: deployment #{@old_dep} SUCCESS, running"
    end

    test "Railway refusing the update fails the change at once", c do
      connect(c)
      assert {:ok, out} = apply_change(c, %{@eu => 3})

      FakeRailway.put_answers(c.fake, "KetServiceInstanceUpdate", [
        {:error, "numReplicas exceeds the plan limit"}
      ])

      assert Scale.step(out.id, now: t0()) == :done
      row = Repo.get!(ScaleChange, out.id)
      assert row.state == :failed and row.error =~ "numReplicas exceeds the plan limit"
    end

    test "a rate limit retries until the deadline", c do
      connect(c)
      assert {:ok, out} = apply_change(c, %{@eu => 3})
      FakeRailway.throttle(c.fake, 1, 30)
      assert Scale.step(out.id, now: t0()) == {:again, 30}
      assert Repo.get!(ScaleChange, out.id).state == :applying
    end

    test "the staged path commits one environment patch", c do
      connect(c)
      assert {:ok, out} = apply_change(c, %{@us => 2}, %{"path" => "staged"})
      assert out.path == "staged"
      assert Scale.step(out.id, now: t0()) == {:again, 10}
      assert calls(c, "KetServiceInstanceUpdate") == []

      service = c.rw.service_id

      assert [
               %{
                 vars: %{
                   "environmentId" => _,
                   "commitMessage" => "Ket: scale to us-west2: 2 (" <> _,
                   "patch" => %{
                     "services" => %{
                       ^service => %{
                         "deploy" => %{
                           "multiRegionConfig" => %{@eu => nil, @us => %{"numReplicas" => 2}}
                         }
                       }
                     }
                   }
                 }
               }
             ] = calls(c, "KetEnvironmentPatchCommit")
    end

    test "one open change per service: the index refuses a concurrent second; a stale one is failed",
         c do
      connect(c)
      assert {:ok, out} = apply_change(c, %{@eu => 3})
      row = Repo.get!(ScaleChange, out.id)

      # what a concurrent apply that passed the in_flight check would insert
      assert_raise Ecto.ConstraintError, fn ->
        Repo.insert!(%ScaleChange{
          integration_id: row.integration_id,
          service_id: row.service_id,
          environment_id: row.environment_id,
          before: row.before,
          after: row.after,
          actor: row.actor,
          state: :waiting
        })
      end

      old = DateTime.add(DateTime.utc_now(), -1200, :second)
      Repo.update_all(from(r in ScaleChange, where: r.id == ^out.id), set: [inserted_at: old])

      assert {:ok, next} = apply_change(c, %{@eu => 3})
      assert next.id != out.id
      assert %ScaleChange{state: :failed, error: "watch lost"} = Repo.get!(ScaleChange, out.id)
    end

    test "the watch job snoozes until the change is finished", c do
      connect(c)
      assert {:ok, out} = apply_change(c, %{@eu => 3})

      assert {:snooze, 10} =
               Oban.Testing.perform_job(ScaleWatch, %{"change_id" => out.id}, repo: Repo.impl())

      Repo.update_all(from(r in ScaleChange, where: r.id == ^out.id), set: [state: :done])

      assert :ok =
               Oban.Testing.perform_job(ScaleWatch, %{"change_id" => out.id}, repo: Repo.impl())
    end
  end

  test "update_input: numReplicas in the service's region, multiRegionConfig otherwise" do
    one = %ScaleChange{before: %{@eu => 2}, after: %{@eu => 3}, set_draining: false}
    assert Scale.update_input(one) == %{"numReplicas" => 3}

    moved = %ScaleChange{before: %{@eu => 2}, after: %{@us => 2}, set_draining: false}

    assert Scale.update_input(moved) == %{
             "multiRegionConfig" => %{@eu => nil, @us => %{"numReplicas" => 2}}
           }
  end
end
