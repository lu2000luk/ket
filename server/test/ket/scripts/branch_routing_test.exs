defmodule Ket.Scripts.BranchRoutingTest do
  # Branch flags and branch-aware dispatch (R-15, 03 §21.7, roadmap #160): the routing fixture table (pure), then
  # flags → branch deployments → dispatch through the Ops on both app DBs. Builds run Ket.Test.FakeBuilder. The
  # handler registry and the flag snapshot are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Flags.Snapshot
  alias Ket.Scripts.{BranchRouting, Deployment, DeployRequest, Dispatch, Script}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  # --- the routing fixture table (03 §21.7) --------------------------------------------------------------------

  defp f(key, priority, scope),
    do: %{
      key: key,
      value_type: :branch,
      enabled: true,
      archived_at: nil,
      branch_priority: priority,
      branch_scope: scope
    }

  test "specificity, then priority; globs; .background twins" do
    flags = [
      f("glob", 1, ["*"]),
      f("glob-hook", 2, ["*#events.trigger:signup"]),
      f("script", 9, ["checkout"]),
      f("script-hookglob", 3, ["checkout#http.route:*"]),
      f("exact", 50, ["checkout#events.trigger:signup", "pricing"]),
      f("pricing-glob", 0, ["pricing-*"])
    ]

    # {slug, hook, candidates in order}
    table = [
      {"checkout", "events.trigger:signup", ["exact", "script", "glob-hook", "glob"]},
      {"checkout", "events.trigger.background:signup", ["exact", "script", "glob-hook", "glob"]},
      {"checkout", "http.route:GET /x", ["script-hookglob", "script", "glob"]},
      {"checkout", "crash.report", ["script", "glob"]},
      {"pricing", "crash.report", ["exact", "glob"]},
      {"pricing-a", "events.trigger:signup", ["glob-hook", "pricing-glob", "glob"]},
      {"other", "crash.report", ["glob"]}
    ]

    for {slug, hook, want} <- table,
        do: assert(BranchRouting.candidates(flags, slug, hook) == want, "#{slug} #{hook}")

    assert BranchRouting.candidates([f("x", 1, ["a-*-z#*.report"])], "a-mid-z", "crash.report") ==
             ["x"]

    assert BranchRouting.candidates([f("x", 1, ["a-*-z"])], "a-z", "crash.report") == []
  end

  test "pick: per-script overrides, missing scripts fall through, a branch without the hook runs nothing" do
    h = fn b -> %{script: "checkout", branch: b} end

    e = %{
      flags: ["first", "second"],
      branches: %{"feature" => h.("feature"), "exp" => h.("exp"), "nohook" => :none}
    }

    table = [
      # {first's value, second's value, picked}
      {"feature", "exp", h.("feature")},
      {nil, "exp", h.("exp")},
      {"missing", "exp", h.("exp")},
      {"missing", nil, nil},
      {%{"base" => "missing", "scripts" => %{"checkout" => "exp"}}, nil, h.("exp")},
      {%{"base" => "feature", "scripts" => %{"pricing" => "exp"}}, nil, h.("feature")},
      {%{"base" => nil, "scripts" => %{"pricing" => "exp"}}, "feature", h.("feature")},
      {"nohook", "feature", :none},
      {:unset, "exp", h.("exp")}
    ]

    for {a, b, want} <- table do
      values = if a == :unset, do: %{"second" => b}, else: %{"first" => a, "second" => b}
      assert BranchRouting.pick(e, "checkout", values) == want, inspect({a, b})
    end

    # only the flags up to the deciding one log exposures; none decided: all were consulted
    assert BranchRouting.consulted(e, "checkout", %{"first" => "feature", "second" => "exp"}) ==
             ["first"]

    assert BranchRouting.consulted(e, "checkout", %{"first" => "missing", "second" => "exp"}) ==
             ["first", "second"]

    assert BranchRouting.consulted(e, "checkout", %{"first" => "nohook"}) == ["first"]
    assert BranchRouting.consulted(e, "checkout", %{}) == ["first", "second"]

    assert BranchRouting.glob?("*", "") and BranchRouting.glob?("a*b*c", "aXbYc")
    refute BranchRouting.glob?("ab*b", "ab") or BranchRouting.glob?("a*c", "ab")
  end

  # --- end to end ----------------------------------------------------------------------------------------------

  setup do
    root = Path.join(System.tmp_dir!(), "ket-branch-#{System.unique_integer([:positive])}")
    Application.put_env(:ket, Ket.Storage, root: root)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, dev_env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "dev",
        kind: :development
      })

    member = fn email, org_role, project_role ->
      m = Repo.insert!(%Member{email: email, name: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: org_role})

      if project_role,
        do: Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: project_role})

      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    %{
      prj: prj,
      env: dev_env,
      admin: member.("admin@b.c", "admin", nil),
      dev: member.("dev@b.c", "member", "developer")
    }
  end

  defp member_without_grant(c) do
    m = Repo.insert!(%Member{email: "outsider@b.c", name: "outsider"})
    Repo.insert!(%Membership{org_id: c.prj.org_id, member_id: m.id, role: "member"})
    m
  end

  defp commit(c, branch, files),
    do:
      Ops.run("git_commits.create", c.admin, %{
        project_id: c.prj.id,
        branch: branch,
        message: "change",
        files: files
      })

  defp src(slug, text), do: %{path: "scripts/#{slug}/index.ts", content: text}

  defp branch_rows(env),
    do:
      Repo.all(
        from(d in Deployment,
          where: d.env_id == ^env.id and d.branch != "" and d.status in ^Deployment.live()
        )
      )

  defp create_flag(c, key, priority, variants) do
    Ops.run("flags.create", c.admin, %{
      project_id: c.prj.id,
      key: key,
      name: key,
      value_type: "branch",
      branch_scope: ["checkout"],
      branch_priority: priority,
      variants: variants
    })
  end

  defp serve(c, actor, key, variant) do
    with {:ok, _} <-
           Ops.run("flags.update", actor, %{
             env_id: c.env.id,
             key: key,
             default_serve: %{"variant" => variant}
           }),
         do: Ops.run("flags.toggle", actor, %{env_id: c.env.id, key: key, enabled: true})
  end

  # the handler `user` gets for crash.report, after the flag snapshot caught up with the writes
  defp handler(c, user) do
    Snapshot.recheck()
    [h] = Dispatch.resolve(c.env.id, "crash.report", user: user, script: "checkout")
    h.stable.deployment_id
  end

  test "a branch flag routes its scope to branch deployments; off falls back to the env set", c do
    {:ok, _} = commit(c, "env/dev", [src("checkout", "// v1\n"), src("pricing", "// p1\n")])
    {:ok, _} = commit(c, "feature", [src("checkout", "// v2\n"), src("pricing", "// p2\n")])

    [env_set] =
      Repo.all(
        from(d in Deployment,
          join: s in Script,
          on: s.id == d.script_id,
          where: d.env_id == ^c.env.id and d.branch == "" and s.slug == "checkout",
          select: d.id
        )
      )

    assert {:ok, %{client_visible: false, branch_priority: 10, branch_scope: ["checkout"]}} =
             create_flag(c, "new-checkout", 10, [
               %{key: "off", value: nil},
               %{key: "on", value: "feature"}
             ])

    # unique priority per project
    assert {:error, %{code: :invalid_input}} =
             create_flag(c, "other", 10, [%{key: "off", value: nil}])

    # routing is a deploy: flags:write alone is not enough
    narrowed = %{c.dev | scopes: ["flags:read", "flags:write"]}

    assert {:error, %{code: :forbidden, details: %{permission: "scripts:deploy"}}} =
             serve(c, narrowed, "new-checkout", "on")

    assert branch_rows(c.env) == []

    # a scheduled change or rollout step (the system, on behalf of its creator) needs the creator's scripts:deploy
    outsider = member_without_grant(c)
    sys = %Actor{kind: :system, id: "system", org_id: c.prj.org_id, on_behalf_of: outsider.id}

    assert {:error, %{code: :forbidden, details: %{permission: "scripts:deploy"}}} =
             Ket.Flags.Store.patch(
               c.env.id,
               "new-checkout",
               %{enabled: true, default_serve: %{"variant" => "on"}},
               sys
             )

    assert branch_rows(c.env) == []

    assert {:ok, %{enabled: true}} = serve(c, c.dev, "new-checkout", "on")

    # only the scoped script gets a branch deployment, and dispatch routes to it
    assert [%Deployment{branch: "feature", track: :stable} = b] = branch_rows(c.env)
    assert Repo.get!(Script, b.script_id).slug == "checkout"
    assert handler(c, "u1") == b.id
    assert handler(c, nil) == b.id
    assert %{} = Dispatch.installed(c.env.id)

    # a push to the routed branch redeploys it there
    {:ok, %{messages: msgs}} = commit(c, "feature", [src("checkout", "// v3\n")])
    assert "deployed scripts/checkout from feature in dev" in msgs
    assert [b2] = branch_rows(c.env)
    refute b2.id == b.id
    assert handler(c, "u1") == b2.id

    # the kill switch ends the routing: the env set serves again
    assert {:ok, _} =
             Ops.run("flags.toggle", c.dev, %{
               env_id: c.env.id,
               key: "new-checkout",
               enabled: false
             })

    assert branch_rows(c.env) == []
    assert handler(c, "u1") == env_set

    # deleting a routed branch is allowed: its deployments end, the env set serves
    assert {:ok, _} = serve(c, c.dev, "new-checkout", "on")
    assert [_] = branch_rows(c.env)

    assert {:ok, _} =
             Ops.run("git_branches.delete", c.admin, %{project_id: c.prj.id, name: "feature"})

    assert branch_rows(c.env) == []
    assert handler(c, "u1") == env_set
  end

  test "a protected env: routing waits for a deploy request a second member approves", c do
    {:ok, _} = commit(c, "env/dev", [src("checkout", "// v1\n")])
    {:ok, _} = commit(c, "feature", [src("checkout", "// v2\n")])

    assert {:ok, _} =
             Ops.run("environments.protection_update", c.admin, %{
               env_id: c.env.id,
               require_approval: ["scripts:deploy"]
             })

    {:ok, _} =
      create_flag(c, "route", 1, [%{key: "off", value: nil}, %{key: "on", value: "feature"}])

    assert {:ok, _} = serve(c, c.dev, "route", "on")
    assert branch_rows(c.env) == []

    assert [
             %DeployRequest{
               status: :pending,
               source: :flag,
               branch: "ket/branches",
               changes: [ch]
             } = dpr
           ] =
             Repo.all(
               from(d in DeployRequest, where: d.env_id == ^c.env.id and d.status == :pending)
             )

    assert %{"op" => "deploy", "slug" => "checkout", "branch" => "feature"} = ch

    assert {:ok, %{status: :applied}} =
             Ops.run("deploy_requests.approve", c.admin, %{env_id: c.env.id, id: dpr.id})

    assert [%Deployment{branch: "feature"} = b] = branch_rows(c.env)
    assert handler(c, "u1") == b.id
  end
end
