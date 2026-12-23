defmodule Ket.GitSource.PullRequestsTest do
  # Pull requests beside deploy requests (14 §7.5, roadmap #269): a bare repo behind recorded GitHub API answers, as in
  # Ket.GitSource.ForgePrimaryTest. Which approvals count, merges and closes on the forge and from Ket, missed webhooks,
  # what is reported back, test cases, who a push acts as. Builds run Ket.Test.FakeBuilder, test cases the runner below.
  # Oban and the app env are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, GitSource, Integrations, Ops, Tenancy, Webhooks}
  alias Ket.Git.Store
  alias Ket.GitSource.Jobs.Poll
  alias Ket.GitSource.{PullRequest, Source, Suite}
  alias Ket.Scripts.{Deployment, DeployRequest, GitDeploy}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeForge
  alias Ket.Test.FakeGitRemote, as: Fake

  @moduletag :capture_log
  @moduletag skip: System.find_executable("git") == nil && "needs git"

  defmodule Runner do
    # answers a test case with what its ctx asks for
    def run(_target, %{fixture: ctx, bridge: "mock"}),
      do:
        {:ok,
         %{
           status: ctx["status"] || "ok",
           result: ctx["result"],
           effects: [],
           would_do: [],
           error: nil
         }}
  end

  setup do
    root = Path.join(System.tmp_dir!(), "ket-gpr-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:ket, Ket.Storage, root: Path.join(root, "objects"))
    Application.put_env(:ket, Ket.Git.Client, allow_http: true, allow_hosts: ["127.0.0.1"])
    Application.put_env(:ket, Ket.GitSource, runner: Runner)

    Application.put_env(:ket, Ket.Forges,
      allow_http: true,
      allow_hosts: ["127.0.0.1"],
      max_wait_ms: 0
    )

    fake = FakeForge.start()

    on_exit(fn ->
      FakeForge.stop(fake)

      for m <- [Ket.Storage, Ket.Git.Client, Ket.Forges, Ket.GitSource],
          do: Application.delete_env(:ket, m)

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
         plug: {Fake, root: root, push: true},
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
    FakeForge.route(fake, "GET", "/repos/acme/app/pulls", {200, []})
    me = self()

    c = %{org: org, prj: prj, prod: prod, work: work, fake: fake, me: me}

    c =
      Map.merge(c, %{
        ada: member(c, "ada", "admin"),
        grace: member(c, "grace", "admin"),
        bob: member(c, "bob", "viewer")
      })

    # linus shows no email, and no member has mallory's
    for {id, login, email} <- [
          {1, "ada", "ada@b.c"},
          {2, "grace", "grace@b.c"},
          {3, "bob", "bob@b.c"},
          {4, "linus", nil},
          {5, "mallory", "mallory@evil.example"}
        ],
        do:
          FakeForge.route(
            fake,
            "GET",
            "/users/" <> login,
            {200, %{"id" => id, "login" => login, "email" => email}}
          )

    {:ok, i, secret} =
      Integrations.create(
        %{org_id: org.id, project_id: prj.id},
        %{
          kind: "github",
          name: "github",
          config: %{"base_url" => fake.url, "auth" => "token"},
          credentials: %{"token" => "tok"}
        },
        c.ada.id
      )

    c = Map.merge(c, %{int: i, hook_secret: secret})
    Fake.commit!(work, "main", file("// v1\n"))
    Fake.commit!(work, "env/production", %{})

    {:ok, _} =
      op(c, "git_source.update", %{integration: "github", repository: "acme/app"})

    {:ok, %{status: "ok"}} = op(c, "git_source.sync", %{})
    Oban.drain_queue(queue: :git_source, with_recursion: true)
    c
  end

  # --- helpers -----------------------------------------------------------------------------------------------

  defp member(c, name, role) do
    m = Repo.insert!(%Member{email: name <> "@b.c", name: name})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: role})
    %Actor{kind: :member, id: m.id, org_id: c.org.id}
  end

  defp op(c, name, input, actor \\ nil),
    do: Ops.run(name, actor || c.ada, Map.put(input, :project_id, c.prj.id))

  defp op!(c, name, input, actor \\ nil) do
    assert {:ok, out} = op(c, name, input, actor)
    out
  end

  defp env_op(c, name, input, actor \\ nil),
    do: Ops.run(name, actor || c.ada, Map.put(input, :env_id, c.prod.id))

  defp file(text, slug \\ "hello"), do: %{"scripts/#{slug}/index.ts" => text}

  defp protect!(c),
    do:
      {:ok, _} =
        env_op(c, "environments.protection_update", %{require_approval: ["scripts:deploy"]})

  # pull request 7 of branch `topic` into env/production, by `author`, as the forge answers it now
  defp pull!(c, sha, over \\ %{}, commits \\ []) do
    p =
      FakeForge.fixture("github/pull_open")
      |> put_in(["head", "ref"], "topic")
      |> put_in(["head", "sha"], sha)
      |> Map.put("user", user("mallory"))
      |> Map.merge(over)

    open = if p["state"] == "open", do: [p], else: []
    base = Fake.git!(c.work, ["merge-base", "origin/env/production", sha])
    FakeForge.route(c.fake, "GET", "/repos/acme/app/pulls", {200, open})
    FakeForge.route(c.fake, "GET", "/repos/acme/app/pulls/7", {200, p})
    reviews!(c, [])

    FakeForge.route(
      c.fake,
      "GET",
      "/repos/acme/app/compare/env%2Fproduction...#{sha}",
      {200, %{"merge_base_commit" => %{"sha" => base}}}
    )

    commit = %{
      "sha" => sha,
      "commit" => %{
        "message" => "m",
        "author" => %{"name" => "x", "email" => "mallory@evil.example"}
      }
    }

    FakeForge.route(
      c.fake,
      "GET",
      "/repos/acme/app/compare/#{base}...#{sha}",
      {200, %{"commits" => commits ++ [commit]}}
    )

    statuses_of!(c, sha)
    p
  end

  # the statuses posted on commit `sha` come here
  defp statuses_of!(c, sha) do
    me = c.me

    FakeForge.route(c.fake, "POST", "/repos/acme/app/statuses/#{sha}", fn req ->
      s = Jason.decode!(req.body)
      send(me, {:status, s["context"], s["state"], s["description"], s["target_url"]})
      {201, %{}}
    end)
  end

  defp user(login),
    do: %{
      "id" => %{"ada" => 1, "grace" => 2, "bob" => 3, "linus" => 4, "mallory" => 5}[login],
      "login" => login
    }

  defp review(login, sha, state \\ "APPROVED"),
    do: %{
      "id" => System.unique_integer([:positive, :monotonic]),
      "user" => user(login),
      "state" => state,
      "commit_id" => sha,
      "submitted_at" => "2026-11-20T10:00:00Z"
    }

  defp reviews!(c, list),
    do: FakeForge.route(c.fake, "GET", "/repos/acme/app/pulls/7/reviews", {200, list})

  defp deliver(c, type, body) do
    raw =
      body |> Map.put("repository", %{"id" => 1, "full_name" => "acme/app"}) |> Jason.encode!()

    sig = :crypto.mac(:hmac, :sha256, c.hook_secret, raw) |> Base.encode16(case: :lower)
    headers = [{"x-github-event", type}, {"x-hub-signature-256", "sha256=" <> sig}]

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

  # the forge says pull request 7 changed, and Ket looks
  defp look(c) do
    :ok = deliver(c, "pull_request", %{"action" => "x", "pull_request" => %{"number" => 7}})
    drain()
  end

  defp drain, do: Oban.drain_queue(queue: :git_source, with_recursion: true)

  defp row, do: Repo.one!(PullRequest)
  defp request, do: Repo.get!(DeployRequest, row().deploy_request_id)

  defp live(c) do
    [d] =
      Repo.all(
        from d in Deployment, where: d.env_id == ^c.prod.id and d.status in ^Deployment.live()
      )

    Repo.get!(Ket.Scripts.Version, d.script_version_id) |> then(&{&1.number, d})
  end

  defp events(type) do
    for j <- Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Ket.Webhooks.Dispatch),
        j.args["type"] == type,
        do: j.args["object"]
  end

  defp statuses(acc \\ %{}) do
    receive do
      {:status, context, state, text, _url} ->
        statuses(Map.put(acc, context, {state, text}))
    after
      0 -> acc
    end
  end

  # merges topic into the env branch on the forge, as `by`
  defp merge!(c, p, by) do
    Fake.git!(c.work, ["checkout", "-q", "env/production"])
    Fake.git!(c.work, ["merge", "-q", "--no-ff", "-m", "Merge #7", p["head"]["sha"]])
    Fake.git!(c.work, ["push", "-q", "origin", "env/production"])
    sha = Fake.git!(c.work, ["rev-parse", "HEAD"])
    statuses_of!(c, sha)

    p =
      Map.merge(p, %{
        "state" => "closed",
        "merged" => true,
        "merge_commit_sha" => sha,
        "merged_by" => user(by)
      })

    FakeForge.route(c.fake, "GET", "/repos/acme/app/pulls", {200, []})
    FakeForge.route(c.fake, "GET", "/repos/acme/app/pulls/7", {200, p})
    sha
  end

  # --- approvals and merges on the forge -----------------------------------------------------------------------

  test "an approval counts only from a mapped member who did not write it, for the head; the merge then deploys",
       c do
    protect!(c)
    sha = Fake.commit!(c.work, "topic", file("// v2\n"))
    p = pull!(c, sha, %{"user" => user("ada")})
    look(c)

    assert %{state: :open, fork: false, error: nil, authors: [author]} = row()
    assert author == c.ada.id
    assert %{status: :pending, source: :forge_pr, branch: "pull/7", approved_by: nil} = request()
    assert request().created_by == c.ada.id
    assert [%{"number" => 7, "author" => "ada"}] = events("forge_pr.opened")

    assert %{
             "ket/build" => {"success", "1 script built"},
             "ket/test" => {"success", "no test cases" <> _},
             "ket/approval" => {"pending", "waits for an approval by" <> _}
           } = statuses()

    old = Fake.git!(c.work, ["rev-parse", "main"])

    for {who, at, why} <- [
          {"ada", sha, "they wrote or pushed part of the change"},
          {"mallory", sha, "no Ket member"},
          {"linus", sha, "no Ket member"},
          {"bob", sha, "they lack scripts:deploy"},
          {"grace", old, "it is for an older commit"}
        ] do
      reviews!(c, [review(who, at)])
      look(c)
      assert [%{"user" => ^who, "counts" => false, "why" => got}] = row().approvals
      assert got =~ why
      assert request().approved_by == nil
      assert %{"ket/approval" => {"pending", text}} = statuses()
      assert text =~ "#{who} does not count: "
    end

    # nothing was built again for them
    reviews!(c, [review("grace", sha)])
    look(c)
    assert %{approved_by: by, approved_via: :forge, status: :pending} = request()
    assert by == c.grace.id
    assert statuses() == %{"ket/approval" => {"success", "approved by grace"}}

    # who counts can take it back
    reviews!(c, [review("grace", sha), review("grace", sha, "CHANGES_REQUESTED")])
    look(c)
    assert request().approved_by == nil
    assert %{"ket/approval" => {"failure", "grace asked for changes"}} = statuses()
    reviews!(c, [review("grace", sha)])
    look(c)

    {before, _} = live(c)
    asked = request()
    merged = merge!(c, p, "grace")
    look(c)
    assert {now, %{created_by: _}} = live(c)
    assert now > before
    assert %{state: :merged, merge_sha: ^merged} = row()
    assert %{status: :applied, decided_by: decided} = Repo.get!(DeployRequest, asked.id)
    assert decided == c.grace.id
    assert Repo.all(from d in DeployRequest, where: d.status == :pending) == []
    assert [%{"merged_by" => "grace"}] = events("forge_pr.merged")

    # the forge hears that it runs
    assert %{"ket/deploy/production" => {"success", _}} = statuses()
  end

  test "the poll settles a merge whose webhooks never came", c do
    protect!(c)
    sha = Fake.commit!(c.work, "topic", file("// v2\n"))
    p = pull!(c, sha)

    late = fn ->
      Repo.update_all(Source, set: [last_pulls_at: ago(301), last_sync_at: ago(61)])
    end

    late.()
    :ok = Poll.perform(%Oban.Job{})
    drain()
    assert %{status: :pending} = asked = request()

    # approved and merged between two looks
    reviews!(c, [review("grace", sha)])
    merge!(c, p, "mallory")
    late.()
    :ok = Poll.perform(%Oban.Job{})
    drain()
    assert %{status: :applied, approved_via: :forge} = Repo.get!(DeployRequest, asked.id)
    assert {2, _} = live(c)
    assert Store.ref(GitDeploy.repo(c.prj.id), GitDeploy.deployed_ref("production")) != nil
  end

  defp ago(s), do: DateTime.add(DateTime.utc_now(), -s)

  test "merged without an approval that counts, or with more than was approved, the deploy waits",
       c do
    protect!(c)
    sha = Fake.commit!(c.work, "topic", file("// v2\n"))
    p = pull!(c, sha)
    look(c)
    merge!(c, p, "mallory")
    look(c)
    assert {1, _} = live(c)
    assert %{status: :superseded} = request()
    assert [%{branch: "env/production"}] = pending()

    # an approved one, but somebody pushed something else to the branch before it was followed
    sha = Fake.commit!(c.work, "topic", file("// v3\n"))
    Repo.delete_all(PullRequest)
    p = pull!(c, sha)
    reviews!(c, [review("grace", sha)])
    look(c)
    assert %{approved_by: "mem_" <> _} = asked = request()
    merge!(c, p, "grace")
    Fake.commit!(c.work, "env/production", file("// sneaky\n", "other"))
    look(c)
    assert {1, _} = live(c)

    assert %{status: :superseded, reason: "superseded by dpr_" <> _} =
             Repo.get!(DeployRequest, asked.id)

    assert [%{branch: "env/production"}] = pending()
  end

  defp pending, do: Repo.all(from d in DeployRequest, where: d.status == :pending)

  test "a pull request closed without merging rejects its deploy request; one from a fork gets none",
       c do
    protect!(c)
    sha = Fake.commit!(c.work, "topic", file("// v2\n"))
    p = pull!(c, sha)
    look(c)
    assert %{status: :pending} = asked = request()

    pull!(c, sha, %{"state" => "closed"})
    look(c)
    assert %{status: :rejected, decided_by: "system"} = Repo.get!(DeployRequest, asked.id)
    assert [_] = events("forge_pr.closed")

    Repo.delete_all(PullRequest)
    statuses()
    pull!(c, sha, %{"head" => put_in(p["head"], ["repo", "id"], 99)})
    look(c)

    assert %{fork: true, deploy_request_id: nil, commit: nil, error: "it comes from a fork" <> _} =
             row()

    assert statuses() == %{}
    assert pending() == []
  end

  test "whoever committed or pushed to it cannot approve it, whatever email the commits have",
       c do
    protect!(c)
    sha = Fake.commit!(c.work, "topic", file("// v2\n"))
    # grace's own account, by its public email, and linus, who is linked to her only later
    commit = fn login ->
      %{
        "sha" => String.duplicate("a", 40),
        "commit" => %{"author" => %{"email" => "1+x@users.noreply.github.com"}},
        "author" => user(login)
      }
    end

    refused = fn who ->
      reviews!(c, [review(who, sha)])
      look(c)
      assert [%{"counts" => false, "why" => why}] = row().approvals
      assert request().approved_by == nil
      why
    end

    pull!(c, sha, %{}, [commit.("grace")])
    assert refused.("grace") =~ "wrote or pushed"
    assert row().authors == [c.grace.id]

    assert {:error, %Error{code: :forbidden}} =
             env_op(c, "deploy_requests.approve", %{id: request().id}, c.grace)

    Repo.delete_all(PullRequest)
    pull!(c, sha, %{}, [commit.("linus")])
    assert refused.("linus") =~ "no Ket member"
    link!(c, c.grace, "linus")
    assert refused.("linus") =~ "wrote or pushed"
    assert refused.("grace") =~ "wrote or pushed"

    # the push is reported after Ket saw the head
    Repo.delete_all(PullRequest)
    pull!(c, sha)
    look(c)
    assert row().authors == []
    push(c, sha, "grace", "topic")
    assert refused.("grace") =~ "wrote or pushed"
  end

  test "with more commits than Ket reads no approval counts", c do
    protect!(c)
    sha = Fake.commit!(c.work, "topic", file("// v2\n"))

    pull!(c, sha, %{}, List.duplicate(%{"sha" => String.duplicate("a", 40)}, 1000))
    reviews!(c, [review("grace", sha)])

    # also not at the second look, which reads no commits
    for _ <- 1..2 do
      look(c)
      assert [%{"counts" => false, "why" => "it has more commits" <> _}] = row().approvals
      assert request().approved_by == nil
    end

    assert {:error, %Error{details: %{reason: "authors_unknown"}}} =
             env_op(c, "deploy_requests.approve", %{id: request().id}, c.grace)
  end

  defp link!(c, member, login) do
    assert {:ok, _} =
             Ops.run("members.forge_identities_update", c.ada, %{
               org_id: c.org.id,
               member_id: member.id,
               project_id: c.prj.id,
               link: [%{integration: "github", login: login}]
             })
  end

  # --- from Ket ------------------------------------------------------------------------------------------------

  test "approved in Ket: the forge gets a review, and the merge from Ket deploys", c do
    protect!(c)
    sha = Fake.commit!(c.work, "topic", file("// v2\n"))
    p = pull!(c, sha, %{"user" => user("ada")})
    look(c)
    id = row().id
    asked = request()

    assert {:error, %Error{details: %{reason: "approval_required"}}} =
             op(c, "forge_pull_requests.merge", %{id: id})

    assert {:error, %Error{code: :forbidden}} =
             env_op(c, "deploy_requests.approve", %{id: asked.id})

    op!(c, "git_source.update", %{deploy_approval: "forge"})

    assert {:error, %Error{details: %{reason: "approve_on_forge"}}} =
             env_op(c, "deploy_requests.approve", %{id: asked.id}, c.grace)

    op!(c, "git_source.update", %{deploy_approval: "forge_or_ket"})

    # the review shows up as the integration's own account, here linus
    FakeForge.route(c.fake, "POST", "/repos/acme/app/pulls/7/reviews", fn _req ->
      reviews!(c, [review("linus", sha)])
      {200, %{}}
    end)

    assert {:ok, %{status: status, approved_via: via}} =
             env_op(c, "deploy_requests.approve", %{id: asked.id}, c.grace)

    assert {to_string(status), to_string(via)} == {"pending", "ket"}
    drain()
    assert %{"reviewed_as" => ["4"], "review_error" => nil} = row().checks
    look(c)
    assert row().approvals == []
    assert %{approved_by: by} = request()
    assert by == c.grace.id

    FakeForge.route(c.fake, "PUT", "/repos/acme/app/pulls/7/merge", fn _req ->
      {200, %{"merged" => true, "sha" => merge!(c, p, "linus")}}
    end)

    assert {:error, %Error{code: :forbidden}} =
             op(c, "forge_pull_requests.merge", %{id: id}, c.bob)

    assert %{state: "merged", merged_by: "ada"} = op!(c, "forge_pull_requests.merge", %{id: id})
    assert {2, _} = live(c)
    assert %{status: :applied} = Repo.get!(DeployRequest, asked.id)
    assert {:error, %Error{code: :conflict}} = op(c, "forge_pull_requests.merge", %{id: id})
  end

  test "a refused merge says why, and closing from Ket rejects", c do
    sha = Fake.commit!(c.work, "topic", file("// v2\n"))
    pull!(c, sha)
    look(c)
    id = row().id

    FakeForge.route(
      c.fake,
      "PUT",
      "/repos/acme/app/pulls/7/merge",
      {405, %{"message" => "Required status check is expected."}}
    )

    assert {:error, %Error{message: why, details: %{reason: "forge_rejected"}}} =
             op(c, "forge_pull_requests.merge", %{id: id})

    assert why =~ "Required status check"

    FakeForge.route(c.fake, "PATCH", "/repos/acme/app/pulls/7", fn _req ->
      pull!(c, sha, %{"state" => "closed"})
      {200, %{}}
    end)

    assert %{state: "closed"} = op!(c, "forge_pull_requests.close", %{id: id})
    assert %{status: :rejected} = request()
    assert {1, _} = live(c)
  end

  test "a branch Ket made is deleted once its pull request is over", c do
    Fake.protect!(c.work, "main")

    FakeForge.route(c.fake, "POST", "/repos/acme/app/pulls", fn req ->
      %{"head" => head, "base" => base, "title" => title} = Jason.decode!(req.body)
      sha = Fake.git!(bare(c), ["rev-parse", head])

      p =
        FakeForge.fixture("github/pull_open")
        |> Map.merge(%{"title" => title, "user" => user("linus")})
        |> put_in(["head", "ref"], head)
        |> put_in(["head", "sha"], sha)
        |> put_in(["base", "ref"], base)

      base = Fake.git!(bare(c), ["merge-base", base, sha])
      FakeForge.route(c.fake, "GET", "/repos/acme/app/pulls/7", {200, p})
      reviews!(c, [])

      for {spec, body} <- [
            {"main...#{sha}", %{"merge_base_commit" => %{"sha" => base}}},
            {"#{base}...#{sha}", %{"commits" => []}}
          ],
          do: FakeForge.route(c.fake, "GET", "/repos/acme/app/compare/" <> spec, {200, body})

      {201, p}
    end)

    files = [%{path: "scripts/hello/index.ts", content: "// v2\n"}]

    assert %{forge: %{pull_request: %{number: 7}}} =
             op!(c, "git_commits.create", %{branch: "main", message: "v2", files: files})

    drain()
    assert %{state: :open, opened_by_ket: true, authors: authors, deploy_request_id: nil} = row()
    assert authors == [c.ada.id]
    branch = row().source_branch
    assert Fake.git!(bare(c), ["branch", "--list", branch]) != ""

    p = FakeForge.fixture("github/pull_open") |> Map.put("state", "closed")
    p = p |> put_in(["head", "ref"], branch) |> put_in(["head", "sha"], row().head_sha)

    FakeForge.route(
      c.fake,
      "GET",
      "/repos/acme/app/pulls/7",
      {200, put_in(p, ["base", "ref"], "main")}
    )

    look(c)
    assert row().state == :closed
    assert Fake.git!(bare(c), ["branch", "--list", branch]) == ""
    assert [_] = events("forge_pr.opened")
  end

  defp bare(c), do: String.trim_trailing(c.work, ".work")

  test "with a path prefix the pull request deploys only that folder", c do
    in_folder = fn text, extra ->
      Map.merge(%{"ket/scripts/hello/index.ts" => text}, extra)
    end

    Fake.commit!(c.work, "env/production", in_folder.("// v1\n", %{"README.md" => "x"}))
    op!(c, "git_source.update", %{path_prefix: "ket"})
    op!(c, "git_source.sync", %{})
    drain()
    protect!(c)

    sha = Fake.commit!(c.work, "topic", in_folder.("// fail: nope\n", %{"README.md" => "y"}))
    pull!(c, sha)
    look(c)
    assert %{"ket/build" => {"failure", "hello: nope"}} = statuses()

    sha = Fake.commit!(c.work, "topic", in_folder.("// v2\n", %{}))
    p = pull!(c, sha)
    reviews!(c, [review("grace", sha)])
    look(c)
    assert %{changes: [%{"slug" => "hello"}], approved_by: "mem_" <> _} = asked = request()
    assert row().commit != sha
    merge!(c, p, "grace")
    look(c)
    assert %{status: :applied} = Repo.get!(DeployRequest, asked.id)
  end

  # --- reports ---------------------------------------------------------------------------------------------------

  test "failing builds and test cases are reported with why, and run again when asked", c do
    cases = [
      %{
        "hook" => "crash.report",
        "ctx" => %{"result" => %{"a" => 1, "b" => 2}},
        "expect" => %{"result" => %{"a" => 1}}
      },
      %{"name" => "says no", "hook" => "crash.report", "ctx" => %{"status" => "error"}}
    ]

    tests = %{"scripts/hello/ket.tests.json" => Jason.encode!(%{"cases" => cases})}
    sha = Fake.commit!(c.work, "topic", Map.merge(file("// v2\n"), tests))
    pull!(c, sha)
    look(c)

    assert %{
             "ket/build" => {"success", _},
             "ket/test" => {"failure", "1 of 2 failed: hello: says no: status error, expected ok"}
           } = statuses()

    assert %{checks: [%{name: "build", state: "success"}, %{name: "test", state: "failure"}]} =
             op!(c, "forge_pull_requests.get", %{id: row().id})

    # nothing new to say
    look(c)
    assert statuses() == %{}

    :ok =
      deliver(c, "check_run", %{"action" => "rerequested", "check_run" => %{"head_sha" => sha}})

    drain()
    assert %{"ket/test" => {"failure", _}} = statuses()

    sha = Fake.commit!(c.work, "topic", file("// fail: no such module\n"))
    pull!(c, sha)
    look(c)
    assert %{"ket/build" => {"failure", "hello: no such module"}} = statuses()
    assert %{error: error, deploy_request_id: _} = row()
    assert error =~ "no such module"
  end

  test "a forge that takes no report is said on the source and stops nothing", c do
    sha = Fake.commit!(c.work, "topic", file("// v2\n"))
    pull!(c, sha)

    FakeForge.route(
      c.fake,
      "POST",
      "/repos/acme/app/statuses/#{sha}",
      {403, %{"message" => "Resource not accessible"}}
    )

    look(c)
    assert %{source: %{status: "ok", checks_error: error}} = op!(c, "git_source.get", %{})
    assert error =~ "did not take ket/build" and error =~ "checks: false"
    assert %{status: :pending} = request()

    op!(c, "git_source.update", %{checks: false})
    before = length(FakeForge.log(c.fake))
    assert :ok = GitSource.deployed(c.prod, nil)
    assert %{success: _} = drain()
    assert Enum.drop(FakeForge.log(c.fake), before) |> Enum.all?(&(&1.method == "GET"))
  end

  test "a GitHub App gets one check run with annotations", c do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    FakeForge.route(c.fake, "GET", "/app/installations", {200, [%{"id" => 1}]})

    FakeForge.route(
      c.fake,
      "POST",
      "/app/installations/1/access_tokens",
      {201, %{"token" => "ghs_x", "expires_at" => "2099-01-01T00:00:00Z"}}
    )

    {:ok, _, _} =
      Integrations.create(
        %{org_id: c.org.id, project_id: c.prj.id},
        %{
          kind: "github",
          name: "app",
          config: %{"base_url" => c.fake.url, "auth" => "app", "app_id" => "77"},
          credentials: %{"private_key" => pem}
        },
        c.ada.id
      )

    op!(c, "git_source.update", %{integration: "app"})
    me = c.me

    FakeForge.route(c.fake, "POST", "/repos/acme/app/check-runs", fn req ->
      send(me, {:check, Jason.decode!(req.body)})
      {201, %{}}
    end)

    sha = Fake.commit!(c.work, "topic", file("// fail: no such module\n"))
    pull!(c, sha)
    {:ok, _} = op(c, "git_source.sync", %{})
    drain()

    assert_received {:check,
                     %{"name" => "Ket", "head_sha" => ^sha, "conclusion" => "failure"} = run}

    assert run["output"]["summary"] =~ "**Build:** hello: no such module"
    assert Map.keys(statuses()) -- ["ket/approval"] == []
  end

  test "test case files", _c do
    ok = ~s({"cases": [{"hook": "crash.report", "ctx": {}}]})
    assert {:ok, [_]} = Suite.parse(ok)
    assert {:error, "it is not JSON" <> _} = Suite.parse("{")
    assert {:error, "it must be" <> _} = Suite.parse("[]")
    assert {:error, "a case needs" <> _} = Suite.parse(~s({"cases": [{"hook": "x"}]}))

    many = Jason.encode!(%{"cases" => List.duplicate(%{"hook" => "x", "ctx" => %{}}, 3)})
    boot = Application.get_env(:ket, :boot, [])
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    Application.put_env(:ket, :boot, Keyword.put(boot, :git_test_max_cases, 2))
    assert {:error, "3 cases, at most 2 " <> why} = Suite.parse(many)
    assert why =~ "KET_GIT_TEST_MAX_CASES"

    out =
      {:ok,
       %{
         status: "ok",
         result: %{a: %{b: 1, c: 2}, l: [1, 2]},
         effects: [%{"t" => "log", "msg" => "x"}],
         would_do: [%{op: "kv.set", args: %{key: "k"}}]
       }}

    assert Suite.check(out, %{"result" => %{"a" => %{"b" => 1}, "l" => [1, 2]}}) == nil
    assert Suite.check(out, %{"result" => %{"l" => [1]}}) =~ "expected"
    assert Suite.check(out, %{"effects" => [%{"t" => "log"}]}) == nil

    assert Suite.check(out, %{"would_do" => [%{"op" => "kv.set", "args" => %{"key" => "k"}}]}) ==
             nil

    assert Suite.check(out, %{"would_do" => [%{"op" => "kv.delete"}]}) =~ "no write like"
    assert Suite.check(out, %{"status" => "error"}) == "status ok, expected error"
  end

  # --- who is who ---------------------------------------------------------------------------------------------------

  test "a push acts as the member whose account pushed it; one who may not write scripts waits",
       c do
    sha = Fake.commit!(c.work, "env/production", file("// v2\n"))
    push(c, sha, "grace")
    assert {2, %{created_by: by}} = live(c)
    assert by == c.grace.id

    sha = Fake.commit!(c.work, "env/production", file("// v3\n"))
    push(c, sha, "bob")
    assert {2, _} = live(c)
    assert [%{reason: reason}] = pending()
    assert reason =~ "scripts:write"
  end

  defp push(c, sha, who, branch \\ "env/production") do
    body = %{"ref" => "refs/heads/" <> branch, "after" => sha, "sender" => user(who)}
    :ok = deliver(c, "push", body)
    drain()
  end

  test "linked accounts: everybody their own, members:manage everybody's, one member each", c do
    link = fn actor, member, login ->
      Ops.run("members.forge_identities_update", actor, %{
        org_id: c.org.id,
        member_id: member.id,
        project_id: c.prj.id,
        link: [%{integration: "github", login: login}]
      })
    end

    host = "127.0.0.1"

    assert {:ok, %{accounts: [%{login: "linus", user_id: "4", host: ^host}]}} =
             link.(c.bob, c.bob, "@linus")

    assert {:error, %Error{code: :forbidden}} = link.(c.bob, c.grace, "mallory")
    assert {:error, %Error{code: :conflict}} = link.(c.ada, c.grace, "linus")
    assert {:error, %Error{details: %{reason: "forge_account"}}} = link.(c.ada, c.grace, "nobody")

    assert {:error, %Error{code: :forbidden}} =
             Ops.run("members.forge_identities_get", c.bob, %{
               org_id: c.org.id,
               member_id: c.grace.id
             })

    assert {:ok, %{accounts: []}} =
             Ops.run("members.forge_identities_update", c.ada, %{
               org_id: c.org.id,
               member_id: c.bob.id,
               unlink: [%{host: host, user_id: "4"}]
             })

    # a link lets an account without a public email approve
    assert {:ok, _} = link.(c.ada, c.grace, "linus")
    protect!(c)
    sha = Fake.commit!(c.work, "topic", file("// v2\n"))
    pull!(c, sha)
    reviews!(c, [review("linus", sha)])
    look(c)
    assert request().approved_by == c.grace.id
  end
end
