defmodule Ket.Scripts.GitDeployTest do
  # Env branches, deploys through git, deploy requests and branch builds (03 §21.4, R-18, roadmap #159), through the
  # Ops on both app DBs. Builds run Ket.Test.FakeBuilder (test config); one test runs the real esbuild. The handler
  # registry is node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Git.{Object, RefLog, Store}
  alias Ket.Ops.Environments.ProtectionUpdate
  alias Ket.Scripts.{Bundles, Deployment, DeployRequest, DeployRequests, Dispatch, GitDeploy}
  alias Ket.Scripts.{Script, Version}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    root = Path.join(System.tmp_dir!(), "ket-gitdpl-#{System.unique_integer([:positive])}")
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

    member = fn email, org_role, project_role ->
      m = Repo.insert!(%Member{email: email, name: String.split(email, "@") |> hd()})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: org_role})

      if project_role,
        do: Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: project_role})

      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    dev = member.("dev@b.c", "member", "developer")

    %{
      org: org,
      prj: prj,
      dev_env: env.("dev", :development),
      prod: env.("production", :production),
      admin: member.("admin@b.c", "admin", nil),
      dev: dev,
      dev2: member.("dev2@b.c", "member", "developer"),
      # scripts:write without scripts:deploy (a narrowed token)
      writer: %{dev | scopes: ["scripts:read", "scripts:write"]}
    }
  end

  # --- helpers -----------------------------------------------------------------------------------------------

  defp commit(c, actor, branch, files, extra \\ %{}) do
    Ops.run(
      "git_commits.create",
      actor,
      Map.merge(%{project_id: c.prj.id, branch: branch, message: "change", files: files}, extra)
    )
  end

  defp src(slug, text), do: %{path: "scripts/#{slug}/index.ts", content: text}
  defp drop(slug), do: %{path: "scripts/#{slug}", delete: true}
  defp repo(c), do: Store.get_repo(c.prj.id)
  defp ref(c, name), do: Store.ref(repo(c), name)
  defp head(c, env), do: ref(c, GitDeploy.env_ref(env.slug)).sha
  defp deployed(c, env), do: ref(c, GitDeploy.deployed_ref(env.slug)).sha

  defp live(env) do
    Repo.all(
      from(d in Deployment,
        where: d.env_id == ^env.id and d.status in ^Deployment.live(),
        order_by: [d.track]
      )
    )
  end

  defp script(c, slug), do: Repo.get_by!(Script, project_id: c.prj.id, slug: slug)

  # the invariant of 03 §21.1: refs/ket/deployed/<env> carries exactly the live set
  defp assert_deployed_is_live(c, env) do
    assert GitDeploy.dirs(c.prj.id, deployed(c, env)) == GitDeploy.live_dirs(env.id)
  end

  defp protect(c, env) do
    assert {:ok, %{require_approval: ["scripts:deploy"]}} =
             Ops.run("environments.protection_update", c.admin, %{
               env_id: env.id,
               require_approval: ["scripts:deploy"]
             })
  end

  # what the updates did, without the build progress lines
  defp fx(msgs), do: Enum.reject(msgs, &String.starts_with?(&1, "building "))

  defp versions(c),
    do: Repo.aggregate(from(v in Version, where: v.project_id == ^c.prj.id), :count)

  # --- synthesis ---------------------------------------------------------------------------------------------

  test "the repository is synthesized from the current deployments; env refs follow the environments",
       c do
    {:ok, s} =
      Ket.Scripts.Store.create_script(%{
        project_id: c.prj.id,
        slug: "welcome",
        name: "Welcome",
        runtime: :js,
        origin: :dashboard,
        created_by: c.admin.id
      })

    # a version from before git (no tree_sha): its tree is written from the stored sources
    {:ok, src_sha} = Bundles.put(:source, Bundles.encode_source(%{"index.ts" => "// v1\n"}, nil))

    v =
      Repo.insert!(%Version{
        script_id: s.id,
        project_id: c.prj.id,
        number: 1,
        status: :ready,
        api_version: "2026-11",
        compat_date: "2026-11-01",
        bundle_sha256: :crypto.hash(:sha256, "b"),
        source_sha256: src_sha,
        manifest: %{"hooks" => [], "capabilities" => %{}},
        created_by: c.admin.id
      })

    Repo.insert!(%Deployment{
      env_id: c.prod.id,
      script_id: s.id,
      script_version_id: v.id,
      track: :stable,
      status: :active,
      granted_caps: %{},
      created_by: c.admin.id
    })

    assert Store.get_repo(c.prj.id) == nil
    repo = GitDeploy.repo(c.prj.id)

    names = Enum.map(Store.refs(repo), & &1.name)

    assert names == [
             "refs/heads/env/dev",
             "refs/heads/env/production",
             "refs/heads/main",
             "refs/ket/deployed/dev",
             "refs/ket/deployed/production"
           ]

    {:ok, tree} = GitDeploy.write_dir(c.prj.id, %{"index.ts" => "// v1\n"}, nil)
    assert Repo.get!(Version, v.id).tree_sha == tree
    assert GitDeploy.dirs(c.prj.id, head(c, c.prod)) == %{"welcome" => tree}
    assert deployed(c, c.prod) == head(c, c.prod)
    assert ref(c, "refs/heads/main").sha == head(c, c.prod)
    assert GitDeploy.dirs(c.prj.id, head(c, c.dev_env)) == %{}
    assert_deployed_is_live(c, c.prod)

    # a clone sees the source as files
    assert {:ok, %{content: "// v1\n"}} =
             Ops.run("git_blobs.get", c.dev, %{
               project_id: c.prj.id,
               ref: "env/production",
               path: "scripts/welcome/index.ts"
             })

    # a new environment gets its refs on the next use, a deleted one loses them
    {:ok, staging} =
      Tenancy.create_environment(%{
        project_id: c.prj.id,
        slug: "staging",
        name: "S",
        kind: :staging
      })

    {:ok, _} = Tenancy.delete_environment(c.dev_env)
    repo = GitDeploy.repo(c.prj.id)
    names = Enum.map(Store.refs(repo), & &1.name)
    assert "refs/heads/env/staging" in names and "refs/ket/deployed/staging" in names
    refute "refs/heads/env/dev" in names or "refs/ket/deployed/dev" in names
    assert ref(c, "refs/heads/env/staging").sha == deployed(c, staging)

    # git_repos.get reports each env's branch status
    assert {:ok, %{envs: envs}} = Ops.run("git_repos.get", c.dev, %{project_id: c.prj.id})

    assert [
             %{slug: "production", ahead: 0, protected: false, pending_request_id: nil},
             %{slug: "staging"}
           ] =
             envs
  end

  # --- branch builds -----------------------------------------------------------------------------------------

  test "free-branch pushes build versions deduped by tree sha; a failed build refuses the ref",
       c do
    before = versions(c)

    assert {:ok, %{messages: ["building scripts/hello ... ok"], deploy_request_id: nil}} =
             commit(c, c.dev, "feature", [
               src("hello", "// hooks: crash.report\n"),
               %{path: "scripts/hello/script.json", content: ~s({"name":"Hello there"})},
               %{path: "scripts/hello/README.md", content: "ignored\n"}
             ])

    assert %Script{origin: :git, name: "Hello there"} = s = script(c, "hello")

    assert [%Version{status: :ready, tree_sha: tree, git_sha: git_sha} = v] =
             Repo.all(from(v in Version, where: v.script_id == ^s.id))

    assert git_sha == Object.hex(ref(c, "refs/heads/feature").sha)
    assert String.starts_with?(v.message, "git ")
    assert GitDeploy.dirs(c.prj.id, ref(c, "refs/heads/feature").sha) == %{"hello" => tree}
    assert versions(c) == before + 1

    # the same directory on another branch (and a commit touching other paths) builds nothing
    assert {:ok, %{messages: []}} =
             commit(c, c.dev, "other", [
               src("hello", "// hooks: crash.report\n"),
               %{path: "scripts/hello/script.json", content: ~s({"name":"Hello there"})},
               %{path: "scripts/hello/README.md", content: "ignored\n"}
             ])

    assert {:ok, %{messages: []}} =
             commit(c, c.dev, "feature", [%{path: "notes.md", content: "x"}])

    assert versions(c) == before + 1

    # nothing is deployed by a free branch
    assert live(c.dev_env) == []

    # a failed build: the ref does not move, the diagnostic names the dir
    head_before = ref(c, "refs/heads/feature").sha

    assert {:error, %{code: :conflict, message: "build failed: scripts/bad: boom"}} =
             commit(c, c.dev, "feature", [src("bad", "// fail: boom\n")])

    assert ref(c, "refs/heads/feature").sha == head_before

    assert %Version{status: :failed} =
             Repo.one(
               from(v in Version,
                 join: s in Script,
                 on: s.id == v.script_id,
                 where: s.slug == "bad"
               )
             )

    # a retry rebuilds (a failed build is not reused)
    assert {:error, _} = commit(c, c.dev, "feature", [src("bad", "// fail: boom\n")])
    assert Repo.aggregate(from(v in Version, where: v.status == :failed), :count) == 2

    # an Elixir script cannot be built from git yet: refused like a build failure
    assert {:error, %{message: "build failed: scripts/ex: " <> _}} =
             commit(c, c.dev, "feature", [
               src("ex", "x"),
               %{path: "scripts/ex/script.json", content: ~s({"runtime":"elixir"})}
             ])

    # a directory that is not a slug
    assert {:error, %{message: "scripts/Bad Name: " <> _}} =
             commit(c, c.dev, "feature", [%{path: "scripts/Bad Name/index.ts", content: "x"}])
  end

  # --- env branch deploys ------------------------------------------------------------------------------------

  test "a push to env/<env> deploys the diff; a removed dir ends; the deployed ref follows", c do
    assert {:ok, %{messages: msgs, deploy_request_id: nil}} =
             commit(c, c.dev, "env/dev", [src("a", "// a1\n"), src("b", "// b1\n")])

    assert "deployed scripts/a in dev" in msgs and "deployed scripts/b in dev" in msgs
    assert [%{track: :stable, status: :active}, %{track: :stable}] = live(c.dev_env)
    assert deployed(c, c.dev_env) == head(c, c.dev_env)
    assert_deployed_is_live(c, c.dev_env)

    assert [%{script: "a"}, %{script: "b"}] =
             Enum.sort_by(Dispatch.handlers(c.dev_env.id, "crash.report"), & &1.script)

    # the ref log names the deployments
    log =
      Repo.one(
        from(l in RefLog,
          where: l.name == "refs/heads/env/dev" and l.via == :api,
          order_by: [desc: l.inserted_at],
          limit: 1
        )
      )

    assert length(log.deployment_ids) == 2

    # change a, remove b
    assert {:ok, %{messages: msgs}} =
             commit(c, c.dev, "env/dev", [src("a", "// a2\n"), drop("b")])

    assert Enum.sort(fx(msgs)) == ["deployed scripts/a in dev", "ended scripts/b in dev"]
    assert [%{script_id: aid}] = live(c.dev_env)
    assert aid == script(c, "a").id
    assert deployed(c, c.dev_env) == head(c, c.dev_env)
    assert_deployed_is_live(c, c.dev_env)

    # a commit that changes no script still moves the deployed ref (nothing to deploy)
    assert {:ok, %{messages: []}} =
             commit(c, c.dev, "env/dev", [%{path: "README.md", content: "x"}])

    assert deployed(c, c.dev_env) == head(c, c.dev_env)

    # env branches: no delete, no create, no non-fast-forward
    assert {:error, %{message: "env branches are deleted with their environment"}} =
             Ops.run("git_branches.delete", c.admin, %{project_id: c.prj.id, name: "env/dev"})

    assert {:error, %{message: "env branches are created with their environment"}} =
             Ops.run("git_branches.create", c.admin, %{
               project_id: c.prj.id,
               name: "env/nope",
               from: "env/dev"
             })

    old = Object.hex(head(c, c.dev_env))
    {:ok, %{commit: %{sha: other}}} = commit(c, c.dev, "side", [src("z", "z\n")])

    assert {:ok, %{refs: [%{status: "ng", reason: "non-fast-forward"}]}} =
             Ops.run("git_refs.update", c.admin, %{
               project_id: c.prj.id,
               force: true,
               refs: [%{name: "refs/heads/env/dev", old: old, new: other}]
             })

    # refs/ket/* stays Ket's
    assert {:ok, %{refs: [%{status: "ng", reason: "refs/ket/* is managed by Ket"}]}} =
             Ops.run("git_refs.update", c.admin, %{
               project_id: c.prj.id,
               refs: [%{name: "refs/ket/deployed/dev", new: other}]
             })
  end

  test "-o ket.canary deploys changes as a canary with auto-steps; a stable push ends it", c do
    {:ok, _} = commit(c, c.dev, "env/dev", [src("a", "// a1\n")])

    assert {:ok, %{messages: msgs}} =
             commit(c, c.dev, "env/dev", [src("a", "// a2\n")], %{canary: 10})

    assert fx(msgs) == ["deployed scripts/a in dev (canary 10 %)"]

    assert [
             %{track: :canary, rollout_bp: 1_000, auto_rollback: %{"steps" => [25, 50, 100]}},
             %{track: :stable}
           ] =
             Enum.sort_by(live(c.dev_env), &(&1.track != :canary))

    # the deployed tree is the canary's (the live set counts the canary)
    assert deployed(c, c.dev_env) == head(c, c.dev_env)
    assert_deployed_is_live(c, c.dev_env)

    # the same through git_refs.update push options
    {:ok, %{commit: %{sha: c3}}} =
      commit(c, c.dev, "work", [src("a", "// a3\n")], %{from: "env/dev"})

    assert {:ok,
            %{refs: [%{status: "ok", messages: ["deployed scripts/a in dev (canary 60 %)"]}]}} =
             Ops.run("git_refs.update", c.dev, %{
               project_id: c.prj.id,
               refs: [%{name: "refs/heads/env/dev", new: c3}],
               options: %{canary: 60}
             })

    assert [%{rollout_bp: 6_000, auto_rollback: %{"steps" => [100]}}] =
             Enum.filter(live(c.dev_env), &(&1.track == :canary))

    # a canary ended outside git (rollback) is a new commit back to the stable tree
    assert {:ok, %{ready: true}} =
             Ops.run("scripts.rollback", c.dev, %{
               env_id: c.dev_env.id,
               script_id: "a",
               track: "canary"
             })

    assert [%{track: :stable}] = live(c.dev_env)
    assert deployed(c, c.dev_env) == head(c, c.dev_env)
    assert_deployed_is_live(c, c.dev_env)

    # a canary again, then a plain push of a new tree: stable deploy, the canary ends
    {:ok, _} = commit(c, c.dev, "env/dev", [src("a", "// a4\n")], %{canary: 5})
    {:ok, %{messages: msgs}} = commit(c, c.dev, "env/dev", [src("a", "// a5\n")])
    assert Enum.sort(fx(msgs)) == ["deployed scripts/a in dev", "ended scripts/a in dev"]
    assert [%{track: :stable}] = live(c.dev_env)
    assert_deployed_is_live(c, c.dev_env)
  end

  # --- deploy requests ---------------------------------------------------------------------------------------

  test "a protected env: the push is accepted as a pending request a second member approves", c do
    {:ok, _} = commit(c, c.admin, "env/production", [src("a", "// a1\n")])
    protect(c, c.prod)
    live_before = live(c.prod)
    deployed_before = deployed(c, c.prod)

    assert {:ok, %{deploy_request_id: dpr_id, messages: msgs}} =
             commit(c, c.dev, "env/production", [src("a", "// a2\n"), src("n", "// n1\n")], %{
               message: "ship it"
             })

    [why, waits] = fx(msgs)

    assert why == "production requires approval for deploys"

    assert waits =~
             ~r{^deploy to production waits for approval: .*/acme/app/environments/production/deploy-requests/dpr_}

    # nothing went live; the branch is ahead of the deployed ref
    assert live(c.prod) == live_before
    assert deployed(c, c.prod) == deployed_before
    refute head(c, c.prod) == deployed_before

    assert {:ok, %{envs: envs}} = Ops.run("git_repos.get", c.dev, %{project_id: c.prj.id})

    assert %{ahead: 1, protected: true, pending_request_id: ^dpr_id} =
             Enum.find(envs, &(&1.slug == "production"))

    assert {:ok,
            %{deploy_requests: [%{id: ^dpr_id, status: :pending, source: :api, changes: changes}]}} =
             Ops.run("deploy_requests.list", c.dev, %{project_id: c.prj.id, status: "pending"})

    assert Enum.map(changes, &{&1["slug"], &1["op"]}) |> Enum.sort() == [
             {"a", "deploy"},
             {"n", "deploy"}
           ]

    # the requester cannot approve, nor can a key
    assert {:error, %{code: :forbidden}} =
             Ops.run("deploy_requests.approve", c.dev, %{env_id: c.prod.id, id: dpr_id})

    assert {:error, %{code: :forbidden}} =
             Ops.run("deploy_requests.approve", %{c.dev2 | key_id: "key_1"}, %{
               env_id: c.prod.id,
               id: dpr_id
             })

    # a second member applies it
    assert {:ok, %{status: :applied, decided_by: by}} =
             Ops.run("deploy_requests.approve", c.dev2, %{env_id: c.prod.id, id: dpr_id})

    assert by == c.dev2.id
    assert [_, _] = rows = live(c.prod)

    assert Enum.all?(
             rows,
             &(&1.created_by == c.dev.id and &1.approved_by == c.dev2.id and
                 &1.reason == "ship it")
           )

    assert deployed(c, c.prod) == head(c, c.prod)
    assert_deployed_is_live(c, c.prod)

    assert {:error, %{code: :conflict}} =
             Ops.run("deploy_requests.approve", c.admin, %{env_id: c.prod.id, id: dpr_id})

    # a newer push supersedes the pending one; reject changes nothing live
    {:ok, %{deploy_request_id: r1}} = commit(c, c.dev, "env/production", [src("a", "// a3\n")])
    {:ok, %{deploy_request_id: r2}} = commit(c, c.dev, "env/production", [src("a", "// a4\n")])
    assert %DeployRequest{status: :superseded} = Repo.get!(DeployRequest, r1)
    live_now = live(c.prod)

    assert {:ok, %{status: :rejected, reason: "not now"}} =
             Ops.run("deploy_requests.reject", c.admin, %{
               env_id: c.prod.id,
               id: r2,
               reason: "not now"
             })

    assert live(c.prod) == live_now
    assert_deployed_is_live(c, c.prod)

    # a dashboard deploy to the protected env is the same request
    v = Repo.one(from(v in Version, where: v.script_id == ^script(c, "a").id and v.number == 1))

    assert {:ok,
            %{
              deployment: nil,
              ready: false,
              deploy_request: %{id: r3, source: :dashboard, changes: cs}
            }} =
             Ops.run("scripts.deploy", c.dev, %{
               env_id: c.prod.id,
               script_id: "a",
               version_id: v.id
             })

    # the request carries the whole diff of the env branch against the live set (the rejected a4 is replaced)
    assert [%{"slug" => "a", "version" => vid}] = cs
    assert vid == v.id
    assert live(c.prod) == live_now

    assert {:ok, %{status: :applied}} =
             Ops.run("deploy_requests.approve", c.admin, %{env_id: c.prod.id, id: r3})

    assert Enum.any?(live(c.prod), &(&1.script_version_id == v.id))
    assert deployed(c, c.prod) == head(c, c.prod)
    assert_deployed_is_live(c, c.prod)

    # the requester may withdraw their own request
    {:ok, %{deploy_request_id: r4}} = commit(c, c.dev, "env/production", [src("a", "// a5\n")])

    assert {:ok, %{status: :rejected, reason: "withdrawn"}} =
             Ops.run("deploy_requests.reject", c.dev, %{env_id: c.prod.id, id: r4})

    assert {:ok, %{id: ^r4}} =
             Ops.run("deploy_requests.get", c.dev, %{project_id: c.prj.id, id: r4})
  end

  test "new capabilities without scripts:grant, or no scripts:deploy, become requests", c do
    # a developer has no scripts:grant: a script asking for kv waits
    assert {:ok, %{deploy_request_id: dpr, messages: msgs}} =
             commit(c, c.dev, "env/dev", [src("k", ~s(// caps: {"kv":"write"}\n))])

    assert hd(fx(msgs)) == "new capabilities need scripts:grant: k: kv: write"
    assert live(c.dev_env) == []
    assert %DeployRequest{cap_diff: %{"k" => ["kv: write"]}} = Repo.get!(DeployRequest, dpr)

    # a second developer cannot grant either; an admin can
    assert {:error, %{code: :forbidden, details: %{permission: "scripts:grant"}}} =
             Ops.run("deploy_requests.approve", c.dev2, %{env_id: c.dev_env.id, id: dpr})

    assert {:ok, %{status: :applied}} =
             Ops.run("deploy_requests.approve", c.admin, %{env_id: c.dev_env.id, id: dpr})

    assert [%{granted_caps: %{"kv" => "write"}, approved_by: approver}] = live(c.dev_env)
    assert approver == c.admin.id
    assert_deployed_is_live(c, c.dev_env)

    # the same caps again need no grant
    assert {:ok, %{deploy_request_id: nil}} =
             commit(c, c.dev, "env/dev", [src("k", ~s(// caps: {"kv":"write"}\n// v2\n))])

    # capabilities("all") (R-26) is an escalation over any object: the push waits for scripts:grant
    assert {:ok, %{deploy_request_id: dpr_all}} =
             commit(c, c.dev, "env/dev", [src("k", ~s(// caps: {"all":true}\n))])

    assert %DeployRequest{cap_diff: %{"k" => ["all capabilities (current and future)"]}} =
             Repo.get!(DeployRequest, dpr_all)

    assert {:ok, %{status: :applied}} =
             Ops.run("deploy_requests.approve", c.admin, %{env_id: c.dev_env.id, id: dpr_all})

    assert [%{granted_caps: %{"all" => true}}] = live(c.dev_env)

    # back to an object is a removal: no grant needed
    assert {:ok, %{deploy_request_id: nil}} =
             commit(c, c.dev, "env/dev", [src("k", ~s(// caps: {"kv":"write"}\n// v3\n))])

    # scripts:write without scripts:deploy: the push is accepted, the deploy waits
    assert {:ok, %{deploy_request_id: dpr2, messages: msgs}} =
             commit(c, c.writer, "env/dev", [src("w", "// w\n")])

    assert hd(fx(msgs)) == "the pusher lacks scripts:deploy on dev"

    assert is_binary(dpr2)
  end

  test "approving a request whose script was deployed since fails it with the conflicting scripts",
       c do
    {:ok, _} = commit(c, c.admin, "env/dev", [src("k", "// k1\n"), src("w", "// w1\n")])

    {:ok, %{deploy_request_id: dpr}} =
      commit(c, c.writer, "env/dev", [src("k", "// k2\n"), src("w", "// w2\n")])

    # meanwhile an admin deploys another version of k directly
    {:ok, %{commit: %{sha: side}}} = commit(c, c.admin, "side", [src("k", "// k3\n")])
    v3 = Repo.one(from(v in Version, where: v.git_sha == ^side))

    assert {:ok, %{ready: true}} =
             Ops.run("scripts.deploy", c.admin, %{
               env_id: c.dev_env.id,
               script_id: "k",
               version_id: v3.id
             })

    # the direct deploy is a commit on the env branch; the deployed ref is the live set, the request still waits
    assert_deployed_is_live(c, c.dev_env)
    refute deployed(c, c.dev_env) == head(c, c.dev_env)

    assert {:ok,
            %{status: :failed, reason: "conflicting scripts (deployed since the request): k"}} =
             Ops.run("deploy_requests.approve", c.admin, %{env_id: c.dev_env.id, id: dpr})

    assert v3.id in Enum.map(live(c.dev_env), & &1.script_version_id)

    # the deployed ref is off the branch's first-parent line: ahead counts the branch commits it lacks
    assert {:ok, %{envs: envs}} = Ops.run("git_repos.get", c.dev, %{project_id: c.prj.id})
    assert %{ahead: 2} = Enum.find(envs, &(&1.slug == "dev"))
  end

  test "a decision of a request that is no longer pending is refused, not applied", c do
    {:ok, _} = commit(c, c.admin, "env/production", [src("a", "// a1\n")])
    protect(c, c.prod)
    {:ok, %{deploy_request_id: id}} = commit(c, c.dev, "env/production", [src("a", "// a2\n")])
    stale = Repo.get!(DeployRequest, id)
    live_before = live(c.prod)

    assert {:ok, %{status: :rejected}} =
             Ops.run("deploy_requests.reject", c.admin, %{env_id: c.prod.id, id: id})

    # an approve that read the row before the reject committed
    assert {:error, %{code: :conflict}} =
             DeployRequests.decide(stale, :applied, c.dev2, nil)

    assert %{status: :rejected} = Repo.get!(DeployRequest, id)
    assert live(c.prod) == live_before
  end

  test "a slug rename renames the env branch dirs; the next push keeps the script", c do
    {:ok, _} = commit(c, c.dev, "env/dev", [src("welcome", "// w1\n")])
    %Script{id: sid} = script(c, "welcome")
    [%{id: dep_id}] = live(c.dev_env)

    assert {:ok, %{slug: "welcome-mail"}} =
             Ops.run("scripts.update", c.admin, %{
               project_id: c.prj.id,
               id: "welcome",
               slug: "welcome-mail"
             })

    assert Map.keys(GitDeploy.dirs(c.prj.id, head(c, c.dev_env))) == ["welcome-mail"]
    assert deployed(c, c.dev_env) == head(c, c.dev_env)
    assert_deployed_is_live(c, c.dev_env)

    # an unrelated push neither re-creates the old slug nor ends the renamed script
    assert {:ok, %{messages: msgs}} =
             commit(c, c.dev, "env/dev", [%{path: "README.md", content: "x"}])

    assert fx(msgs) == []
    refute Repo.get_by(Script, project_id: c.prj.id, slug: "welcome")
    assert [%{id: ^dep_id, script_id: ^sid}] = live(c.dev_env)
  end

  test "an interrupted git build is rebuilt instead of blocking its tree", c do
    {:ok, s} =
      Ket.Scripts.Store.create_script(%{
        project_id: c.prj.id,
        slug: "stuck",
        name: "Stuck",
        runtime: :js,
        origin: :git,
        created_by: c.admin.id
      })

    {:ok, tree} = GitDeploy.write_dir(c.prj.id, %{"index.ts" => "// s\n"}, nil)

    # the node died mid-build an hour ago: no build process, the row is still building
    Repo.insert!(%Version{
      script_id: s.id,
      project_id: c.prj.id,
      number: 1,
      status: :building,
      api_version: "2026-11",
      compat_date: "2026-11-01",
      tree_sha: tree,
      created_by: c.admin.id,
      inserted_at: DateTime.add(DateTime.utc_now(), -3600)
    })

    assert {:ok, %{messages: ["building scripts/stuck ... ok"]}} =
             commit(c, c.dev, "feature", [src("stuck", "// s\n")])

    assert [:failed, :ready] =
             Repo.all(
               from(v in Version,
                 where: v.script_id == ^s.id,
                 order_by: v.number,
                 select: v.status
               )
             )
  end

  test "a version's tree keeps a non-default entry in script.json", c do
    {:ok, s} =
      Ket.Scripts.Store.create_script(%{
        project_id: c.prj.id,
        slug: "mainy",
        name: "Mainy",
        runtime: :js,
        origin: :dashboard,
        created_by: c.admin.id
      })

    files = %{"main.ts" => "// m\n"}

    assert {:ok, v, _} =
             Ket.Scripts.Store.new_version(s, %{files: files, entry: "main.ts"}, c.admin.id)

    {:ok, tree} =
      GitDeploy.write_dir(
        c.prj.id,
        Map.put(files, "script.json", ~s({\n  "entry": "main.ts"\n}\n)),
        nil
      )

    assert v.tree_sha == tree
  end

  test "a version's tree is not written from a source that failed to read", c do
    {:ok, s} =
      Ket.Scripts.Store.create_script(%{
        project_id: c.prj.id,
        slug: "corrupt",
        name: "Corrupt",
        runtime: :js,
        origin: :dashboard,
        created_by: c.admin.id
      })

    # the stored bytes do not match their key: an integrity error, not a missing source
    sha = :crypto.hash(:sha256, "the real archive")
    {:ok, _} = Ket.Storage.put("script-sources/" <> Base.encode16(sha, case: :lower), "other")

    v =
      Repo.insert!(%Version{
        script_id: s.id,
        project_id: c.prj.id,
        number: 1,
        status: :ready,
        api_version: "2026-11",
        compat_date: "2026-11-01",
        source_sha256: sha,
        created_by: c.admin.id
      })

    assert_raise RuntimeError, ~r/reading the sources/, fn -> GitDeploy.tree_sha(v) end
    assert Repo.get!(Version, v.id).tree_sha == nil
  end

  test "environments.protection_update keeps settings written since the env was loaded", c do
    stale = c.prod
    {:ok, _} = Tenancy.update_environment(c.prod, %{settings: %{"consent" => %{"mode" => "x"}}})

    assert {:ok, _, _} =
             ProtectionUpdate.run(
               c.admin,
               %{require_approval: ["scripts:deploy"]},
               target: %{env: stale}
             )

    assert %{"consent" => %{"mode" => "x"}, "require_approval" => ["scripts:deploy"]} =
             Tenancy.get_environment(c.prod.id).settings
  end

  test "scripts.deploy and scripts.rollback write commits on env/<env>", c do
    {:ok, _} = commit(c, c.dev, "env/dev", [src("a", "// a1\n")])
    {:ok, %{commit: %{sha: sha2}}} = commit(c, c.dev, "work", [src("a", "// a2\n")])
    v2 = Repo.one(from(v in Version, where: v.git_sha == ^sha2))
    before = head(c, c.dev_env)

    assert {:ok, %{ready: true, deployment: %{version_id: vid}}} =
             Ops.run("scripts.deploy", c.dev, %{
               env_id: c.dev_env.id,
               script_id: "a",
               version_id: v2.id
             })

    assert vid == v2.id
    {:ok, :commit, body} = Store.body(c.prj.id, head(c, c.dev_env))
    {:ok, cm} = Object.parse_commit(body)
    assert cm.parents == [before]
    assert cm.message =~ "deploy scripts/a v2 (stable)"
    assert cm.author =~ "dev <dev@b.c>"
    assert GitDeploy.dirs(c.prj.id, head(c, c.dev_env)) == %{"a" => v2.tree_sha}
    assert deployed(c, c.dev_env) == head(c, c.dev_env)

    assert {:ok, %{ready: true}} =
             Ops.run("scripts.rollback", c.dev, %{env_id: c.dev_env.id, script_id: "a"})

    {:ok, :commit, body} = Store.body(c.prj.id, head(c, c.dev_env))
    assert {:ok, %{message: "rollback scripts/a (stable)\n"}} = Object.parse_commit(body)
    assert deployed(c, c.dev_env) == head(c, c.dev_env)
    assert_deployed_is_live(c, c.dev_env)

    # a dashboard version (script_versions.create) is a tree too, deduped like a pushed one
    {:ok, %{id: sid}} =
      Ops.run("scripts.create", c.dev, %{project_id: c.prj.id, slug: "dash", name: "Dash"})

    {:ok, s} = Ket.Scripts.Store.get_script(c.prj.id, sid)
    # new_version: the row, without starting a real build
    {:ok, v, _build} =
      Ket.Scripts.Store.new_version(s, %{files: %{"index.ts" => "x\n"}}, c.dev.id)

    {:ok, tree} = GitDeploy.write_dir(c.prj.id, %{"index.ts" => "x\n"}, nil)
    assert v.tree_sha == tree

    # deleting a script removes its dir from every env it ran in
    assert {:ok, _} = Ops.run("scripts.delete", c.admin, %{project_id: c.prj.id, id: "a"})
    assert GitDeploy.dirs(c.prj.id, head(c, c.dev_env)) == %{}
    assert_deployed_is_live(c, c.dev_env)
  end

  test "an env-scoped key moves only its own env branch (R-19)", c do
    {:ok, token, _} =
      Ket.Keys.issue(%{
        kind: :sat,
        org_id: c.org.id,
        name: "ci",
        grants: [%{perm: "scripts:deploy", envs: [c.dev_env.id]}]
      })

    {:ok, bot} = Ket.Keys.authenticate(token, "rest", nil)

    assert {:error, %{message: msg}} = commit(c, bot, "env/production", [src("a", "// p
")])
    assert msg =~ "grants do not cover"
    assert Repo.aggregate(DeployRequest, :count) == 0

    assert {:ok, %{messages: msgs, deploy_request_id: nil}} =
             commit(c, bot, "env/dev", [src("a", "// d
")])

    assert "deployed scripts/a in dev" in msgs
  end

  test "git_branches.promote moves an env branch to another revision's tree", c do
    {:ok, _} = commit(c, c.dev, "env/dev", [src("a", "// a1\n")])
    {:ok, _} = commit(c, c.admin, "env/production", [%{path: "README.md", content: "prod\n"}])

    # diverged: a merge commit with env/dev's tree
    assert {:ok, %{status: "ok", messages: ["deployed scripts/a in production"]}} =
             Ops.run("git_branches.promote", c.admin, %{env_id: c.prod.id, from: "env/dev"})

    {:ok, :commit, body} = Store.body(c.prj.id, head(c, c.prod))
    {:ok, cm} = Object.parse_commit(body)
    assert length(cm.parents) == 2

    assert GitDeploy.dirs(c.prj.id, head(c, c.prod)) ==
             GitDeploy.dirs(c.prj.id, head(c, c.dev_env))

    assert_deployed_is_live(c, c.prod)

    # protected: the promotion is a request
    protect(c, c.prod)
    {:ok, _} = commit(c, c.dev, "env/dev", [src("a", "// a2\n")])

    assert {:ok, %{deploy_request_id: "dpr_" <> _}} =
             Ops.run("git_branches.promote", c.admin, %{env_id: c.prod.id, from: "env/dev"})
  end

  @tag :esbuild
  test "with the real build pipeline an esbuild error refuses the push with its diagnostic", c do
    # only the builder changes: the other contexts' tree_checks/deploy_gates/hooks/prebuilds stay configured
    env = Application.get_env(:ket, GitDeploy)
    Application.put_env(:ket, GitDeploy, Keyword.put(env, :builder, Ket.Scripts.Build))
    on_exit(fn -> Application.put_env(:ket, GitDeploy, env) end)

    assert {:error, %{code: :conflict, message: "build failed: scripts/broken: " <> diag}} =
             commit(c, c.dev, "feature", [src("broken", "export const = ;\n")])

    assert diag =~ "index.ts:1:"
    assert ref(c, "refs/heads/feature") == nil
  end
end
