defmodule Ket.Ops.ScriptsOpsTest do
  # The script_handlers.*, script_breakers.* and script_dead_letters.* Ops (03 §6.3, §10.2, §18): authz, scoping
  # to the environment, audit. Oban, the dispatcher tables and the registry are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Scripts.{Deployment, Dispatch, Hook, HookCatalog, Store, Version}
  alias Ket.Tenancy.{Member, Membership}
  alias Oban.Job

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug ->
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: slug,
        name: slug,
        kind: :development
      })
    end

    {:ok, dev} = env.("dev")
    {:ok, other} = env.("other")

    member = fn email, role ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    handler = %{
      script: "a",
      script_id: "scr_a",
      priority: 0,
      stable: %{
        deployment_id: "dpl_a",
        version_key: "scv_ok:a",
        scv_id: "scv_a",
        capabilities: []
      }
    }

    :ok =
      Dispatch.install(dev.id, %{
        version: 3,
        project_id: prj.id,
        org_id: org.id,
        hooks: %{"crash.report" => [handler]}
      })

    %{
      org: org,
      prj: prj.id,
      env: dev.id,
      other: other.id,
      admin: member.("a@b.c", "admin"),
      viewer: member.("v@b.c", "viewer")
    }
  end

  defp dead(env, hook_name) do
    Repo.insert!(%Job{
      worker: "Ket.Scripts.Jobs.WebhookReceive",
      queue: "scripts",
      state: "discarded",
      args: %{"env" => env, "name" => hook_name, "body_b64" => Base.encode64("secret body")},
      attempt: 5,
      max_attempts: 5,
      errors: [
        %{"at" => "2026-11-21T00:00:00Z", "attempt" => 5, "error" => String.duplicate("e", 2_000)}
      ],
      discarded_at: DateTime.utc_now()
    })
  end

  test "script_handlers.list shows the env's registry without functions; viewers may read", c do
    assert {:ok, %{version: 3, hooks: [%{hook: "crash.report", handlers: [h]}]}} =
             Ops.run("script_handlers.list", c.viewer, %{env_id: c.env})

    assert %{script: "a", stable: %{deployment_id: "dpl_a"}, prefilter: false} = h

    assert {:ok, %{version: nil, hooks: []}} =
             Ops.run("script_handlers.list", c.admin, %{env_id: c.other})
  end

  test "script_breakers.list / reset and script_handlers.stats, scoped to the env", c do
    for _ <- 1..5, do: Dispatch.Breaker.record({"dpl_a", "crash.report"}, :error)
    Dispatch.Stats.record(c.env, "crash.report", "dpl_a", :error, 10)

    assert {:ok, %{breakers: [%{deployment_id: "dpl_a", hook: "crash.report", nodes: nodes}]}} =
             Ops.run("script_breakers.list", c.viewer, %{env_id: c.env})

    assert %{state: :open} = nodes[node()]

    assert {:ok, %{hooks: %{"crash.report" => %{counts: %{error: 1}}}}} =
             Ops.run("script_handlers.stats", c.viewer, %{env_id: c.env})

    params = %{env_id: c.env, deployment_id: "dpl_a", hook: "crash.report"}
    assert {:error, %{code: :forbidden}} = Ops.run("script_breakers.reset", c.viewer, params)
    assert {:ok, %{nodes: [_]}} = Ops.run("script_breakers.reset", c.admin, params)
    assert %{state: :closed} = Dispatch.Breaker.state({"dpl_a", "crash.report"})
    assert Repo.exists?(from a in Entry, where: a.op == "script_breakers.reset")

    # the other environment has no such handler
    assert {:error, %{code: :not_found}} =
             Ops.run("script_breakers.reset", c.admin, %{params | env_id: c.other})

    assert {:ok, %{breakers: []}} = Ops.run("script_breakers.list", c.admin, %{env_id: c.other})
  end

  test "script_handlers.reload re-reads the deployments: none here, so the handlers go", c do
    assert [_] = Dispatch.handlers(c.env, "crash.report")

    assert {:ok, %{version: nil, hooks: 0}} =
             Ops.run("script_handlers.reload", c.admin, %{env_id: c.env})

    assert [] = Dispatch.handlers(c.env, "crash.report")

    assert {:error, %{code: :forbidden}} =
             Ops.run("script_handlers.reload", c.viewer, %{env_id: c.env})
  end

  test "script_dead_letters: list (no payload), retry, discard; another env's are not found", c do
    j1 = dead(c.env, "stripe")
    j2 = dead(c.env, "github")
    theirs = dead(c.other, "stripe")

    assert {:ok, %{dead_letters: [d2, d1], next: nil}} =
             Ops.run("script_dead_letters.list", c.admin, %{env_id: c.env})

    assert {d1.id, d2.id} == {j1.id, j2.id}
    assert %{hook: "webhooks.receive:stripe", attempts: 5, errors: [%{error: e}]} = d1
    assert String.length(e) == 1024
    refute inspect([d1, d2]) =~ Base.encode64("secret body")

    assert {:ok, %{dead_letters: [%{id: id}], next: next}} =
             Ops.run("script_dead_letters.list", c.admin, %{env_id: c.env, limit: 1})

    assert id == j2.id and next == j2.id

    first = j1.id

    assert {:ok, %{dead_letters: [%{id: ^first}]}} =
             Ops.run("script_dead_letters.list", c.admin, %{env_id: c.env, before: next})

    assert {:error, %{code: :forbidden}} =
             Ops.run("script_dead_letters.list", c.viewer, %{env_id: c.env})

    assert {:error, %{code: :not_found}} =
             Ops.run("script_dead_letters.retry", c.admin, %{env_id: c.env, id: theirs.id})

    assert {:ok, %{state: "available"}} =
             Ops.run("script_dead_letters.retry", c.admin, %{env_id: c.env, id: j1.id})

    assert %Job{state: "available", attempt: 0} = Repo.get!(Job, j1.id)

    test = self()

    :telemetry.attach(
      "dl-test",
      [:ket, :scripts, :dead_letter],
      fn _, _, m, _ -> send(test, {:dl, m}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("dl-test") end)

    assert %Job{state: "discarded"} = Repo.get!(Job, j2.id)

    assert {:ok, %{state: "deleted"}} =
             Ops.run("script_dead_letters.discard", c.admin, %{env_id: c.env, id: j2.id})

    assert Repo.get(Job, j2.id) == nil
    assert %Job{state: "discarded"} = Repo.get!(Job, theirs.id)
    assert_received {:dl, %{action: :discarded, hook: "webhooks.receive:github", job_id: jid}}
    assert jid == j2.id

    # a retried (no longer discarded) job is not a dead letter
    assert {:error, %{code: :not_found}} =
             Ops.run("script_dead_letters.discard", c.admin, %{env_id: c.env, id: j1.id})

    assert {:ok, %{confirm: :destructive}} = Ops.fetch("script_dead_letters.discard")
  end

  test "scripts.hooks_catalog lists every catalog family and, on request, what live deployments register",
       c do
    assert {:ok, %{hooks: hooks} = out} =
             Ops.run("scripts.hooks_catalog", c.viewer, %{project_id: c.prj})

    refute Map.has_key?(out, :registered)
    assert Enum.map(hooks, & &1.id) == Enum.map(HookCatalog.families(), & &1.id)
    assert %{area: "computed", cacheable: true} = Enum.find(hooks, &(&1.id == "computed.compute"))
    assert %{background: nil} = Enum.find(hooks, &(&1.id == "insights.transform"))

    assert %{background: %{default_timeout_ms: 5000, durable_max_timeout_ms: 900_000}} =
             Enum.find(hooks, &(&1.id == "crash.report"))

    {:ok, s} =
      Store.create_script(%{
        project_id: c.prj,
        slug: "signup-mail",
        name: "Signup mail",
        runtime: :js,
        origin: :dashboard,
        created_by: "mem_test"
      })

    v =
      Repo.insert!(%Version{
        script_id: s.id,
        project_id: c.prj,
        number: 4,
        status: :ready,
        api_version: "2026-11",
        compat_date: "2026-11-01",
        bundle_sha256: :crypto.hash(:sha256, "b"),
        source_sha256: :crypto.hash(:sha256, "s"),
        manifest: %{},
        deps: %{},
        created_by: "mem_test"
      })

    for id <- ["events.trigger.background:signup", "crash.report"],
        do: Repo.insert!(%Hook{script_version_id: v.id, hook_id: id, timeout_ms: 5000})

    for {env, status} <- [{c.env, :active}, {c.other, :superseded}],
        do:
          Repo.insert!(%Deployment{
            env_id: env,
            script_id: s.id,
            script_version_id: v.id,
            track: :stable,
            status: status,
            created_by: "mem_test"
          })

    assert {:ok, %{registered: rows}} =
             Ops.run("scripts.hooks_catalog", c.viewer, %{project_id: c.prj, registered: true})

    env = c.env

    assert [
             %{hook: "crash.report", key: nil, variant: "sync"},
             %{
               hook: "events.trigger.background:signup",
               family: "events.trigger",
               variant: "background",
               key: "signup",
               env_id: ^env,
               script: "signup-mail",
               version: 4,
               track: "stable"
             }
           ] = rows

    assert {:ok, %{registered: [%{key: "signup"}]}} =
             Ops.run("scripts.hooks_catalog", c.viewer, %{
               project_id: c.prj,
               q: "signup",
               registered: true
             })
  end
end
