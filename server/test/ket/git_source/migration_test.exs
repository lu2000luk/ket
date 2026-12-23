defmodule Ket.GitSource.MigrationTest do
  # Moving a project between Ket's repository and a forge (14 §7.6, roadmap #270): a bare repo served by the real
  # `git upload-pack` and `git receive-pack` (Ket.Test.FakeGitRemote) behind recorded GitHub answers
  # (Ket.Test.FakeForge). The round trip with env branches, free branches and tags, what blocks a move, the freeze, a
  # rerun and a rollback meanwhile. Oban and the app env are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, GitSource, Integrations, Ops, Tenancy}
  alias Ket.Git.{Object, Ref, Remote, Remotes, Repository, Store}
  alias Ket.GitSource.{Migration, PullRequest, Source}
  alias Ket.Scripts.{Deployment, DeployRequest, GitDeploy}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeForge
  alias Ket.Test.FakeGitRemote, as: Fake

  @moduletag :capture_log
  @moduletag skip: System.find_executable("git") == nil && "needs git"

  setup do
    root = Path.join(System.tmp_dir!(), "ket-gsr-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:ket, Ket.Storage, root: Path.join(root, "objects"))
    Application.put_env(:ket, Ket.Git.Client, allow_http: true, allow_hosts: ["127.0.0.1"])

    Application.put_env(:ket, Ket.Forges,
      allow_http: true,
      allow_hosts: ["127.0.0.1"],
      max_wait_ms: 0
    )

    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://ket.example.com"))
    fake = FakeForge.start()

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      FakeForge.stop(fake)
      for m <- [Ket.Storage, Ket.Git.Client, Ket.Forges], do: Application.delete_env(:ket, m)
      File.rm_rf(root)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "production",
        name: "Production",
        kind: :production
      })

    {:ok, staging} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "staging",
        name: "Staging",
        kind: :development
      })

    work = Fake.repo!(root, "acme/app.git")

    bandit =
      start_supervised!(
        {Bandit,
         plug:
           {Fake, root: root, push: true, auth: ["Basic " <> Base.encode64("x-access-token:tok")]},
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    repo = %{
      FakeForge.fixture("github/repo")
      | "clone_url" => "http://127.0.0.1:#{port}/acme/app.git"
    }

    FakeForge.route(fake, "GET", "/repos/acme/app", {200, repo})

    c = %{org: org, prj: prj, prod: prod, staging: staging, work: work, fake: fake, repo: repo}
    c = Map.merge(c, %{admin: member(c, "ada", "admin"), dev: member(c, "bob", "viewer")})

    {:ok, i, secret} =
      Integrations.create(
        %{org_id: org.id, project_id: prj.id},
        %{
          kind: "github",
          name: "github",
          config: %{"base_url" => fake.url, "auth" => "token"},
          credentials: %{"token" => "tok"}
        },
        c.admin.id
      )

    Map.merge(c, %{int: i, hook_secret: secret})
  end

  # --- helpers -----------------------------------------------------------------------------------------------

  defp member(c, name, role) do
    m = Repo.insert!(%Member{email: name <> "@b.c", name: name})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: role})
    %Actor{kind: :member, id: m.id, org_id: c.org.id}
  end

  defp op(c, name, input, actor \\ nil),
    do: Ops.run(name, actor || c.admin, Map.put(input, :project_id, c.prj.id))

  defp op!(c, name, input) do
    assert {:ok, out} = op(c, name, input)
    out
  end

  defp commit!(c, branch, text, slug \\ "hello") do
    files = [%{path: "scripts/#{slug}/index.ts", content: text}]

    op!(c, "git_commits.create", %{branch: branch, message: "change #{slug}", files: files}).commit.sha
  end

  defp to_forge(extra \\ %{}),
    do: Map.merge(%{integration: "github", repository: "acme/app"}, extra)

  defp move!(c, name, input) do
    assert %{migration: %{status: "queued"}} = op!(c, name, input)
    Oban.drain_queue(queue: :git_source)
    op!(c, "git_source.migration_status", %{}).migration
  end

  defp bare(c), do: String.trim_trailing(c.work, ".work")
  defp git(c, args), do: Fake.git!(bare(c), args)

  # every branch and tag the forge has: %{full name => sha}
  defp there(c) do
    for line <-
          c
          |> git(["for-each-ref", "--format=%(refname) %(objectname)"])
          |> String.split("\n", trim: true),
        [name, sha] = String.split(line, " "),
        into: %{},
        do: {name, sha}
  end

  defp here(c) do
    for r <- Store.refs(GitDeploy.repo(c.prj.id)),
        not String.starts_with?(r.name, "refs/ket/"),
        into: %{},
        do: {r.name, Object.hex(r.sha)}
  end

  defp deployments(c),
    do: Repo.aggregate(from(d in Deployment, where: d.env_id == ^c.prod.id), :count)

  defp hooks(c, response) do
    FakeForge.route(c.fake, "GET", "/repos/acme/app/hooks", {200, []})
    FakeForge.route(c.fake, "POST", "/repos/acme/app/hooks", response)
  end

  defp request!(c) do
    repo = GitDeploy.repo(c.prj.id)
    head = Store.ref(repo, "refs/heads/env/production")

    Repo.insert!(%DeployRequest{
      env_id: c.prod.id,
      repo_id: repo.id,
      branch: "env/production",
      commit_sha: head.sha,
      changes: [],
      cap_diff: %{},
      source: :push,
      status: :pending,
      created_by: c.admin.id
    })
  end

  # two scripts live, a free branch, an annotated and a plain tag
  defp project!(c) do
    commit!(c, "main", "// v1\n")
    main = commit!(c, "main", "// v2\n")
    commit!(c, "env/production", "// v1\n")
    commit!(c, "env/staging", "// v2\n")
    op!(c, "git_branches.create", %{name: "topic/x", from: "main"})
    commit!(c, "topic/x", "// t\n", "other")
    tag = "object #{main}\ntype commit\ntag v1\ntagger Ada <ada@b.c> 1797984000 +0000\n\nfirst\n"
    {:ok, [v1]} = Store.write(c.prj.id, [{:tag, tag}])

    op!(c, "git_refs.update", %{
      refs: [
        %{name: "refs/tags/v1", new: Object.hex(v1)},
        %{name: "refs/tags/v2", new: main}
      ]
    })

    here(c)
  end

  # --- the round trip ----------------------------------------------------------------------------------------

  test "to an empty forge repository and back, no commit gets another id and nothing deploys again",
       c do
    refs = project!(c)
    hooks(c, {201, %{"id" => 1}})
    n = deployments(c)
    assert map_size(refs) == 6 and n > 0

    assert %{migration: nil, plan: plan} =
             op!(c, "git_source.migrate_to_forge", to_forge(%{dry_run: true}))

    assert %{blockers: [], refs_total: 6, aside: nil, repository: "acme/app"} = plan
    assert plan.objects > 6
    assert %{ref: "main", forge: "main", status: "create"} = hd(plan.refs)

    assert [%{env: "production", branch: "env/production", review: false}, %{env: "staging"}] =
             Enum.sort_by(plan.protection, & &1.env)

    assert there(c) == %{} and GitSource.get(c.prj.id) == nil

    m = move!(c, "git_source.migrate_to_forge", to_forge())
    assert %{status: "done", error: nil, refs_done: 6, refs_total: 6, direction: "to_forge"} = m
    assert ~w(check push default_branch webhook switch) == for(s <- m.steps, do: s.key)
    assert Enum.all?(m.steps, &(&1.status == "done"))
    assert there(c) == refs and here(c) == refs

    assert [%{headers: _}] = FakeForge.calls(c.fake, "POST", "/repos/acme/app/hooks")
    assert %Source{mode: :forge, repository: "acme/app"} = s = GitSource.active(c.prj.id)

    assert s.branch_map == [
             %{"forge" => "env/*", "env" => "$1"},
             %{"forge" => "*", "local" => "$1"}
           ]

    assert %Repository{frozen_until: nil} = Store.get_repo(c.prj.id)

    assert %{status: "ok", refs: []} = op!(c, "git_source.sync", %{})
    assert deployments(c) == n

    # the forge is the primary: what changes in Ket goes there
    sha = commit!(c, "topic/x", "// from ket\n", "other")
    assert git(c, ["rev-parse", "refs/heads/topic/x"]) == sha

    # and back: what the forge got last comes along, its open pull request does not
    Fake.git!(c.work, ["fetch", "-q", "origin"])
    Fake.git!(c.work, ["checkout", "-q", "-b", "main", "origin/main"])
    last = Fake.commit!(c.work, "main", %{"scripts/hello/index.ts" => "// v3\n"})

    pr =
      Repo.insert!(%PullRequest{
        project_id: c.prj.id,
        integration_id: c.int.id,
        repository: "acme/app",
        number: 7,
        source_branch: "topic/x",
        target_branch: "main"
      })

    m = move!(c, "git_source.migrate_to_ket", %{keep_as_mirror: true})
    assert %{status: "done", error: nil, direction: "to_ket"} = m

    assert %{detail: "1 pull request closed in Ket, the forge is mirrored to mirror/*"} =
             List.last(m.steps)

    assert here(c) == there(c)
    assert here(c)["refs/heads/main"] == last
    assert deployments(c) == n
    assert GitSource.active(c.prj.id) == nil
    assert %Repository{forge_url: nil, frozen_until: nil} = Store.get_repo(c.prj.id)
    assert %{state: :closed} = Repo.reload(pr)

    assert [%Remote{enabled: true, branch_map: [%{"remote" => "*", "local" => "mirror/$1"}]}] =
             Repo.all(from r in Remote, where: r.project_id == ^c.prj.id)

    # Ket's own again: a commit stays here
    sha = commit!(c, "main", "// v4\n")
    assert here(c)["refs/heads/main"] == sha and there(c)["refs/heads/main"] == last

    types =
      for j <- Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Ket.Webhooks.Dispatch),
          do: j.args["type"]

    assert Enum.count(types, &(&1 == "git_source.migrated")) == 2
  end

  # --- what keeps it from starting ---------------------------------------------------------------------------

  test "both directions refuse while a deploy request is pending", c do
    project!(c)
    d = request!(c)
    set = &Repo.update_all(from(r in DeployRequest, where: r.id == ^d.id), set: [status: &1])

    assert {:error, %Error{code: :conflict, details: %{reason: "pending_deploy_requests"}} = e} =
             op(c, "git_source.migrate_to_forge", to_forge())

    assert e.message =~ "1 deploy request waits for a decision. Approve or reject it first"
    assert Migration.latest(c.prj.id) == nil

    assert %{plan: %{blockers: [%{reason: "pending_deploy_requests"}]}} =
             op!(c, "git_source.migrate_to_forge", to_forge(%{dry_run: true}))

    set.(:rejected)
    assert %{status: "done"} = move!(c, "git_source.migrate_to_forge", to_forge())

    set.(:pending)

    assert {:error, %Error{details: %{reason: "pending_deploy_requests"}}} =
             op(c, "git_source.migrate_to_ket", %{})

    # one that arrives after the check still stops the switch
    set.(:rejected)
    op!(c, "git_source.migrate_to_ket", %{})
    set.(:pending)
    Oban.drain_queue(queue: :git_source)

    assert %{status: "failed", error: "1 deploy request waits" <> _} =
             op!(c, "git_source.migration_status", %{}).migration

    assert %Source{mode: :forge} = GitSource.active(c.prj.id)
  end

  test "a repository with commits of its own is refused, a lone first commit moves aside when asked",
       c do
    refs = project!(c)
    readme = Fake.commit!(c.work, "main", %{"README.md" => "hi\n"}, "Initial commit")

    assert {:error, %Error{details: %{reason: "first_commit"}} = e} =
             op(c, "git_source.migrate_to_forge", to_forge())

    assert e.message =~ "acme/app holds commits Ket does not have (main)"
    assert e.message =~ "force_into_empty_branches"

    forced = to_forge(%{force_into_empty_branches: true})

    assert %{plan: %{aside: %{from: "main", to: "before-ket"}, blockers: []}} =
             op!(c, "git_source.migrate_to_forge", Map.put(forced, :dry_run, true))

    assert %{status: "done"} = move!(c, "git_source.migrate_to_forge", forced)
    assert there(c) == Map.put(refs, "refs/heads/before-ket", readme)
    assert %{status: "ok"} = op!(c, "git_source.sync", %{})
  end

  test "more than a first commit is never overwritten", c do
    project!(c)
    Fake.commit!(c.work, "main", %{"README.md" => "hi\n"})
    second = Fake.commit!(c.work, "main", %{"README.md" => "ho\n"})

    assert {:error, %Error{details: %{reason: "not_empty"}}} =
             op(c, "git_source.migrate_to_forge", to_forge(%{force_into_empty_branches: true}))

    assert there(c) == %{"refs/heads/main" => second}
  end

  test "a branch without a place on the forge is named", c do
    project!(c)

    assert %{plan: %{blockers: [%{reason: "unmapped_branch", message: msg}]}} =
             op!(
               c,
               "git_source.migrate_to_forge",
               to_forge(%{branch_map: [%{forge: "env/*", env: "$1"}], dry_run: true})
             )

    assert msg =~ "gives main, topic/x a branch"
  end

  test "it needs scripts:deploy everywhere and integrations:write", c do
    assert {:error, %Error{code: :forbidden}} =
             op(c, "git_source.migrate_to_forge", to_forge(), c.dev)

    assert {:error, %Error{code: :forbidden}} = op(c, "git_source.migrate_to_ket", %{}, c.dev)
  end

  # --- meanwhile ---------------------------------------------------------------------------------------------

  test "writes wait with 423 while it runs, and a freeze its run left behind ends by itself", c do
    main = project!(c)["refs/heads/main"]
    assert %{migration: %{id: id}} = op!(c, "git_source.migrate_to_forge", to_forge())

    assert {:error, %Error{code: :conflict, details: %{reason: "migrating"}}} =
             op(c, "git_source.migrate_to_forge", to_forge())

    # as if the node stopped after the freeze
    later = DateTime.add(DateTime.utc_now(), 60)
    m = Repo.get!(Migration, id)
    Repo.update!(Ecto.Changeset.change(m, status: :running, lease_until: later))
    freeze = &Repo.update_all(Repository, set: [frozen_until: &1])
    freeze.(later)

    assert {:error, %Error{code: :migrating, status: 423}} =
             op(c, "git_commits.create", %{
               branch: "main",
               message: "x",
               files: [%{path: "scripts/hello/index.ts", content: "// x\n"}]
             })

    assert {:ok, %{refs: [%{status: "ng", reason: "migrating: " <> _}]}} =
             op(c, "git_refs.update", %{refs: [%{name: "refs/heads/y", new: main}]})

    Migration.reap(DateTime.utc_now())
    assert %{status: :running} = Repo.reload(m)
    Migration.reap(DateTime.add(later, 1))
    assert %{status: :failed, error: "the node running it stopped" <> _} = Repo.reload(m)

    assert %{status: "ok"} =
             hd(op!(c, "git_refs.update", %{refs: [%{name: "refs/heads/y", new: main}]}).refs)

    # the node that comes back leaves it, and starting again sends the rest
    assert :ok = Migration.run(id)
    assert there(c) == %{}
    assert %{status: "done"} = move!(c, "git_source.migrate_to_forge", to_forge())
    assert there(c) == here(c)
  end

  test "a move that was ended while it runs stops there, and the next one is the only one that switches",
       c do
    project!(c)
    me = self()

    # as the minute job would once the lease ran out, in the middle of the run
    hooks(c, fn _ ->
      send(me, {:lease, Migration.latest(c.prj.id).lease_until})
      Migration.reap(DateTime.add(DateTime.utc_now(), 1, :day))
      {201, %{"id" => 1}}
    end)

    m = move!(c, "git_source.migrate_to_forge", to_forge(%{apply_protection: true}))
    assert %{status: "failed", error: "the node running it stopped" <> _} = m
    assert %{status: "failed"} = Enum.find(m.steps, &(&1.key == "webhook"))
    assert GitSource.active(c.prj.id) == nil
    assert %Repository{frozen_until: nil} = Store.get_repo(c.prj.id)
    # each step had its whole time
    assert_received {:lease, until}
    assert DateTime.diff(until, DateTime.utc_now()) > 600

    hooks(c, {201, %{"id" => 1}})
    assert %{status: "done"} = move!(c, "git_source.migrate_to_forge", to_forge())

    types =
      for j <- Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Ket.Webhooks.Dispatch),
          do: j.args["type"]

    assert %{"git_source.migration_failed" => 1, "git_source.migrated" => 1} =
             Enum.frequencies(types)
  end

  test "the survey of a run has the time of the longest fetch", c do
    project!(c)
    me = self()
    op!(c, "git_source.migrate_to_forge", to_forge())

    FakeForge.route(c.fake, "GET", "/repos/acme/app", fn _ ->
      send(me, {:lease, Migration.latest(c.prj.id).lease_until})
      {200, c.repo}
    end)

    Oban.drain_queue(queue: :git_source)
    assert_received {:lease, until}
    assert DateTime.diff(until, DateTime.utc_now()) > 600
  end

  test "a run that dies after the switch leaves a finished move and says what is left", c do
    commit!(c, "main", "// v1\n")

    FakeForge.route(
      c.fake,
      "PUT",
      "/repos/acme/app/branches/env%2Fproduction/protection",
      fn _ ->
        Migration.reap(DateTime.add(DateTime.utc_now(), 1, :day))
        {200, %{}}
      end
    )

    m = move!(c, "git_source.migrate_to_forge", to_forge(%{apply_protection: true}))
    assert %{status: "done", error: nil} = m
    assert %{key: "protection", status: "warning", detail: detail} = List.last(m.steps)
    assert detail =~ "by hand"
    assert %Source{mode: :forge} = GitSource.active(c.prj.id)
  end

  test "without atomic pushes, a rerun goes on after the first commit moved aside", c do
    refs = project!(c)
    readme = Fake.commit!(c.work, "main", %{"README.md" => "hi\n"}, "Initial commit")
    git(c, ["config", "receive.advertiseAtomic", "false"])
    Fake.protect!(c.work, "main")
    forced = to_forge(%{force_into_empty_branches: true})

    assert %{status: "failed"} = move!(c, "git_source.migrate_to_forge", forced)
    assert %{"refs/heads/before-ket" => ^readme, "refs/heads/main" => ^readme} = there(c)

    # without the switch it is refused as before
    assert {:error, %Error{details: %{reason: "first_commit"}}} =
             op(c, "git_source.migrate_to_forge", to_forge())

    File.rm!(Path.join([bare(c), "hooks", "update"]))
    assert %{status: "done"} = move!(c, "git_source.migrate_to_forge", forced)
    assert there(c) == Map.put(refs, "refs/heads/before-ket", readme)
  end

  test "a refused push says why, leaves the project as it was, and the rerun finishes it", c do
    refs = project!(c)
    Fake.protect!(c.work, "topic/x", "GH013: Repository rule violations found")
    m = move!(c, "git_source.migrate_to_forge", to_forge())
    assert %{status: "failed", error: "acme/app refused the push: " <> why} = m
    assert why =~ "start again"
    assert %{key: "push", status: "failed"} = Enum.find(m.steps, &(&1.status == "failed"))
    assert GitSource.active(c.prj.id) == nil
    commit!(c, "topic/x", "// goes on\n", "other")

    File.rm!(Path.join([bare(c), "hooks", "update"]))
    # a part of it got there
    Store.get_repo(c.prj.id)
    assert %{status: "done"} = move!(c, "git_source.migrate_to_forge", to_forge())
    assert there(c) == here(c) and there(c)["refs/heads/main"] == refs["refs/heads/main"]
  end

  test "a rollback that lands between the push and the switch is sent too", c do
    project!(c)
    repo = Store.get_repo(c.prj.id)

    # a setting of the forge is asked for after the push: move a branch right then
    hooks(c, fn _ ->
      %Ref{} = ref = Store.ref(repo, "refs/heads/env/production")

      if ref.updated_by != "system" do
        sha = GitDeploy.dirs_commit(c.prj.id, ref.sha, %{"hello" => nil}, "system", "rollback")
        :ok = Store.cas(repo, ref.name, ref, sha, "system")
      end

      {403, %{"message" => "Resource not accessible by personal access token"}}
    end)

    m = move!(c, "git_source.migrate_to_forge", to_forge())
    assert %{status: "done"} = m
    assert %{status: "warning", detail: detail} = Enum.find(m.steps, &(&1.key == "webhook"))
    assert detail =~ "Resource not accessible"
    assert there(c) == here(c)
    assert Store.ref(repo, "refs/heads/env/production").updated_by == "system"
  end

  test "a linked remote of the repository hands over its branch map and is switched off", c do
    commit!(c, "env/production", "// v1\n")

    {:ok, r} =
      Remotes.create(
        c.prj.id,
        GitDeploy.repo(c.prj.id),
        %{
          env_id: c.prod.id,
          url: FakeForge.fixture("github/repo")["clone_url"] || "https://github.com/acme/app.git",
          kind: "github",
          branch_map: [%{"remote" => "production", "local" => "env/production"}],
          auto_deploy: "off"
        },
        c.admin.id
      )

    assert %{status: "done"} = move!(c, "git_source.migrate_to_forge", to_forge())
    assert %{enabled: false} = Repo.reload(r)
    assert there(c)["refs/heads/production"] == here(c)["refs/heads/env/production"]

    assert %{"forge" => "production", "env" => "production", "auto_deploy" => "off"} =
             hd(GitSource.active(c.prj.id).branch_map)
  end

  test "asked for, the environments' branches are protected once the forge is the primary", c do
    commit!(c, "main", "// v1\n")

    for env <- ~w(production staging),
        do:
          FakeForge.route(
            c.fake,
            "PUT",
            "/repos/acme/app/branches/env%2F#{env}/protection",
            if(env == "production",
              do: {200, %{}},
              else: {403, %{"message" => "Upgrade to GitHub Pro"}}
            )
          )

    m = move!(c, "git_source.migrate_to_forge", to_forge(%{apply_protection: true}))
    assert %{status: "done"} = m
    assert %{key: "protection", status: "warning", detail: detail} = List.last(m.steps)

    assert detail =~ "env/staging: " and detail =~ "Upgrade to GitHub Pro" and
             not (detail =~ "env/production")
  end

  test "a rule the branch had already is kept, and said", c do
    commit!(c, "main", "// v1\n")

    for env <- ~w(production staging) do
      path = "/repos/acme/app/branches/env%2F#{env}/protection"
      FakeForge.route(c.fake, "PUT", path, {200, %{}})
      if env == "production", do: FakeForge.route(c.fake, "GET", path, {200, %{}})
    end

    m = move!(c, "git_source.migrate_to_forge", to_forge(%{apply_protection: true}))
    assert %{key: "protection", status: "warning", detail: detail} = List.last(m.steps)
    assert detail =~ "env/production: it had a rule already" and not (detail =~ "env/staging")
  end
end
