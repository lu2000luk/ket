defmodule Ket.GitSource.ForgePrimaryTest do
  # A project whose primary repository is on a forge (14 §7.1–§7.4, roadmap #268): a bare repo served over smart HTTP
  # by the real `git upload-pack` and `git receive-pack` (Ket.Test.FakeGitRemote, pushes on) behind recorded GitHub
  # API answers (Ket.Test.FakeForge). Following by webhook and poll, deploys, forwarding of every kind of write, stale
  # heads, protected branches, the commit API, a path prefix, deferred commits. Builds run Ket.Test.FakeBuilder. Oban
  # and the app env are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, GitSource, Integrations, Ops, Tenancy, Webhooks}
  alias Ket.Git.{Object, Store}
  alias Ket.GitSource.{Follow, PullRequest, Source, SourceRef, Write}
  alias Ket.GitSource.Jobs.{Poll, Sync}
  alias Ket.Scripts.{Deployment, DeployRequest, GitDeploy, Version}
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

    fake = FakeForge.start()

    on_exit(fn ->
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

    c = %{org: org, prj: prj, prod: prod, work: work, fake: fake}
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

  defp env_op(c, name, input), do: Ops.run(name, c.admin, Map.put(input, :env_id, c.prod.id))

  defp file(text, slug \\ "hello"), do: %{"scripts/#{slug}/index.ts" => text}
  defp files(text, slug \\ "hello"), do: [%{path: "scripts/#{slug}/index.ts", content: text}]

  # the forge has main and an env branch with script hello, and Ket follows it
  defp primary!(c, extra \\ %{}) do
    main = Fake.commit!(c.work, "main", file("// v1\n"))
    env = Fake.commit!(c.work, "env/production", %{})
    %{source: s} = connect!(c, extra)
    assert %{status: "ok"} = sync!(c)
    %{main: main, env: env, source: s}
  end

  defp connect!(c, extra \\ %{}),
    do:
      op!(
        c,
        "git_source.update",
        Map.merge(%{integration: "github", repository: "acme/app"}, extra)
      )

  defp sync!(c), do: op!(c, "git_source.sync", %{})

  defp bare(c), do: String.trim_trailing(c.work, ".work")
  defp git(c, args), do: Fake.git!(bare(c), args)
  defp forge(c, branch), do: git(c, ["rev-parse", "refs/heads/" <> branch])
  defp forge_tree(c, rev), do: git(c, ["rev-parse", rev <> "^{tree}"])

  defp count(c, branch),
    do: c |> git(["rev-list", "--count", "refs/heads/" <> branch]) |> String.to_integer()

  defp branches(c),
    do:
      c |> git(["for-each-ref", "--format=%(refname:short)", "refs/heads"]) |> String.split("\n")

  defp ket(c, ref) do
    case Store.ref(Store.get_repo(c.prj.id), ref) do
      nil -> nil
      r -> Object.hex(r.sha)
    end
  end

  defp head(c, branch), do: ket(c, "refs/heads/" <> branch)

  defp live(c) do
    q =
      from d in Deployment,
        where: d.env_id == ^c.prod.id and d.status in ^Deployment.live(),
        order_by: [desc: d.inserted_at]

    Repo.all(q)
  end

  defp versions(c),
    do: Repo.all(from v in Version, where: v.project_id == ^c.prj.id, order_by: [desc: v.number])

  defp queued(worker), do: Oban.Testing.all_enqueued(repo: Repo.impl(), worker: worker)
  defp drain, do: Oban.drain_queue(queue: :git_source, with_scheduled: false)

  defp events(type) do
    for j <- queued(Ket.Webhooks.Dispatch), j.args["type"] == type, do: j.args["object"]
  end

  defp pull_route(c),
    do:
      FakeForge.route(
        c.fake,
        "POST",
        "/repos/acme/app/pulls",
        {201, FakeForge.fixture("github/pull")}
      )

  defp deliver(c, body) do
    raw = Jason.encode!(body)
    sig = :crypto.mac(:hmac, :sha256, c.hook_secret, raw) |> Base.encode16(case: :lower)
    headers = [{"x-github-event", "push"}, {"x-hub-signature-256", "sha256=" <> sig}]

    {:ok, args, _} =
      Webhooks.receive_incoming(
        Integrations.inbound(c.int),
        headers,
        raw,
        Integrations.inbound_opts(c.int)
      )

    args = args |> Map.put(:int, c.int.id) |> Jason.encode!() |> Jason.decode!()
    Integrations.perform_receive(args)
  end

  # --- following ---------------------------------------------------------------------------------------------

  test "the forge's branches, tags and shas become Ket's, an env branch deploys, and pushes to Ket are refused",
       c do
    p = primary!(c)
    Fake.git!(c.work, ["tag", "v1", p.main])
    Fake.git!(c.work, ["push", "-q", "origin", "v1"])
    assert %{refs: [%{forge: "refs/tags/v1", status: "ok"}]} = sync!(c)

    assert head(c, "main") == p.main
    assert head(c, "env/production") == p.env
    assert ket(c, "refs/tags/v1") == p.main
    assert [%{track: :stable}] = live(c)

    assert %{source: %{mode: "forge", kind: "github", status: "ok", branches: [_, _]}} =
             op!(c, "git_source.get", %{})

    assert {:ok, %{refs: [%{status: "ng", reason: "primary is https://github.com/acme/app"}]}} =
             op(c, "git_refs.update", %{refs: [%{name: "refs/heads/x", new: p.main}]})

    # a branch gone from the forge goes here too; the env branch only stops being followed
    Fake.commit!(c.work, "topic", file("// t\n"))
    assert %{refs: [%{forge: "topic", status: "ok"}]} = sync!(c)
    Fake.delete_branch!(c.work, "topic")
    Fake.delete_branch!(c.work, "env/production")
    refs = sync!(c).refs
    assert Enum.sort(for r <- refs, do: r.status) == ["deleted", "forgotten"]
    assert head(c, "topic") == nil and head(c, "env/production") == p.env
    assert [_] = live(c)

    # a rewritten branch is taken over as it is: the forge decides
    Fake.git!(c.work, ["checkout", "-q", "main"])
    Fake.git!(c.work, ["commit", "-q", "--amend", "--allow-empty", "-m", "rewritten"])
    Fake.git!(c.work, ["push", "-q", "-f", "origin", "main"])
    sync!(c)
    assert head(c, "main") == forge(c, "main") and head(c, "main") != p.main
  end

  test "a push webhook queues one sync, which deploys like a push to Ket; the poll catches what it missed",
       c do
    primary!(c)
    drain()
    [before] = live(c)

    Fake.commit!(c.work, "env/production", file("// v2\n"))
    push = FakeForge.fixture("github/webhook_push")
    assert :ok = deliver(c, push)
    assert :ok = deliver(c, push)
    assert [%{args: %{"trigger" => "webhook"}}] = queued(Sync)

    # another repository of the same install is none of this project's business
    other = put_in(push, ["repository", "full_name"], "acme/other")
    assert :ok = deliver(c, other)
    assert [_] = queued(Sync)

    drain()
    assert [now] = live(c)
    assert now.id != before.id and now.previous_id == before.id
    assert head(c, "env/production") == forge(c, "env/production")

    Fake.commit!(c.work, "env/production", file("// v3\n"))
    assert GitSource.due(DateTime.utc_now()) == []
    late = DateTime.add(DateTime.utc_now(), 61)
    assert [%Source{}] = GitSource.due(late)
    {1, _} = Repo.update_all(Source, set: [last_sync_at: DateTime.add(DateTime.utc_now(), -61)])
    assert :ok = Poll.perform(%Oban.Job{})
    drain()
    assert head(c, "env/production") == forge(c, "env/production")

    # a protected environment: the push waits for a member
    {:ok, _} =
      env_op(c, "environments.protection_update", %{require_approval: ["scripts:deploy"]})

    [live] = live(c)
    Fake.commit!(c.work, "env/production", file("// v4\n"))
    assert %{refs: [%{deploy_request_id: "dpr_" <> _}]} = sync!(c)
    assert [%DeployRequest{status: :pending, source: :remote}] = Repo.all(DeployRequest)
    assert [%{id: id}] = live(c)
    assert id == live.id
  end

  test "a mapped branch is an environment's, in both directions", c do
    Fake.commit!(c.work, "main", file("// v1\n"))
    Fake.commit!(c.work, "production", file("// p1\n"))

    connect!(c, %{
      branch_map: [
        %{forge: "production", env: "production"},
        %{forge: "main", local: "main"},
        %{forge: "team/*", local: "team/$1"}
      ]
    })

    sync!(c)
    assert head(c, "env/production") == forge(c, "production")
    assert [_] = live(c)

    out =
      op!(c, "git_commits.create", %{
        branch: "env/production",
        message: "p2",
        files: files("// p2\n")
      })

    assert out.forge.branch == "production"
    assert forge(c, "production") == out.commit.sha
    refute "env/production" in branches(c)

    assert {:error, %Error{details: %{reason: "unmapped_branch"}}} =
             op(c, "git_commits.create", %{branch: "x", message: "x", files: files("// x\n")})
  end

  test "failing syncs alert at alert_after in a row, change nothing, and recover", c do
    p = primary!(c)
    assert %{source: %{alert_after: 2}} = op!(c, "git_source.update", %{alert_after: 2})
    moved = bare(c) <> ".gone"
    File.rename!(bare(c), moved)

    for _ <- 1..3, do: assert(%{status: "error", error: "acme/app: " <> _} = sync!(c))
    assert [%{"failures" => 2, "repository" => "acme/app"}] = events("git_source.failing")
    assert %{source: %{status: "error", failures: 3}} = op!(c, "git_source.get", %{})
    assert head(c, "main") == p.main

    File.rename!(moved, bare(c))
    assert %{status: "ok"} = sync!(c)
    assert [_] = events("git_source.recovered")
  end

  test "finished writes are dropped after write_log_days, open ones never", c do
    primary!(c)
    old = DateTime.add(DateTime.utc_now(), -91, :day)
    ref = "refs/heads/x"
    s = GitSource.get(c.prj.id)
    row = %Write{source_id: s.id, name: ref, local: ref, actor_id: c.admin.id, updated_at: old}
    for st <- [:done, :queued], do: Repo.insert!(%{row | status: st})
    sync!(c)
    assert [%Write{status: :queued}] = Repo.all(Write)
  end

  # --- writing back ------------------------------------------------------------------------------------------

  test "a save becomes one forge commit with the same tree", c do
    p = primary!(c)
    before = count(c, "main")

    out =
      op!(c, "git_commits.create", %{
        branch: "main",
        message: "change hello",
        files: files("// v2\n"),
        parent: p.main
      })

    assert count(c, "main") == before + 1
    assert forge(c, "main") == out.commit.sha
    assert forge_tree(c, "refs/heads/main") == out.commit.tree
    assert out.commit.parents == [p.main]
    assert head(c, "main") == out.commit.sha

    assert out.forge == %{
             repository: "acme/app",
             branch: "main",
             sha: out.commit.sha,
             url: "https://github.com/acme/app/commit/" <> out.commit.sha,
             pull_request: nil
           }

    assert git(c, ["log", "-1", "--format=%an <%ae>", "main"]) == "ada <ada@b.c>"
    assert [%Write{status: :done}] = Repo.all(Write)
    # its own push comes back as a webhook: nothing left to do
    assert sync!(c).refs == []

    # a build that fails never reaches the forge
    assert {:error, %Error{code: :conflict}} =
             op(c, "git_commits.create", %{
               branch: "main",
               message: "broken",
               files: files("// fail: syntax\n")
             })

    assert forge(c, "main") == out.commit.sha
  end

  test "a save on a stale base is refused with the forge's head, rebased, or offered as a branch",
       c do
    p = primary!(c)
    theirs = Fake.commit!(c.work, "main", file("// theirs\n", "other"))
    pull_route(c)

    save = %{branch: "main", message: "mine", files: files("// mine\n"), parent: p.main}

    assert {:error, %Error{code: :conflict, details: %{reason: "stale_base", head: ^theirs}}} =
             op(c, "git_commits.create", save)

    assert forge(c, "main") == theirs

    # the change touches nothing that moved: put on top of it
    out = op!(c, "git_commits.create", Map.put(save, :on_conflict, "rebase"))
    assert out.commit.parents == [theirs] and forge(c, "main") == out.commit.sha

    # the same file moved: kept apart on the commit it was made on
    save = %{save | files: files("// mine again\n")}

    assert {:error, %Error{details: %{conflicts: ["scripts/hello/index.ts"]}}} =
             op(c, "git_commits.create", Map.put(save, :on_conflict, "rebase"))

    out2 = op!(c, "git_commits.create", Map.put(save, :on_conflict, "branch"))
    assert %{pull_request: %{id: "fpr_" <> _ = id, number: 42, source_branch: b}} = out2.forge
    assert b =~ ~r"\Aket/ada/[0-9a-f]{10}\z"
    assert forge(c, b) == out2.commit.sha and out2.commit.parents == [p.main]
    assert forge(c, "main") == out.commit.sha and head(c, "main") == out.commit.sha

    assert %{state: "open", target_branch: "main", opened_by_ket: true} =
             op!(c, "forge_pull_requests.get", %{id: id})

    assert %{pull_requests: [%{id: ^id}], next: nil} =
             op!(c, "forge_pull_requests.list", %{state: "open", target_branch: "main"})

    assert [%{"number" => 42, "pull_request_id" => ^id}] = events("forge_pr.opened")
  end

  test "a branch that moves while Ket writes: the write is made again on the new head", c do
    primary!(c)
    me = self()

    build = fn base ->
      if Process.get(:raced) == nil do
        Process.put(:raced, true)
        send(me, {:theirs, Fake.commit!(c.work, "main", file("// theirs\n", "other"))})
      end

      {:ok, GitDeploy.dirs_commit(c.prj.id, base, %{"hello" => nil}, c.admin.id, "drop")}
    end

    assert {:ok, f} =
             GitSource.write(
               c.admin,
               %{id: c.prj.id, org_id: c.org.id},
               "main",
               [message: "drop"],
               build
             )

    assert_received {:theirs, theirs}
    assert git(c, ["rev-parse", "main^"]) == theirs
    assert forge(c, "main") == f.forge_sha
    assert [:failed, :pending] = Enum.sort(for w <- Repo.all(Write), do: w.status)
  end

  test "a protected branch gets a branch and a pull request, or a refusal", c do
    p = primary!(c)
    Fake.protect!(c.work, "main")
    pull_route(c)
    save = %{branch: "main", message: "guarded\n\nwhy", files: files("// v2\n")}

    out = op!(c, "git_commits.create", save)
    assert %{pull_request: %{id: id, target_branch: "main", source_branch: b}} = out.forge
    assert List.last(out.messages) =~ "https://github.com/acme/app/pull/42 holds the change"
    assert forge(c, "main") == p.main and head(c, "main") == p.main
    assert forge_tree(c, "refs/heads/" <> b) == out.commit.tree
    assert Repo.get!(PullRequest, id).reason =~ "GH006"
    assert [%Write{status: :pull_request}] = Repo.all(Write)

    op!(c, "git_source.update", %{protected: "refuse"})

    assert {:error, %Error{details: %{reason: "forge_protected"}}} =
             op(c, "git_commits.create", save)

    op!(c, "git_source.update", %{protected: "pull_request"})

    # no pull request, no branch left behind
    Repo.delete_all(PullRequest)
    git(c, ["branch", "-D", b])

    FakeForge.route(
      c.fake,
      "POST",
      "/repos/acme/app/pulls",
      {403, %{"message" => "Resource not accessible"}}
    )

    assert {:error, %Error{message: msg}} = op(c, "git_commits.create", save)
    assert msg =~ "Resource not accessible"
    assert Enum.filter(branches(c), &String.starts_with?(&1, "ket/")) == []
  end

  test "a forge that says only pull requests reach the branch: no push is tried", c do
    p = primary!(c)
    # the same repository on Gitea, whose rules say who may push (GitHub's leave it to the push)
    repo = %{
      FakeForge.fixture("gitea/repo")
      | "clone_url" => Repo.get_by!(Source, project_id: c.prj.id).clone_url
    }

    base = "/api/v1/repos/acme/app"
    FakeForge.route(c.fake, "GET", base, {200, repo})
    rules = FakeForge.fixture("gitea/branch_protections")
    FakeForge.route(c.fake, "GET", base <> "/branch_protections", {200, rules})
    FakeForge.route(c.fake, "POST", base <> "/pulls", {201, FakeForge.fixture("gitea/pull")})

    {:ok, _, _} =
      Integrations.create(
        %{org_id: c.org.id, project_id: c.prj.id},
        %{
          kind: "gitea",
          name: "gitea",
          config: %{"base_url" => c.fake.url <> "/api/v1"},
          credentials: %{"token" => "tok"}
        },
        c.admin.id
      )

    op!(c, "git_source.update", %{integration: "gitea", repository: "acme/app"})
    # a push to main would be taken: this repository has no rule of its own
    save = %{branch: "main", message: "guarded", files: files("// v2\n")}
    out = op!(c, "git_commits.create", save)
    assert %{pull_request: %{id: id, target_branch: "main", source_branch: b}} = out.forge
    assert Repo.get!(PullRequest, id).reason == "main only takes pull requests"
    assert forge(c, "main") == p.main and head(c, "main") == p.main
    assert forge_tree(c, "refs/heads/" <> b) == out.commit.tree
  end

  test "a rule Ket's credentials bypass does not stop a save, whatever `protected` says", c do
    primary!(c, %{protected: "refuse"})

    FakeForge.route(
      c.fake,
      "GET",
      "/repos/acme/app/rules/branches/main",
      {200, Enum.take(FakeForge.fixture("github/rules_branches"), 2)}
    )

    out =
      op!(c, "git_commits.create", %{branch: "main", message: "v2", files: files("// v2\n")})

    assert out.forge.pull_request == nil and forge(c, "main") == out.commit.sha
  end

  test "a hook that refuses the change itself is not a protected branch", c do
    p = primary!(c)
    Fake.protect!(c.work, "main", "commit message needs a ticket; pre-receive hook declined")

    assert {:error, %Error{message: msg, details: %{reason: "forge_rejected"}}} =
             op(c, "git_commits.create", %{
               branch: "main",
               message: "v2",
               files: files("// v2\n")
             })

    assert msg =~ "needs a ticket"
    assert forge(c, "main") == p.main and Repo.all(PullRequest) == []
  end

  test "a write that lands after the forge was listed is not undone", c do
    primary!(c)
    s = GitSource.active(c.prj.id)
    {:ok, forge} = Follow.connect(s, "poll")

    save = fn text ->
      op!(c, "git_commits.create", %{branch: "main", message: "s", files: files(text)}).commit.sha
    end

    # listed before the write reached the forge
    {:ok, remote} = Follow.refs(forge)
    v2 = save.("// v2\n")
    assert {:ok, [_ | _] = refs} = Follow.follow(forge, remote, nil)
    assert Enum.all?(refs, &(&1.status == "unchanged"))
    assert head(c, "main") == v2

    # listed with someone else's commit, which the write then went on
    theirs = Fake.commit!(c.work, "main", file("// theirs\n", "other"))
    git(c, ["update-ref", "refs/heads/main", v2])
    {:ok, before} = Follow.refs(forge)
    git(c, ["update-ref", "refs/heads/main", theirs])
    {:ok, remote} = Follow.refs(forge)
    v3 = save.("// v3\n")
    stale = %{remote | locals: before.locals}
    assert {:ok, refs} = Follow.follow(forge, stale, nil)
    assert %{status: "waiting"} = Enum.find(refs, &(&1.name == "refs/heads/main"))
    assert head(c, "main") == v3 and forge(c, "main") == v3
    assert %{status: "ok"} = sync!(c)
    assert head(c, "main") == v3
  end

  test "branches are created, promoted and deleted on the forge first", c do
    primary!(c)

    %{commit: %{sha: main}} =
      op!(c, "git_commits.create", %{branch: "main", message: "v2", files: files("// v2\n")})

    out = op!(c, "git_branches.create", %{name: "feature/a", from: "main"})
    assert out.sha == main and out.forge.branch == "feature/a"
    assert forge(c, "feature/a") == main
    assert {:error, %Error{code: :conflict}} = op(c, "git_branches.create", %{name: "feature/a"})

    [old] = live(c)
    assert {:ok, r} = env_op(c, "git_branches.promote", %{from: "main"})
    assert r.status == "ok" and forge(c, "env/production") == r.new
    assert forge_tree(c, "refs/heads/env/production") == forge_tree(c, main)
    assert [%{id: id}] = live(c)
    assert id != old.id

    assert %{forge: %{sha: nil}} = op!(c, "git_branches.delete", %{name: "feature/a"})
    assert head(c, "feature/a") == nil
    refute "feature/a" in branches(c)
    assert {:error, %Error{code: :conflict}} = op(c, "git_branches.delete", %{name: "main"})
  end

  test "a deploy is committed on the forge first; a rollback is live at once and committed after",
       c do
    primary!(c)
    op!(c, "git_commits.create", %{branch: "main", message: "v2", files: files("// v2\n")})
    [v2, v1] = versions(c)
    deploy = %{script_id: "hello", version_id: v2.id}

    assert {:ok, %{ready: true, deployment: %{version_id: vid}, forge: %{sha: sha}}} =
             env_op(c, "scripts.deploy", deploy)

    assert vid == v2.id
    assert forge(c, "env/production") == sha and head(c, "env/production") == sha
    assert git(c, ["show", "env/production:scripts/hello/index.ts"]) == "// v2"

    assert {:ok, %{ready: true, deployment: %{version_id: back}, forge: nil}} =
             env_op(c, "scripts.rollback", %{script_id: "hello"})

    assert back == v1.id
    assert forge(c, "env/production") == sha

    assert %{source: %{writes: [%{status: "queued", branch: "env/production"}]}} =
             op!(c, "git_source.get", %{})

    drain()
    assert git(c, ["show", "env/production:scripts/hello/index.ts"]) == "// v1"
    assert head(c, "env/production") == forge(c, "env/production")
    assert %{source: %{writes: []}} = op!(c, "git_source.get", %{})
    assert sync!(c).refs == []
    assert [%{script_version_id: still}] = live(c)
    assert still == v1.id

    # the forge guards the env branch: the deploy waits there, a rollback's commit is given up and said so
    Fake.protect!(c.work, "env/production")
    pull_route(c)

    assert {:ok,
            %{ready: false, deployment: nil, deploy_request: nil, forge: %{pull_request: %{}}}} =
             env_op(c, "scripts.deploy", deploy)

    assert [%{script_version_id: ^still}] = live(c)

    op!(c, "git_source.update", %{protected: "refuse"})
    at = forge(c, "env/production")
    op!(c, "scripts.delete", %{id: "hello"})
    drain()
    assert forge(c, "env/production") == at
    assert [%{"branch" => "env/production", "error" => error}] = events("git_source.write_failed")
    assert error =~ "GH006"
    assert %{source: %{writes: [%{status: "failed"}]}} = op!(c, "git_source.get", %{})
  end

  test "a protected environment: the deploy request's commit is on the forge", c do
    primary!(c)
    op!(c, "git_commits.create", %{branch: "main", message: "v2", files: files("// v2\n")})
    [v2, _] = versions(c)

    {:ok, _} =
      env_op(c, "environments.protection_update", %{require_approval: ["scripts:deploy"]})

    assert {:ok, %{ready: false, deploy_request: %{commit: sha}, forge: %{sha: sha}}} =
             env_op(c, "scripts.deploy", %{script_id: "hello", version_id: v2.id})

    assert forge(c, "env/production") == sha
    assert sync!(c).refs == []
    assert [%{script_version_id: old}] = live(c)
    assert old != v2.id
  end

  test "the commit API: the forge makes and signs the commit, Ket takes over its sha", c do
    p = primary!(c, %{write_via: "api"})
    database(c)
    before = count(c, "main")

    out =
      op!(c, "git_commits.create", %{
        branch: "main",
        message: "by api",
        files: files("// v2\n") ++ [%{path: "README.md", content: "hi\n"}]
      })

    assert count(c, "main") == before + 1
    assert out.commit.sha == forge(c, "main") and head(c, "main") == out.commit.sha
    assert out.commit.committer.name == "GitHub"
    assert out.commit.parents == [p.main]
    assert git(c, ["show", "main:README.md"]) == "hi"

    # a new branch at an existing commit needs no commit, so it is a push
    assert op!(c, "git_branches.create", %{name: "b", from: "main"}).sha == out.commit.sha
    assert forge(c, "b") == out.commit.sha

    # someone else moved the branch between the commit and the ref update
    Fake.git!(c.work, ["fetch", "-q", "origin", "main"])
    Fake.git!(c.work, ["checkout", "-q", "-B", "main", "FETCH_HEAD"])

    FakeForge.route(c.fake, "PATCH", "/repos/acme/app/git/refs/heads/main", [
      fn _ ->
        theirs = Fake.commit!(c.work, "main", file("// theirs\n", "other"))
        path = "/repos/acme/app/git/commits/" <> theirs
        tree = %{"tree" => %{"sha" => forge_tree(c, theirs)}}
        FakeForge.route(c.fake, "GET", path, {200, tree})
        {422, %{"message" => "Update is not a fast forward"}}
      end,
      &move_ref(c, "main", &1)
    ])

    out =
      op!(c, "git_commits.create", %{branch: "main", message: "again", files: files("// v3\n")})

    assert forge(c, "main") == out.commit.sha
    assert git(c, ["show", "main:scripts/other/index.ts"]) == "// theirs"
  end

  # GitHub's Git Database API over the bare repository
  defp database(c) do
    repo = "/repos/acme/app/git"
    head = forge(c, "main")

    FakeForge.route(
      c.fake,
      "GET",
      "#{repo}/commits/#{head}",
      {200, %{"tree" => %{"sha" => forge_tree(c, head)}}}
    )

    FakeForge.route(c.fake, "POST", repo <> "/blobs", fn req ->
      %{"content" => b64} = Jason.decode!(req.body)
      path = bare(c) <> ".blob"
      File.write!(path, Base.decode64!(b64))
      {201, %{"sha" => git(c, ["hash-object", "-w", path])}}
    end)

    FakeForge.route(c.fake, "POST", repo <> "/trees", fn req ->
      %{"base_tree" => base, "tree" => entries} = Jason.decode!(req.body)
      git(c, ["read-tree", base])

      Enum.each(entries, &stage(c, &1))
      {201, %{"sha" => git(c, ["write-tree"])}}
    end)

    FakeForge.route(c.fake, "POST", repo <> "/commits", fn req ->
      %{"message" => m, "tree" => tree, "parents" => [parent]} = Jason.decode!(req.body)
      who = ["-c", "user.name=GitHub"]

      sha =
        git(c, who ++ ["commit-tree", tree, "-p", parent, "-m", m])

      sha = committed_by_github(c, sha)
      # the next change starts from this one
      FakeForge.route(
        c.fake,
        "GET",
        "#{repo}/commits/#{sha}",
        {200, %{"tree" => %{"sha" => tree}}}
      )

      {201, %{"sha" => sha}}
    end)

    FakeForge.route(c.fake, "PATCH", repo <> "/refs/heads/main", &move_ref(c, "main", &1))
  end

  defp stage(c, %{"sha" => nil, "path" => path}), do: git(c, ["rm", "-q", "--cached", path])

  defp stage(c, %{"mode" => mode, "sha" => sha, "path" => path}),
    do: git(c, ["update-index", "--add", "--cacheinfo", "#{mode},#{sha},#{path}"])

  # `Fake.git!` commits as Ada: the committer line becomes GitHub's
  defp committed_by_github(c, sha) do
    path = bare(c) <> ".commit"
    raw = git(c, ["cat-file", "commit", sha])

    File.write!(
      path,
      Regex.replace(~r/^committer .*?>/m, raw, "committer GitHub <noreply@github.com>") <> "\n"
    )

    git(c, ["hash-object", "-t", "commit", "-w", path])
  end

  defp move_ref(c, branch, req) do
    %{"sha" => sha, "force" => false} = Jason.decode!(req.body)
    git(c, ["update-ref", "refs/heads/" <> branch, sha])
    {200, %{"object" => %{"sha" => sha}}}
  end

  test "behind a path prefix Ket sees and changes only its folder", c do
    Fake.commit!(c.work, "main", %{
      "web/index.html" => "<p>hi</p>\n",
      "infra/ket/scripts/hello/index.ts" => "// v1\n"
    })

    connect!(c, %{path_prefix: "/infra/ket/"})
    assert %{refs: [%{forge: "main", sha: sha, commit: commit}]} = sync!(c)
    assert sha == forge(c, "main") and commit == head(c, "main") and commit != sha

    out = op!(c, "git_commits.create", %{branch: "main", message: "v2", files: files("// v2\n")})
    assert out.forge.sha == forge(c, "main") and out.commit.sha == head(c, "main")
    assert git(c, ["show", "main:infra/ket/scripts/hello/index.ts"]) == "// v2"
    assert git(c, ["show", "main:web/index.html"]) == "<p>hi</p>"
    assert git(c, ["rev-parse", "main^"]) == sha
    assert git(c, ["log", "-1", "--format=%an", "main"]) == "ada"
    assert sync!(c).refs == []

    # a branch off Ket's commit starts at the forge's commit for it
    op!(c, "git_branches.create", %{name: "topic", from: "main"})
    assert forge(c, "topic") == forge(c, "main")

    # a commit outside the folder changes nothing here
    Fake.git!(c.work, ["fetch", "-q", "origin", "main"])
    Fake.git!(c.work, ["checkout", "-q", "-B", "main", "FETCH_HEAD"])
    Fake.commit!(c.work, "main", %{"web/index.html" => "<p>ho</p>\n"})
    at = head(c, "main")
    sync!(c)
    assert head(c, "main") == at
    out = op!(c, "git_commits.create", %{branch: "main", message: "v3", files: files("// v3\n")})
    assert git(c, ["show", "#{out.forge.sha}:web/index.html"]) == "<p>ho</p>"
  end

  # --- settings ----------------------------------------------------------------------------------------------

  test "settings: what is refused and why, who may, and back to Ket's own repository", c do
    Fake.commit!(c.work, "main", file("// v1\n"))
    base = %{integration: "github", repository: "acme/app"}

    for {extra, why} <- [
          {%{repository: "acme"}, "owner/name"},
          {%{path_prefix: "../up"}, "path_prefix"},
          {%{branch_prefix: "a..b"}, "branch_prefix"},
          {%{branch_map: [%{forge: "main", env: "nope"}]}, "no environment nope"}
        ] do
      assert {:error, %Error{code: :invalid_input, message: msg}} =
               op(c, "git_source.update", Map.merge(base, extra))

      assert msg =~ why
    end

    assert {:error, %Error{code: :invalid_input}} =
             op(c, "git_source.update", Map.put(base, :poll_seconds, -1))

    assert {:error, %Error{code: :forbidden}} = op(c, "git_source.update", base, c.dev)
    assert {:error, %Error{code: :conflict}} = op(c, "git_source.sync", %{})

    assert {:error, %Error{code: :invalid_input, details: %{reason: "no_forge"}}} =
             op(c, "git_commits.create", %{
               branch: "main",
               message: "x",
               files: files("// x\n"),
               on_conflict: "branch"
             })

    # a repository git cannot reach is refused before anything changes
    wrong = %{FakeForge.fixture("github/repo") | "clone_url" => "http://127.0.0.1:1/acme/app.git"}
    FakeForge.route(c.fake, "GET", "/repos/acme/wrong", {200, wrong})

    assert {:error, %Error{code: :connector_error}} =
             op(c, "git_source.update", %{base | repository: "acme/wrong"})

    assert op!(c, "git_source.get", %{}) == %{source: nil}

    {:ok, _} =
      op(c, "git_remotes.create", %{
        url: "https://github.com/acme/old.git",
        branch_map: [%{remote: "main", local: "main"}],
        webhook: false,
        sync: false
      })

    connect!(c)
    assert [%{args: %{"trigger" => "updated"}}] = queued(Sync)

    assert %{remotes: [%{enabled: false, paused_reason: "the project's primary" <> _}]} =
             op!(c, "git_remotes.list", %{})

    drain()
    assert [_] = Repo.all(SourceRef)

    # one tree of one repository belongs to one project
    {:ok, prj2} = Tenancy.create_project(%{org_id: c.org.id, slug: "app2", name: "App 2"})
    t2 = %{org_id: c.org.id, project_id: prj2.id}

    {:ok, i2, _} =
      Integrations.create(
        %{org_id: c.org.id},
        %{
          kind: "github",
          name: "org-github",
          config: %{"base_url" => c.fake.url, "auth" => "token"},
          credentials: %{"token" => "tok"}
        },
        c.admin.id
      )

    op!(c, "git_source.update", %{integration: i2.id})

    assert {:error, %Error{code: :conflict, message: "another project" <> _}} =
             GitSource.prepare(t2, %{integration: i2.id, repository: "acme/app"})

    assert {:ok, %{path_prefix: "two"}} =
             GitSource.prepare(t2, %{
               integration: i2.id,
               repository: "acme/app",
               path_prefix: "two"
             })

    # back to Ket's own repository, which goes on from what it has; no forge needed for that
    Fake.protect!(c.work, "main")
    assert %{source: %{mode: "ket"}} = op!(c, "git_source.update", %{mode: "ket"})

    out =
      op!(c, "git_commits.create", %{branch: "main", message: "own", files: files("// own\n")})

    assert out.forge == nil and head(c, "main") == out.commit.sha
    refute forge(c, "main") == out.commit.sha
  end
end
