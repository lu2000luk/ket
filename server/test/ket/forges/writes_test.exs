defmodule Ket.Forges.WritesTest do
  # The write half of the forge clients (14 §7.3, §7.4, #268) against recorded answers: where a repository is cloned
  # from, what git logs in as, what a branch's rules say, one commit through each commit API with the parent it was
  # made on, and the pull or merge request; branch pushes as webhook events. The app env is node-global: not async.
  use ExUnit.Case, async: false

  alias Ket.Forges.{Bitbucket, BitbucketDC, Forgejo, Gitea, GitHub, GitLab}
  alias Ket.Test.FakeForge

  @parent "ae1d9fb46aa2b07ee9836d49862ec4e2c46fbbba"
  @blob "8ab686eafeb1f44702738c8b0f24f2567c36da6d"
  @new "3b18e512dba79e4c8300dd08aeb37f8e728b8dad"

  setup do
    fake = FakeForge.start()

    Application.put_env(:ket, Ket.Forges,
      allow_http: true,
      allow_hosts: ["127.0.0.1"],
      max_wait_ms: 0
    )

    on_exit(fn ->
      FakeForge.stop(fake)
      Application.delete_env(:ket, Ket.Forges)
    end)

    %{fake: fake}
  end

  defp inst(kind, config, creds \\ %{"token" => "t"}),
    do: %{id: nil, name: kind, kind: kind, config: config, credentials: creds, cursor: %{}}

  defp get(c, path, fixture),
    do: FakeForge.route(c.fake, "GET", path, {200, FakeForge.fixture(fixture)})

  # answers with `response` and sends the decoded body here
  defp capture(c, method, path, response) do
    me = self()

    FakeForge.route(c.fake, method, path, fn req ->
      send(me, {path, req.body})
      response
    end)
  end

  defp sent(path) do
    assert_received {^path, body}
    Jason.decode!(body)
  end

  defp commit(over \\ %{}) do
    Map.merge(
      %{
        branch: "main",
        parent: @parent,
        create: false,
        message: "change hello\n",
        author: %{name: "Ada", email: "ada@example.com"},
        files: [
          %{path: "scripts/hello/index.ts", mode: "100644", content: "v2\n", old: @blob},
          %{path: "scripts/hello/run.sh", mode: "100755", content: "#!\n", old: nil},
          %{path: "scripts/old/index.ts", mode: "100644", content: nil, old: @blob}
        ]
      },
      over
    )
  end

  @pr %{title: "add welcome-mail", body: "b", source: "ket/ada/3b18e512db", target: "main"}

  test "GitHub: rulesets and classic protection, a Git Database commit, a pull request", c do
    i = inst("github", %{"base_url" => c.fake.url, "auth" => "token"})
    get(c, "/repos/acme/app", "github/repo")

    assert {:ok, %{clone_url: "https://github.com/acme/app.git", default_branch: "main"}} =
             GitHub.remote(i, "acme/app")

    assert GitHub.git_auth(i) == {:ok, {"x-access-token", "t"}}

    get(c, "/repos/acme/app/rules/branches/main", "github/rules_branches")
    assert GitHub.protection(i, "acme/app", "main") == {:ok, %{review: false, signed: true}}

    get(c, "/repos/acme/app/branches/old/protection", "github/branch_protection")
    assert GitHub.protection(i, "acme/app", "old") == {:ok, %{review: false, signed: false}}

    # who may bypass a required pull request is not listed: the push finds out, as when neither is readable
    assert GitHub.protection(i, "acme/app", "free") == {:ok, %{review: false, signed: false}}

    git = "/repos/acme/app/git"

    FakeForge.route(
      c.fake,
      "GET",
      "#{git}/commits/#{@parent}",
      {200, %{"tree" => %{"sha" => "basetree"}}}
    )

    capture(c, "POST", git <> "/blobs", {201, %{"sha" => "b1"}})
    capture(c, "POST", git <> "/trees", {201, %{"sha" => "t1"}})
    capture(c, "POST", git <> "/commits", {201, %{"sha" => @new}})
    capture(c, "PATCH", git <> "/refs/heads/main", {200, %{"object" => %{"sha" => @new}}})
    capture(c, "POST", git <> "/refs", {201, %{}})

    assert GitHub.commit_files(i, "acme/app", commit()) == {:ok, @new}

    assert %{"base_tree" => "basetree", "tree" => tree} = sent(git <> "/trees")

    assert tree == [
             %{
               "path" => "scripts/hello/index.ts",
               "mode" => "100644",
               "type" => "blob",
               "sha" => "b1"
             },
             %{
               "path" => "scripts/hello/run.sh",
               "mode" => "100755",
               "type" => "blob",
               "sha" => "b1"
             },
             %{
               "path" => "scripts/old/index.ts",
               "mode" => "100644",
               "type" => "blob",
               "sha" => nil
             }
           ]

    assert %{"parents" => [@parent], "author" => %{"name" => "Ada"}} = sent(git <> "/commits")
    assert sent(git <> "/refs/heads/main") == %{"sha" => @new, "force" => false}

    assert GitHub.commit_files(i, "acme/app", commit(%{create: true, branch: "ket/x"})) ==
             {:ok, @new}

    assert sent(git <> "/refs") == %{"ref" => "refs/heads/ket/x", "sha" => @new}

    # another push won: the forge's own words reach the caller
    FakeForge.route(
      c.fake,
      "PATCH",
      git <> "/refs/heads/main",
      {422, %{"message" => "Update is not a fast forward"}}
    )

    assert {:error, msg} = GitHub.commit_files(i, "acme/app", commit())
    assert msg =~ "Update is not a fast forward"

    capture(c, "POST", "/repos/acme/app/pulls", {201, FakeForge.fixture("github/pull")})

    assert GitHub.create_pr(i, "acme/app", @pr) ==
             {:ok, %{number: 42, url: "https://github.com/acme/app/pull/42"}}

    assert %{"head" => "ket/ada/3b18e512db", "base" => "main"} = sent("/repos/acme/app/pulls")
  end

  test "GitLab: push levels and push rules, a commit with actions, a merge request", c do
    i = inst("gitlab", %{"base_url" => c.fake.url})
    p = "/projects/acme%2Ftools%2Fapp"
    get(c, p, "gitlab/project")

    assert {:ok, %{clone_url: "https://gitlab.com/acme/tools/app.git"}} =
             GitLab.remote(i, "acme/tools/app")

    assert GitLab.git_auth(i) == {:ok, {"oauth2", "t"}}

    get(c, p <> "/protected_branches", "gitlab/protected_branches")
    assert GitLab.protection(i, "acme/tools/app", "main") == {:ok, %{review: true, signed: false}}

    assert GitLab.protection(i, "acme/tools/app", "release/1") ==
             {:ok, %{review: false, signed: false}}

    FakeForge.route(c.fake, "GET", p <> "/push_rule", {200, %{"reject_unsigned_commits" => true}})
    assert {:ok, %{signed: true}} = GitLab.protection(i, "acme/tools/app", "x")

    for f <- ["scripts%2Fhello%2Findex.ts", "scripts%2Fold%2Findex.ts"],
        do:
          FakeForge.route(
            c.fake,
            "GET",
            "#{p}/repository/files/#{f}",
            {200, %{"last_commit_id" => "last1"}}
          )

    commits = p <> "/repository/commits"
    capture(c, "POST", commits, {201, FakeForge.fixture("gitlab/commit")})

    assert GitLab.commit_files(i, "acme/tools/app", commit()) ==
             {:ok, "ed899a2f4b50b4370feeea94676502b42383c746"}

    body = sent(commits)
    assert body["branch"] == "main" and body["author_email"] == "ada@example.com"
    refute Map.has_key?(body, "start_sha")

    assert [
             %{"action" => "update", "last_commit_id" => "last1", "encoding" => "base64"},
             %{"action" => "create", "file_path" => "scripts/hello/run.sh"},
             %{"action" => "chmod", "execute_filemode" => true},
             %{"action" => "delete", "file_path" => "scripts/old/index.ts"}
           ] = body["actions"]

    {:ok, _} = GitLab.commit_files(i, "acme/tools/app", commit(%{create: true, branch: "ket/x"}))
    assert sent(commits)["start_sha"] == @parent

    capture(c, "POST", p <> "/merge_requests", {201, FakeForge.fixture("gitlab/merge_request")})

    assert GitLab.create_pr(i, "acme/tools/app", @pr) ==
             {:ok, %{number: 3, url: "https://gitlab.com/acme/tools/app/-/merge_requests/3"}}
  end

  test "Gitea and Forgejo: branch protections, the contents API, a pull request", c do
    for {mod, kind} <- [{Gitea, "gitea"}, {Forgejo, "forgejo"}] do
      i = inst(kind, %{"base_url" => c.fake.url <> "/api/v1"})
      get(c, "/api/v1/repos/acme/app", "gitea/repo")

      assert {:ok, %{clone_url: "https://code.example.com/acme/app.git"}} =
               mod.remote(i, "acme/app")

      get(c, "/api/v1/repos/acme/app/branch_protections", "gitea/branch_protections")
      assert mod.protection(i, "acme/app", "main") == {:ok, %{review: true, signed: false}}
      assert mod.protection(i, "acme/app", "signed/a") == {:ok, %{review: false, signed: true}}

      contents = "/api/v1/repos/acme/app/contents"
      capture(c, "POST", contents, {201, FakeForge.fixture("gitea/contents_commit")})

      assert mod.commit_files(i, "acme/app", commit()) ==
               {:ok, "2d2cb1f1b1a2f0f5a1c7a1d7b0b8e5a3c5d1e2f3"}

      body = sent(contents)
      assert body["branch"] == "main"

      assert [
               %{"operation" => "update", "sha" => @blob},
               %{"operation" => "create"},
               %{"operation" => "delete", "sha" => @blob}
             ] = body["files"]

      {:ok, _} = mod.commit_files(i, "acme/app", commit(%{create: true, branch: "ket/x"}))
      assert %{"branch" => @parent, "new_branch" => "ket/x"} = sent(contents)

      capture(c, "POST", "/api/v1/repos/acme/app/pulls", {201, FakeForge.fixture("gitea/pull")})
      assert {:ok, %{number: 5}} = mod.create_pr(i, "acme/app", @pr)
    end
  end

  test "Bitbucket Cloud: push restrictions, a form commit on its parent, a pull request", c do
    i = inst("bitbucket", %{"base_url" => c.fake.url})
    get(c, "/repositories/acme/app", "bitbucket/repository")

    # without the user name Bitbucket puts into the link
    assert {:ok, %{clone_url: "https://bitbucket.org/acme/app.git", default_branch: "main"}} =
             Bitbucket.remote(i, "acme/app")

    assert Bitbucket.git_auth(i) == {:ok, {"x-token-auth", "t"}}

    get(c, "/repositories/acme/app/branch-restrictions", "bitbucket/branch_restrictions")
    assert {:ok, %{review: true}} = Bitbucket.protection(i, "acme/app", "main")
    assert {:ok, %{review: false}} = Bitbucket.protection(i, "acme/app", "release/1")

    src = "/repositories/acme/app/src"

    capture(
      c,
      "POST",
      src,
      {201, [{"location", "https://api.bitbucket.org/2.0/repositories/acme/app/commit/#{@new}"}],
       ""}
    )

    assert Bitbucket.commit_files(i, "acme/app", commit()) == {:ok, @new}
    assert_received {^src, body}
    form = body |> URI.query_decoder() |> Enum.to_list()
    assert {"parents", @parent} in form and {"branch", "main"} in form
    assert {"author", "Ada <ada@example.com>"} in form
    assert {"/scripts/hello/index.ts", "v2\n"} in form
    assert {"files", "/scripts/old/index.ts"} in form

    pulls = "/repositories/acme/app/pullrequests"
    capture(c, "POST", pulls, {201, FakeForge.fixture("bitbucket/pullrequest")})

    assert Bitbucket.create_pr(i, "acme/app", @pr) ==
             {:ok, %{number: 8, url: "https://bitbucket.org/acme/app/pull-requests/8"}}
  end

  test "Bitbucket Data Center: branch permissions and pull requests; it commits by push only",
       c do
    i = inst("bitbucket_dc", %{"base_url" => c.fake.url <> "/rest/api/1.0"})
    repo = "/rest/api/1.0/projects/ACME/repos/app"
    get(c, repo, "bitbucket_dc/repo")

    assert {:ok, %{clone_url: "https://bitbucket.example.com/scm/acme/app.git"}} =
             BitbucketDC.remote(i, "ACME/app")

    get(
      c,
      "/rest/branch-permissions/1.0/projects/ACME/repos/app/restrictions",
      "bitbucket_dc/restrictions"
    )

    assert {:ok, %{review: true}} = BitbucketDC.protection(i, "ACME/app", "main")
    assert {:ok, %{review: false}} = BitbucketDC.protection(i, "ACME/app", "dev")

    assert {:error, msg} = BitbucketDC.commit_files(i, "ACME/app", commit())
    assert msg =~ "write_via to push"

    capture(
      c,
      "POST",
      repo <> "/pull-requests",
      {201, FakeForge.fixture("bitbucket_dc/pull_request")}
    )

    assert {:ok, %{number: 101}} = BitbucketDC.create_pr(i, "ACME/app", @pr)
    assert sent(repo <> "/pull-requests")["toRef"]["id"] == "refs/heads/main"
  end

  test "a branch push is a :push event on every forge, a tag push is not" do
    push = FakeForge.fixture("github/webhook_push")
    event = {:push, %{branch: "env/production", sha: push["after"], user: nil}}
    assert GitHub.events(%{"x-github-event" => "push"}, push) == [event]

    assert GitHub.events(%{"x-github-event" => "push"}, %{push | "ref" => "refs/tags/v1"}) == [
             :sync
           ]

    assert [{:push, %{branch: "main", user: nil}}] =
             GitLab.events(
               %{"x-gitlab-event" => "Push Hook"},
               FakeForge.fixture("gitlab/webhook_push")
             )

    assert [{:push, %{branch: "env/production"}}] =
             Gitea.events(%{"x-gitea-event" => "push"}, push)

    old = %{"type" => "branch", "name" => "topic"}
    bb = %{"push" => %{"changes" => [%{"new" => nil, "old" => old}]}}

    assert Bitbucket.events(%{"x-event-key" => "repo:push"}, bb) == [
             {:push, %{branch: "topic", sha: nil, user: nil}}
           ]

    ref = %{"type" => "BRANCH", "displayId" => "main"}
    dc = %{"changes" => [%{"ref" => ref, "refId" => "refs/heads/main"}]}

    assert [{:push, %{branch: "main"}}] =
             BitbucketDC.events(%{"x-event-key" => "repo:refs_changed"}, dc)
  end
end
