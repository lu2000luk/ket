defmodule Ket.Scripts.DeploymentsTest do
  # Deploy, rollback, promote, pause, resume and the compiled handler registry (03 §9.3–§9.5), through the Ops
  # (authz, confirm, audit) on versions inserted as already built. The registry tables are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry

  alias Ket.Scripts.{
    Bridge,
    Bundles,
    Deployment,
    Deployments,
    Dispatch,
    Hook,
    Schedules,
    Store,
    Version
  }

  alias Ket.Scripts.Schedules.Schedule
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    root = Path.join(System.tmp_dir!(), "ket-dpl-#{System.unique_integer([:positive])}")
    Application.put_env(:ket, Ket.Storage, root: root)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug, kind ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: slug, kind: kind})

      e
    end

    member = fn email, role ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    admin = member.("a@b.c", "admin")
    dev = member.("d@b.c", "member")
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: dev.id, role: "developer"})

    {:ok, s} =
      Store.create_script(%{
        project_id: prj.id,
        slug: "welcome",
        name: "Welcome",
        runtime: :js,
        origin: :dashboard,
        created_by: admin.id
      })

    %{
      org: org,
      prj: prj,
      env: env.("dev", :development),
      prod: env.("prod", :production),
      admin: admin,
      dev: dev,
      viewer: member.("v@b.c", "viewer"),
      agent: %Actor{kind: :agent, id: "agt_1", org_id: org.id, on_behalf_of: admin.id},
      script: s
    }
  end

  @hooks %{"crash.report" => %{}, "events.trigger:signup" => %{}}

  defp version(c, n, opts \\ []) do
    hooks = Keyword.get(opts, :hooks, @hooks)
    caps = Keyword.get(opts, :caps, %{"kv" => "write"})

    {:ok, src} =
      Bundles.put(
        :source,
        Bundles.encode_source(Keyword.get(opts, :files, %{"index.ts" => "// v#{n}\n"}), nil)
      )

    v =
      Repo.insert!(%Version{
        script_id: c.script.id,
        project_id: c.prj.id,
        number: n,
        status: Keyword.get(opts, :status, :ready),
        api_version: "2026-11",
        compat_date: "2026-11-01",
        bundle_sha256: :crypto.hash(:sha256, "bundle #{n}"),
        source_sha256: src,
        manifest: %{
          "hooks" => for({id, o} <- hooks, do: %{"id" => id, "options" => o}),
          "capabilities" => caps,
          "schedules" => Keyword.get(opts, :schedules, [])
        },
        deps: Keyword.get(opts, :deps, %{}),
        created_by: c.admin.id
      })

    Repo.insert_all(
      Hook,
      for(
        {id, o} <- hooks,
        do: %{
          script_version_id: v.id,
          hook_id: id,
          durable: false,
          timeout_ms: 50,
          priority: o["priority"] || 100,
          options: o
        }
      )
    )

    v
  end

  defp deploy(c, actor, env, v, extra \\ %{}),
    do:
      Ops.run(
        "scripts.deploy",
        actor,
        Map.merge(%{env_id: env.id, script_id: c.script.slug, version_id: v.id}, extra)
      )

  defp key(v, env), do: Version.version_key(v, env.id)
  defp handlers(env, hook \\ "crash.report"), do: Dispatch.handlers(env.id, hook)

  test "deploy installs the registry on commit; deploy again; rollback restores the previous version",
       c do
    v1 = version(c, 1)

    v2 =
      version(c, 2,
        hooks: %{"crash.report" => %{"priority" => 5, "sample" => 0.5, "timeoutMs" => 20}}
      )

    Phoenix.PubSub.subscribe(Ket.PubSub, "deploy:" <> c.env.id)
    Phoenix.PubSub.subscribe(Ket.PubSub, "cfg:" <> c.env.id)
    before = Tenancy.get_environment(c.env.id).config_version

    assert {:ok, %{deployment: d1, ready: true}} = deploy(c, c.admin, c.env, v1)

    assert %{
             track: :stable,
             status: :active,
             version_id: v1id,
             previous_id: nil,
             granted_caps: %{"kv" => "write"}
           } = d1

    assert v1id == v1.id
    k1 = key(v1, c.env)
    d1id = d1.id
    assert_receive {:script_deployed, _, ^d1id, ^k1}
    assert_receive {:cfg_changed, :scripts, v} when v > before

    assert [%{script: "welcome", script_id: sid, priority: 100, stable: t1, canary: nil}] =
             handlers(c.env)

    assert sid == c.script.id

    assert t1 == %{
             deployment_id: d1.id,
             version_key: k1,
             scv_id: v1.id,
             capabilities: ["kv:write"],
             grants: %{"kv" => "write"},
             on_behalf_of: c.admin.id
           }

    assert Dispatch.subscribed?(c.env.id, "signup")
    assert handlers(c.prod) == []

    assert {:ok, %{deployment: d2}} = deploy(c, c.admin, c.env, v2)
    assert d2.previous_id == d1.id
    assert Repo.get!(Deployment, d1.id).status == :superseded

    assert [%{priority: 5, sample: 0.5, timeout_ms: 20, stable: %{version_key: k2}}] =
             handlers(c.env)

    assert k2 == key(v2, c.env)
    refute Dispatch.subscribed?(c.env.id, "signup")

    assert {:ok, %{deployment: d3, ready: true}} =
             Ops.run("scripts.rollback", c.admin, %{env_id: c.env.id, script_id: c.script.id})

    assert {d3.version_id, d3.previous_id, d3.reason} == {v1.id, d2.id, "rollback"}
    assert %{status: :rolled_back, ended_at: %DateTime{}} = Repo.get!(Deployment, d2.id)
    assert [%{stable: %{version_key: ^k1}}] = handlers(c.env)
    assert Dispatch.subscribed?(c.env.id, "signup")

    # rolling back twice walks the chain: d3 replaced d2, so v2 comes back
    assert {:ok, %{deployment: %{version_id: v2id}}} =
             Ops.run("scripts.rollback", c.admin, %{env_id: c.env.id, script_id: "welcome"})

    assert v2id == v2.id

    # an explicit target
    assert {:ok, %{deployment: %{version_id: ^v1id}}} =
             Ops.run("scripts.rollback", c.admin, %{
               env_id: c.env.id,
               script_id: "welcome",
               to_version_id: v1.id
             })

    ops =
      Repo.all(
        from(a in Entry, where: a.env_id == ^c.env.id, order_by: a.inserted_at, select: a.op)
      )

    assert ops == [
             "scripts.deploy",
             "scripts.deploy",
             "scripts.rollback",
             "scripts.rollback",
             "scripts.rollback"
           ]

    assert Repo.aggregate(
             from(d in Deployment, where: d.env_id == ^c.env.id and d.status == :active),
             :count
           ) == 1
  end

  test "only ready versions of the script deploy; nothing to roll back to is a conflict", c do
    building = version(c, 1, status: :building)
    assert {:error, %{code: :conflict}} = deploy(c, c.admin, c.env, building)

    assert {:error, %{code: :not_found}} =
             deploy(c, c.admin, c.env, %{building | id: Ket.ID.generate("scv")})

    assert {:error, %{code: :not_found}} =
             Ops.run("scripts.rollback", c.admin, %{env_id: c.env.id, script_id: "welcome"})

    {:ok, _} = deploy(c, c.admin, c.env, version(c, 2))

    assert {:error, %{code: :conflict, message: msg}} =
             Ops.run("scripts.rollback", c.admin, %{env_id: c.env.id, script_id: "welcome"})

    assert msg =~ "no previous deployment"
  end

  test "authz: viewers cannot deploy; agents need a human in production", c do
    v = version(c, 1)
    assert {:error, %{code: :forbidden}} = deploy(c, c.viewer, c.env, v)
    assert {:error, %{code: :confirmation_required}} = deploy(c, c.agent, c.prod, v)

    # the developer deploys a version that asks for nothing new over... nothing: kv write is an escalation
    assert {:error,
            %{
              code: :forbidden,
              details: %{capabilities: ["kv: write"], permission: "scripts:grant"}
            }} =
             deploy(c, c.dev, c.env, v)
  end

  test "capability escalation needs scripts:grant; the same or fewer capabilities do not", c do
    base = version(c, 1, caps: %{"kv" => "read", "connectors" => %{"main" => "read"}})
    {:ok, %{deployment: d}} = deploy(c, c.admin, c.env, base)
    assert d.approved_by == c.admin.id

    same = version(c, 2, caps: %{"kv" => "read"})
    assert {:ok, %{deployment: %{approved_by: nil}}} = deploy(c, c.dev, c.env, same)

    more =
      version(c, 3,
        caps: %{"kv" => "write", "connectors" => %{"main" => "write"}, "ai" => ["decide"]}
      )

    assert {:error, %{code: :forbidden, details: %{capabilities: diff}}} =
             deploy(c, c.dev, c.env, more)

    assert diff == ["ai: decide", "connectors.main: write", "kv: write"]

    assert {:error, %{code: :confirmation_required, details: %{capabilities: ^diff}}} =
             deploy(c, c.agent, c.env, more)

    assert {:ok, %{deployment: %{approved_by: approver}}} = deploy(c, c.admin, c.env, more)
    assert approver == c.admin.id

    assert [
             %{
               decide: true,
               stable: %{capabilities: ["ai:read", "connectors:write", "kv:write"]} = t
             }
           ] =
             handlers(c.env)

    # the bridge narrows the coarse connectors:write to the approved connector (03 §9.4)
    assert {:ok, :prefer_write} = Bridge.Grants.connector(t, "main")
    assert {:error, %Ket.Error{code: :forbidden}} = Bridge.Grants.connector(t, "billing")

    # rolling back to fewer capabilities needs no approval
    assert {:ok, _} =
             Ops.run("scripts.rollback", c.dev, %{env_id: c.env.id, script_id: "welcome"})
  end

  test "capabilities(\"all\") deploys only with scripts:grant; back to an object is a removal",
       c do
    all = %{"all" => true}
    label = "all capabilities (current and future)"
    {:ok, _} = deploy(c, c.admin, c.env, version(c, 1, caps: %{"kv" => "write"}))
    v = version(c, 2, caps: all)

    assert {:error, %{code: :forbidden, details: %{capabilities: [^label]}}} =
             deploy(c, c.dev, c.env, v)

    assert {:error,
            %{
              code: :confirmation_required,
              details: %{capabilities: [^label], permission: "scripts:grant"}
            }} =
             deploy(c, c.agent, c.env, v)

    assert {:ok, %{deployment: %{granted_caps: ^all, approved_by: approver}}} =
             deploy(c, c.admin, c.env, v)

    assert approver == c.admin.id
    # the registry: every coarse permission, the decide deadline, write access on any connector
    assert [%{decide: true, stable: %{capabilities: caps, grants: ^all} = t}] = handlers(c.env)
    assert "pii:read" in caps and "connectors:write" in caps and "ai:read" in caps
    assert {:ok, :prefer_write} = Bridge.Grants.connector(t, "billing")

    # all -> all, and all -> an object, need no approval
    assert {:ok, _} = deploy(c, c.dev, c.env, version(c, 3, caps: all))

    assert {:ok, %{deployment: %{approved_by: nil}}} =
             deploy(c, c.dev, c.env, version(c, 4, caps: %{"kv" => "write", "jobs" => true}))
  end

  test "canary: a sticky share on top of stable, promote, and canary rollback", c do
    v1 = version(c, 1)
    v2 = version(c, 2)
    assert {:error, %{code: :conflict}} = deploy(c, c.admin, c.env, v2, %{track: "canary"})

    {:ok, %{deployment: s1}} = deploy(c, c.admin, c.env, v1)

    assert {:ok, %{deployment: can}} =
             deploy(c, c.admin, c.env, v2, %{
               track: "canary",
               rollout_bp: 2_500,
               auto_rollback: %{"steps" => [5, 25, 100], "min_invocations" => 200}
             })

    assert {can.track, can.rollout_bp, can.auto_rollback} ==
             {:canary, 2_500, %{"steps" => [5, 25, 100], "min_invocations" => 200}}

    k1 = key(v1, c.env)
    k2 = key(v2, c.env)

    assert [%{stable: %{version_key: ^k1}, canary: %{version_key: ^k2}, canary_bp: 2_500}] =
             handlers(c.env)

    assert Repo.get!(Deployment, s1.id).status == :active

    assert {:error, %{code: :invalid_input}} =
             deploy(c, c.admin, c.env, v2, %{track: "canary", auto_rollback: %{"nope" => 1}})

    # canary rollback ends the canary only
    assert {:ok, %{deployment: %{status: :rolled_back}}} =
             Ops.run("scripts.rollback", c.admin, %{
               env_id: c.env.id,
               script_id: "welcome",
               track: "canary"
             })

    assert [%{canary: nil, canary_bp: 0}] = handlers(c.env)

    {:ok, %{deployment: can2}} = deploy(c, c.admin, c.env, v2, %{track: "canary"})
    assert can2.rollout_bp == 1_000

    assert {:ok, %{deployment: p}} =
             Ops.run("scripts.promote", c.admin, %{env_id: c.env.id, script_id: "welcome"})

    assert {p.id, p.track, p.rollout_bp, p.previous_id} == {can2.id, :stable, 10_000, s1.id}
    assert Repo.get!(Deployment, s1.id).status == :superseded
    assert [%{stable: %{version_key: ^k2}, canary: nil}] = handlers(c.env)

    assert {:error, %{code: :not_found}} =
             Ops.run("scripts.promote", c.admin, %{env_id: c.env.id, script_id: "welcome"})

    # after a promotion, rollback returns to the old stable version
    assert {:ok, %{deployment: %{version_id: v1id}}} =
             Ops.run("scripts.rollback", c.admin, %{env_id: c.env.id, script_id: "welcome"})

    assert v1id == v1.id
  end

  test "a hook only the canary registers waits for promotion; a canary alone serves everyone",
       c do
    v1 = version(c, 1, hooks: %{"crash.report" => %{}})
    v2 = version(c, 2, hooks: %{"crash.report" => %{}, "feedback.submitted" => %{}})
    {:ok, _} = deploy(c, c.admin, c.env, v1)
    {:ok, _} = deploy(c, c.admin, c.env, v2, %{track: "canary"})
    assert handlers(c.env, "feedback.submitted") == []

    {:ok, _} = Ops.run("scripts.pause", c.admin, %{env_id: c.env.id, script_id: "welcome"})
    k2 = key(v2, c.env)
    assert [%{stable: %{version_key: ^k2}, canary: nil}] = handlers(c.env)
    assert [_] = handlers(c.env, "feedback.submitted")
  end

  test "pause and resume; a quarantined version is paused by the system and audited", c do
    v = version(c, 1)
    {:ok, %{deployment: d}} = deploy(c, c.admin, c.env, v)

    assert {:ok, %{deployment: %{status: :paused, reason: "noisy"}}} =
             Ops.run("scripts.pause", c.admin, %{
               env_id: c.env.id,
               script_id: "welcome",
               reason: "noisy"
             })

    assert handlers(c.env) == []

    assert {:error, %{code: :conflict}} =
             Ops.run("scripts.pause", c.admin, %{env_id: c.env.id, script_id: "welcome"})

    assert {:ok, %{deployment: %{status: :active}}} =
             Ops.run("scripts.resume", c.admin, %{env_id: c.env.id, script_id: "welcome"})

    assert [_] = handlers(c.env)

    # the watchdog's event names the version key; the deployment is quarantined in that env only
    assert :ok =
             Deployments.on_quarantine(
               [:ket, :scripts, :quarantine],
               %{points: 3},
               %{version_key: "scv_x:1:2"},
               nil
             )

    start_supervised!({Oban, Keyword.put(Ket.Jobs.options(false, []), :testing, :manual)})
    assert {:ok, [id]} = Deployments.quarantine(c.env.id, v.id)
    assert id == d.id

    assert [
             %{
               "type" => "script.quarantined",
               "object" => %{"deployment_id" => ^id, "track" => "stable"}
             }
           ] =
             Repo.all(
               from(j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch", select: j.args)
             )

    assert %{status: :quarantined} = Repo.get!(Deployment, d.id)
    assert handlers(c.env) == []

    # a second quarantine of the same version (another node's watchdog) changes nothing and sends no second alert
    assert {:ok, []} = Deployments.quarantine(c.env.id, v.id)

    assert 1 ==
             Repo.aggregate(
               from(j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch"),
               :count
             )

    assert %{
             actor_kind: "system",
             resource_id: ^id,
             changes: %{"status" => ["active", "quarantined"]}
           } =
             Repo.one(from(a in Entry, where: a.op == "scripts.quarantine"))

    assert {:ok, %{deployment: %{status: :active}}} =
             Ops.run("scripts.resume", c.admin, %{env_id: c.env.id, script_id: "welcome"})

    assert [_] = handlers(c.env)
  end

  test "schedules are materialized from the stable manifest; the per-env toggle survives a redeploy",
       c do
    sched = [
      %{"name" => "daily", "cron" => "0 9 * * *", "tz" => "UTC"},
      %{"name" => "hourly", "cron" => "@hourly", "tz" => "Europe/Rome"}
    ]

    hooks = %{"schedules.cron:daily" => %{"catchUp" => true}, "schedules.cron:hourly" => %{}}
    v1 = version(c, 1, hooks: hooks, schedules: sched)
    {:ok, _} = deploy(c, c.admin, c.env, v1)

    rows = Repo.all(from(s in Schedule, where: s.env_id == ^c.env.id, order_by: s.name))

    assert [
             %{name: "daily", catch_up: true, enabled: true, cron: "0 9 * * *"} = daily,
             %{name: "hourly", timezone: "Europe/Rome", catch_up: false}
           ] = rows

    assert DateTime.compare(daily.next_run_at, DateTime.utc_now()) == :gt

    # the installed registry carries the schedule the cron scheduler (Ket.Scripts.Schedules) syncs from
    assert [%{schedule: %{cron: "0 9 * * *", timezone: "UTC", catch_up: true}}] =
             handlers(c.env, "schedules.cron:daily")

    assert daily.next_run_at.hour == 9 and daily.next_run_at.minute == 0

    # a redeploy with the same cron keeps a due run (fired up to 120 s late, catch-up at any lateness)
    due = DateTime.add(DateTime.utc_now(), -30)
    Repo.update_all(from(s in Schedule, where: s.name == "daily"), set: [next_run_at: due])
    {:ok, _} = deploy(c, c.admin, c.env, version(c, 10, hooks: hooks, schedules: sched))
    assert %{next_run_at: kept} = Repo.get_by!(Schedule, env_id: c.env.id, name: "daily")
    assert DateTime.compare(kept, due) == :eq

    Repo.update_all(from(s in Schedule, where: s.name == "daily"), set: [enabled: false])

    v2 =
      version(c, 2,
        hooks: %{"schedules.cron:daily" => %{}},
        schedules: [%{"name" => "daily", "cron" => "30 9 * * *", "tz" => "UTC"}]
      )

    {:ok, _} = deploy(c, c.admin, c.env, v2)

    assert [%{name: "daily", enabled: false, catch_up: false, cron: "30 9 * * *"}] =
             Repo.all(from(s in Schedule, where: s.env_id == ^c.env.id))

    # a canary does not touch the schedules
    {:ok, _} = deploy(c, c.admin, c.env, version(c, 3), %{track: "canary"})
    assert [_] = Repo.all(from(s in Schedule, where: s.env_id == ^c.env.id))
  end

  test "a redeploy keeps next_run_at of an unchanged schedule; the first run is DST-correct", c do
    sched = [%{"name" => "daily", "cron" => "0 9 * * *", "tz" => "Europe/Rome"}]
    hooks = %{"schedules.cron:daily" => %{}}
    {:ok, _} = deploy(c, c.admin, c.env, version(c, 1, hooks: hooks, schedules: sched))
    due = ~U[2026-11-01 08:00:00.000000Z]
    Repo.update_all(Schedule, set: [next_run_at: due])

    {:ok, _} = deploy(c, c.admin, c.env, version(c, 2, hooks: hooks, schedules: sched))
    assert [%{next_run_at: ^due}] = Repo.all(Schedule)

    # Sat 2027-03-27 (CET): Sunday's 09:00 is CEST, 07:00Z
    assert Deployments.next_run("0 9 * * *", "Europe/Rome", ~U[2027-03-27 10:00:00Z]) ==
             ~U[2027-03-28 07:00:00.000000Z]
  end

  test "an invalid schedule of an older build is left out instead of blocking the registry", c do
    v =
      version(c, 1,
        hooks: %{"schedules.cron:boot" => %{}, "crash.report" => %{}},
        schedules: [%{"name" => "boot", "cron" => "@reboot", "tz" => "UTC"}]
      )

    {:ok, _} = deploy(c, c.admin, c.env, v)
    assert [_] = handlers(c.env)
    assert handlers(c.env, "schedules.cron:boot") == []
    assert Repo.all(Schedule) == []
  end

  test "a paused script keeps its schedule rows, which do not fire; a full restart reloads", c do
    sched = [%{"name" => "daily", "cron" => "0 9 * * *", "tz" => "UTC"}]
    hooks = %{"schedules.cron:daily" => %{}, "crash.report" => %{}}
    {:ok, _} = deploy(c, c.admin, c.env, version(c, 1, hooks: hooks, schedules: sched))
    Repo.update_all(Schedule, set: [enabled: false])
    {:ok, _} = Ops.run("scripts.pause", c.admin, %{env_id: c.env.id, script_id: "welcome"})

    # another script keeps the env's registry loaded, without this one's cron handler
    no_cron = %{project_id: c.prj.id, org_id: c.org.id, hooks: %{}}
    :ok = Schedules.sync(c.env.id, no_cron)
    assert [%{enabled: false}] = Repo.all(Schedule)

    Repo.update_all(Schedule, set: [enabled: true, next_run_at: ~U[2026-11-23 09:00:00.000000Z]])
    assert Schedules.tick(~U[2026-11-23 09:00:30Z], %{c.env.id => no_cron}) == 0
    assert [%{next_run_at: ~U[2026-11-24 09:00:00.000000Z]}] = Repo.all(Schedule)

    {:ok, _} = Ops.run("scripts.resume", c.admin, %{env_id: c.env.id, script_id: "welcome"})
    assert [_] = Repo.all(Schedule)

    # a full restart: no node holds the registry until the scheduler reloads it
    :ok = Dispatch.Registry.clear(c.env.id)
    assert handlers(c.env) == []
    assert c.env.id in Deployments.reload_unloaded()
    assert [_] = handlers(c.env)
    assert Deployments.reload_unloaded() == []
  end

  test "scripts.delete ends its deployments and frees the slug; script_deployments.list pages",
       c do
    v = version(c, 1)
    {:ok, _} = deploy(c, c.admin, c.env, v)
    {:ok, _} = deploy(c, c.admin, c.prod, v)
    {:ok, _} = deploy(c, c.admin, c.env, version(c, 2))

    assert {:ok, %{deployments: [newest], next: next}} =
             Ops.run("script_deployments.list", c.viewer, %{env_id: c.env.id, limit: 1})

    assert newest.version_id != v.id

    assert {:ok, %{deployments: [oldest], next: nil}} =
             Ops.run("script_deployments.list", c.viewer, %{
               env_id: c.env.id,
               limit: 1,
               after: next
             })

    assert oldest.status == :superseded

    assert {:ok, %{deployments: [_]}} =
             Ops.run("script_deployments.list", c.viewer, %{
               env_id: c.env.id,
               status: "active",
               script_id: "welcome"
             })

    assert {:ok, %{live: [_, _]}} =
             Ops.run("scripts.get", c.viewer, %{project_id: c.prj.id, id: "welcome"})

    # ending the prod deployment needs scripts:deploy there: a dev-only key is refused
    dev_key = %Actor{
      kind: :api_key,
      key_kind: :sk,
      id: "key_dev",
      org_id: c.org.id,
      env_ids: [c.env.id]
    }

    prod_id = c.prod.id

    assert {:error, %{code: :forbidden, details: %{env_ids: [^prod_id]}}} =
             Ops.run("scripts.delete", dev_key, %{project_id: c.prj.id, id: "welcome"})

    assert [_] = handlers(c.prod)

    assert {:ok, %{slug: "welcome"}} =
             Ops.run("scripts.delete", c.admin, %{project_id: c.prj.id, id: "welcome"})

    assert handlers(c.env) == [] and handlers(c.prod) == []
    assert Repo.aggregate(from(d in Deployment, where: d.status == :active), :count) == 0

    assert {:error, %{code: :not_found}} =
             Ops.run("scripts.get", c.viewer, %{project_id: c.prj.id, id: "welcome"})

    assert {:ok, %{slug: "welcome"}} =
             Ops.run("scripts.create", c.admin, %{
               project_id: c.prj.id,
               slug: "welcome",
               name: "Again"
             })
  end

  test "a file diff past the line cap is a note, not a quadratic Myers run" do
    big = Enum.map_join(1..3_000, "
", &"a#{&1}")

    assert Store.patch(big, String.replace(big, "a", "b")) =~
             "too large to diff: 3000 and 3000 lines"

    assert Store.patch(
             "x
y",
             "x
z"
           ) == " x
-y
+z"
  end

  test "scripts CRUD: create, list, update (a renamed slug re-installs), conflicts", c do
    sk = %Actor{kind: :api_key, key_kind: :sk, id: "key_1", org_id: c.org.id}

    assert {:ok, %{origin: :cli}} =
             Ops.run("scripts.create", sk, %{project_id: c.prj.id, slug: "by-agent", name: "A"})

    # scripts.create is inert (nothing runs until a gated deploy), so an agent needs no confirmation (#112)
    assert {:ok, %{origin: :agent}} =
             Ops.run("scripts.create", c.agent, %{project_id: c.prj.id, slug: "x", name: "x"})

    assert {:error, %{code: code}} =
             Ops.run("scripts.create", c.admin, %{
               project_id: c.prj.id,
               slug: "welcome",
               name: "Dup"
             })

    assert code in [:conflict, :invalid_input]

    assert {:error, %{code: :invalid_input}} =
             Ops.run("scripts.create", c.admin, %{
               project_id: c.prj.id,
               slug: "Bad Slug",
               name: "x"
             })

    assert {:ok, %{scripts: [%{slug: "by-agent"}, %{slug: "welcome"}, %{slug: "x"}], next: nil}} =
             Ops.run("scripts.list", c.viewer, %{project_id: c.prj.id})

    {:ok, _} = deploy(c, c.admin, c.env, version(c, 1))

    assert {:ok, %{slug: "hello"}} =
             Ops.run("scripts.update", c.admin, %{
               project_id: c.prj.id,
               id: "welcome",
               slug: "hello"
             })

    assert [%{script: "hello"}] = handlers(c.env)
  end

  test "script_versions: list, get, diff of files, hooks, capabilities and deps", c do
    v1 =
      version(c, 1,
        files: %{"index.ts" => "a\nb\nc\n", "old.ts" => "x"},
        caps: %{"kv" => "read"},
        deps: %{"nanoid" => %{"version" => "5.1.5"}}
      )

    v2 =
      version(c, 2,
        files: %{"index.ts" => "a\nB\nc\n", "new.ts" => "y"},
        caps: %{"kv" => "write", "events" => ["signup"]},
        hooks: %{"crash.report" => %{}, "feedback.submitted" => %{}},
        deps: %{"nanoid" => %{"version" => "5.1.6"}, "left-pad" => %{"version" => "1.3.0"}}
      )

    assert {:ok, %{versions: [%{number: 2}, %{number: 1}], next: nil}} =
             Ops.run("script_versions.list", c.viewer, %{
               project_id: c.prj.id,
               script_id: "welcome"
             })

    assert {:ok, %{versions: []}} =
             Ops.run("script_versions.list", c.viewer, %{
               project_id: c.prj.id,
               script_id: "welcome",
               status: "failed"
             })

    assert {:ok, %{number: 2, hooks: hooks, bundle_sha256: hex}} =
             Ops.run("script_versions.get", c.viewer, %{
               project_id: c.prj.id,
               id: v2.id,
               wait_ms: 10
             })

    assert Enum.map(hooks, & &1.hook_id) == ["crash.report", "feedback.submitted"]
    assert hex =~ ~r/^[0-9a-f]{64}$/

    assert {:ok, d} =
             Ops.run("script_versions.diff", c.viewer, %{
               project_id: c.prj.id,
               from: v1.id,
               to: v2.id
             })

    assert d.files == [
             %{path: "index.ts", status: "changed", patch: " a\n-b\n+B\n c\n "},
             %{path: "new.ts", status: "added", patch: "-\n+y"},
             %{path: "old.ts", status: "removed", patch: "-x\n+"}
           ]

    assert d.hooks == %{
             added: ["feedback.submitted"],
             removed: ["events.trigger:signup"],
             cached: []
           }

    assert d.capabilities == %{escalation: ["events: signup", "kv: write"], removed: []}

    assert d.deps == [
             %{package: "left-pad", from: nil, to: "1.3.0"},
             %{package: "nanoid", from: "5.1.5", to: "5.1.6"}
           ]

    # the sources of one version, for the editor's side-by-side diff
    assert {:ok, %{id: id, files: %{"index.ts" => "a
b
c
", "old.ts" => "x"}, package_json: nil}} =
             Ops.run("script_versions.files", c.viewer, %{project_id: c.prj.id, id: v1.id})

    assert id == v1.id

    other_prj = Ket.ID.generate("prj")
    assert {:error, %{code: :not_found}} = Store.get_version(other_prj, v1.id)
    assert {:error, %{code: :not_found}} = Store.version_files(other_prj, v1.id)
  end

  test "script_versions.create validates the upload before anything is built", c do
    base = %{project_id: c.prj.id, script_id: "welcome"}

    assert {:error, %{code: :invalid_input, message: m1}} =
             Ops.run(
               "script_versions.create",
               c.admin,
               Map.put(base, :files, %{"main.ts" => "x"})
             )

    assert m1 =~ "entry index.ts is missing"

    assert {:error, %{message: m2}} =
             Ops.run(
               "script_versions.create",
               c.admin,
               Map.put(base, :files, %{"../index.ts" => "x"})
             )

    assert m2 =~ "not a valid source path"

    assert {:error, %{message: m3}} =
             Ops.run(
               "script_versions.create",
               c.admin,
               Map.put(base, :files, %{"index.ts" => String.duplicate("x", 1_100_000)})
             )

    assert m3 =~ "over 1 MB"

    assert {:error, %{message: m4}} =
             Ops.run(
               "script_versions.create",
               c.admin,
               Map.merge(base, %{files: %{"index.ts" => ""}, api_version: "1999-01"})
             )

    assert m4 =~ "api_version"

    assert {:error, %{message: m5}} =
             Ops.run(
               "script_versions.create",
               c.admin,
               Map.merge(base, %{
                 files: %{"index.ts" => ""},
                 package_json: %{"dependencies" => %{"x" => 1}}
               })
             )

    assert m5 =~ "package_json"

    {:ok, ex} =
      Store.create_script(%{
        project_id: c.prj.id,
        slug: "ex",
        name: "Ex",
        runtime: :elixir,
        origin: :cli,
        created_by: c.admin.id
      })

    assert {:error, %{message: m6}} =
             Ops.run("script_versions.create", c.admin, %{
               project_id: c.prj.id,
               script_id: ex.id,
               files: %{"index.ts" => ""}
             })

    assert m6 =~ "invalid file name"

    assert {:error, %{code: :forbidden}} =
             Ops.run(
               "script_versions.create",
               c.viewer,
               Map.put(base, :files, %{"index.ts" => ""})
             )

    assert Repo.aggregate(Version, :count) == 0
  end

  test "the registry source: :none without deployments, and script_handlers.reload re-installs",
       c do
    assert Deployments.fetch(c.env.id) == :none
    {:ok, _} = deploy(c, c.admin, c.env, version(c, 1))

    assert {:ok, %{version: v, hooks: hooks, org_id: org, project_id: prj}} =
             Deployments.fetch(c.env.id)

    assert {org, prj, v} == {c.org.id, c.prj.id, Tenancy.get_environment(c.env.id).config_version}
    assert Map.keys(hooks) == ["crash.report", "events.trigger:signup"]

    :ok =
      Dispatch.install(c.env.id, %{
        version: v + 100,
        project_id: c.prj.id,
        org_id: c.org.id,
        hooks: %{}
      })

    assert handlers(c.env) == []

    # the newer stale registry wins until the store's version passes it: a reload of the same content is a no-op
    assert {:ok, %{hooks: 2}} = Ops.run("script_handlers.reload", c.admin, %{env_id: c.env.id})
  end

  test "the registry's boot load installs every env with a live deployment, then marks it ready",
       c do
    {:ok, _} = deploy(c, c.admin, c.env, version(c, 1))
    # a restarted node: nothing installed, not ready
    :ok = Dispatch.Registry.clear(c.env.id)
    :ok = Dispatch.Registry.set_ready(false)
    on_exit(fn -> Dispatch.Registry.set_ready(true) end)
    assert handlers(c.env) == []
    refute Dispatch.registry_ready?()

    assert Deployments.live_envs() == [c.env.id]
    assert Dispatch.Registry.boot_load() == :ok
    assert [%{script: "welcome"}] = handlers(c.env)
    assert Dispatch.registry_ready?()
  end
end
