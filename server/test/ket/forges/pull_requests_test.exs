defmodule Ket.Forges.PullRequestsTest do
  # The pull and merge request calls of the forge clients (14 §7.5, #269) against recorded answers: the same shape
  # from every forge, which review is of the head, accounts, merging only the head that was read, statuses, the check
  # run, and what the webhooks say. The app env is node-global: not async.
  use ExUnit.Case, async: false

  alias Ket.Forges.{Bitbucket, BitbucketDC, Forgejo, Gitea, GitHub, GitLab, Identities}
  alias Ket.Test.FakeForge

  @head "3b18e512dba79e4c8300dd08aeb37f8e728b8dad"
  @base "ae1d9fb46aa2b07ee9836d49862ec4e2c46fbbba"
  @status %{
    context: "ket/build",
    state: :failure,
    description: String.duplicate("x", 300),
    url: "https://ket.example.com/x"
  }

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

  defp inst(c, kind, config \\ %{}, creds \\ %{"token" => "t"}),
    do: %{
      id: nil,
      name: kind,
      kind: kind,
      config: Map.merge(%{"base_url" => c.fake.url, "auth" => "token"}, config),
      credentials: creds,
      cursor: %{}
    }

  defp get(c, path, body) when is_binary(body), do: get(c, path, FakeForge.fixture(body))
  defp get(c, path, body), do: FakeForge.route(c.fake, "GET", path, {200, body})

  defp capture(c, method, path, body \\ %{}) do
    me = self()

    FakeForge.route(c.fake, method, path, fn req ->
      send(me, {method, path, req.query, req.body})
      {200, body}
    end)
  end

  defp sent(method, path) do
    assert_received {^method, ^path, _, body}
    Jason.decode!(body)
  end

  # the path a client asks for, without `suffix`
  defp root(c, call, suffix) do
    call.([])

    c.fake
    |> FakeForge.log()
    |> List.last()
    |> Map.get(:path)
    |> String.replace_suffix(suffix, "")
  end

  defp verdicts(reviews),
    do: Enum.sort(for r <- reviews, do: {r.user.login, r.state, r.sha == @head})

  test "GitHub", c do
    i = inst(c, "github")
    path = "/repos/acme/app/pulls/7"
    open = FakeForge.fixture("github/pull_open")
    get(c, "/repos/acme/app/pulls", [open])
    get(c, path, open)

    assert {:ok, [p]} = GitHub.pulls(i, "acme/app", [])
    assert FakeForge.log(c.fake) |> hd() |> Map.get(:query) =~ "state=open"

    assert %{number: 7, state: :open, fork: false, target: "env/production", sha: @head} = p
    assert %{author: %{id: "1", login: "ada"}, merge_sha: nil} = p

    # a deleted fork has no repository
    get(c, path, put_in(open, ["head", "repo"], nil))
    assert {:ok, %{fork: true}} = GitHub.pull(i, "acme/app", 7, [])

    get(
      c,
      path,
      Map.merge(open, %{"state" => "closed", "merged" => true, "merged_by" => open["user"]})
    )

    assert {:ok, %{state: :merged, merge_sha: "ce013625" <> _, merged_by: %{login: "ada"}}} =
             GitHub.pull(i, "acme/app", 7, [])

    # the newest verdict of each: a comment is none, a dismissed one is gone
    get(c, path <> "/reviews", "github/pull_reviews")
    assert {:ok, reviews} = GitHub.reviews(i, "acme/app", p)
    assert verdicts(reviews) == [{"grace", :approved, true}, {"linus", :approved, false}]

    for {target, path} <- [{"env/production", "env%2Fproduction"}, {"release#1", "release%231"}] do
      get(c, "/repos/acme/app/compare/#{path}...#{@head}", %{
        "merge_base_commit" => %{"sha" => @base}
      })

      assert GitHub.merge_base(i, "acme/app", %{p | target: target}) == {:ok, @base}
    end

    # a commit names the accounts behind it, whatever its emails say
    get(c, "/repos/acme/app/compare/#{@base}...#{@head}", %{
      "commits" => [
        %{
          "sha" => @head,
          "commit" => %{"author" => %{"email" => "2+grace@users.noreply.github.com"}},
          "author" => %{"id" => 2, "login" => "grace"},
          "committer" => nil
        }
      ]
    })

    assert {:ok, [%{author: %{id: "2", login: "grace"}, committer: nil}], false} =
             GitHub.compare(i, "acme/app", @base, @head)

    # a login is a name, never a path
    assert {:error, _} = GitHub.user(i, %{login: "../repos/acme/app"})
    assert List.last(FakeForge.log(c.fake)).path == "/users/..%2Frepos%2Facme%2Fapp"

    get(c, "/users/grace", "github/user")
    assert {:ok, %{id: "2", email: "grace@example.com"}} = GitHub.user(i, %{login: "grace"})

    capture(c, "POST", path <> "/reviews")
    assert {:ok, _} = GitHub.approve(i, "acme/app", p)
    assert %{"event" => "APPROVE", "commit_id" => @head} = sent("POST", path <> "/reviews")

    # without a method: the first one the repository allows
    get(c, "/repos/acme/app", %{"allow_merge_commit" => false, "allow_squash_merge" => true})
    capture(c, "PUT", path <> "/merge", %{"sha" => @base, "merged" => true})
    assert GitHub.merge(i, "acme/app", p, nil) == {:ok, @base}
    assert sent("PUT", path <> "/merge") == %{"sha" => @head, "merge_method" => "squash"}

    capture(c, "PATCH", path)
    assert {:ok, _} = GitHub.close_pull(i, "acme/app", p)
    assert sent("PATCH", path) == %{"state" => "closed"}

    capture(c, "POST", "/repos/acme/app/statuses/#{@head}")
    assert {:ok, _} = GitHub.post_status(i, "acme/app", @head, @status)
    s = sent("POST", "/repos/acme/app/statuses/#{@head}")
    assert %{"context" => "ket/build", "state" => "failure"} = s
    assert String.length(s["description"]) == 140
    assert GitHub.check_run(i, "acme/app", %{}) == :unsupported
  end

  test "a check run needs a GitHub App and takes at most 50 annotations", c do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    i = inst(c, "github", %{"auth" => "app", "app_id" => "77"}, %{"private_key" => pem})
    get(c, "/app/installations", [%{"id" => 1}])

    FakeForge.route(
      c.fake,
      "POST",
      "/app/installations/1/access_tokens",
      {201, %{"token" => "ghs_x", "expires_at" => "2099-01-01T00:00:00Z"}}
    )

    capture(c, "POST", "/repos/acme/app/check-runs")
    note = %{path: "scripts/hello/index.ts", line: 3, level: "failure", message: "no"}

    run = %{
      name: "Ket",
      sha: @head,
      conclusion: "failure",
      url: "https://ket.example.com/x",
      title: "t",
      summary: "s",
      annotations: List.duplicate(note, 60)
    }

    assert {:ok, _} = GitHub.check_run(i, "acme/app", run)

    assert %{"head_sha" => @head, "conclusion" => "failure", "status" => "completed"} =
             body = sent("POST", "/repos/acme/app/check-runs")

    assert length(body["output"]["annotations"]) == 50
  end

  test "GitLab: an approval is of the head when it came after it", c do
    i = inst(c, "gitlab")
    repo = "acme/tools/app"
    base = root(c, &GitLab.pull(i, repo, 404, &1), "/merge_requests/404")
    mr = base <> "/merge_requests/3"
    open = FakeForge.fixture("gitlab/merge_request_open")
    get(c, mr, open)
    get(c, base <> "/merge_requests", [Map.delete(open, "diff_refs")])

    assert {:ok, [%{number: 3, state: :open, fork: false, merge_base: nil} = p]} =
             GitLab.pulls(i, repo, [])

    # lists come without the base
    assert GitLab.merge_base(i, repo, p) == {:ok, @base}

    get(c, mr <> "/approvals", "gitlab/approvals")
    get(c, mr <> "/versions", "gitlab/versions")
    get(c, mr <> "/reviewers", "gitlab/reviewers")
    assert {:ok, reviews} = GitLab.reviews(i, repo, p)

    assert verdicts(reviews) == [
             {"edsger", :changes_requested, false},
             {"grace", :approved, true},
             {"linus", :approved, false}
           ]

    # another head, approved there, then a force-push back: that approval is not this head's
    [head, older] = FakeForge.fixture("gitlab/versions")
    back = %{head | "id" => 112, "created_at" => "2026-11-20T11:00:00.000Z"}
    between = %{older | "id" => 111, "created_at" => "2026-11-20T09:45:00.000Z"}
    get(c, mr <> "/versions", [back, between, head])
    assert {:ok, reviews} = GitLab.reviews(i, repo, p)
    assert {"grace", :approved, false} in verdicts(reviews)

    # the private address holds the account's id
    get(c, base <> "/repository/compare", %{
      "commits" => [
        %{
          "id" => @head,
          "author_email" => "2-grace@users.noreply.gitlab.com",
          "committer_email" => "linus@example.com"
        }
      ]
    })

    assert {:ok, [%{author: %{id: "2"}, committer: nil, committer_email: "linus@example.com"}], _} =
             GitLab.compare(i, repo, @base, @head)

    users = String.replace_suffix(base, "/projects/acme%2Ftools%2Fapp", "/users")
    get(c, users, [%{"id" => 2, "username" => "grace"}])
    get(c, users <> "/2", "gitlab/user")
    assert {:ok, %{email: "grace@example.com"}} = GitLab.user(i, %{id: nil, login: "grace"})

    merged = Map.merge(open, %{"state" => "merged", "merge_commit_sha" => @base})
    capture(c, "PUT", mr <> "/merge", merged)
    assert GitLab.merge(i, repo, p, "squash") == {:ok, @base}
    assert sent("PUT", mr <> "/merge") == %{"sha" => @head, "squash" => true}
    assert {:error, "GitLab merges the way" <> _} = GitLab.merge(i, repo, p, "rebase")

    FakeForge.route(
      c.fake,
      "POST",
      "#{base}/statuses/#{@head}",
      {400, %{"message" => "Cannot transition status via :run from :running"}}
    )

    assert {:ok, _} = GitLab.post_status(i, repo, @head, @status)
  end

  test "Gitea and Forgejo", c do
    for {mod, kind} <- [{Gitea, "gitea"}, {Forgejo, "forgejo"}] do
      i = inst(c, kind)
      base = root(c, &mod.pull(i, "acme/app", 404, &1), "/repos/acme/app/pulls/404")
      path = base <> "/repos/acme/app/pulls/5"
      get(c, path, "gitea/pull_open")

      assert {:ok, %{number: 5, fork: false, sha: @head} = p} = mod.pull(i, "acme/app", 5, [])
      assert mod.merge_base(i, "acme/app", p) == {:ok, @base}

      get(c, path <> "/reviews", "gitea/pull_reviews")
      assert {:ok, reviews} = mod.reviews(i, "acme/app", p)

      assert verdicts(reviews) == [
               {"edsger", :changes_requested, true},
               {"grace", :approved, true},
               {"linus", :approved, false}
             ]

      get(c, base <> "/repos/acme/app", %{"default_merge_style" => "squash"})
      capture(c, "POST", path <> "/merge")
      assert mod.merge(i, "acme/app", p, nil) == {:ok, nil}
      assert sent("POST", path <> "/merge") == %{"Do" => "squash", "head_commit_id" => @head}
    end
  end

  test "Bitbucket Cloud: full shas, and approvals dated by the activity", c do
    i = inst(c, "bitbucket")
    base = root(c, &Bitbucket.pull(i, "acme/app", 404, &1), "/pullrequests/404")
    pr = base <> "/pullrequests/8"
    get(c, pr, "bitbucket/pullrequest_open")
    get(c, "#{base}/commit/#{String.slice(@head, 0, 12)}", %{"hash" => @head})

    assert {:ok, %{sha: @head, fork: false} = p} = Bitbucket.pull(i, "acme/app", 8, [])
    before = length(FakeForge.log(c.fake))
    assert {:ok, %{sha: @head}} = Bitbucket.pull(i, "acme/app", 8, known: [@head])
    assert length(FakeForge.log(c.fake)) == before + 1

    get(c, pr <> "/activity", "bitbucket/pullrequest_activity")
    assert {:ok, reviews} = Bitbucket.reviews(i, "acme/app", p)

    assert verdicts(reviews) == [
             {"edsger", :changes_requested, true},
             {"grace", :approved, true},
             {"linus", :approved, false}
           ]

    capture(c, "POST", pr <> "/merge", %{
      "state" => "MERGED",
      "merge_commit" => %{"hash" => "abc"}
    })

    assert Bitbucket.merge(i, "acme/app", p, "squash") == {:ok, "abc"}
    assert sent("POST", pr <> "/merge") == %{"merge_strategy" => "squash"}
  end

  test "Bitbucket Data Center: the version guards a merge", c do
    i = inst(c, "bitbucket_dc")
    pr = root(c, &BitbucketDC.pull(i, "ACME/app", 404, &1), "/404") <> "/101"
    get(c, pr, "bitbucket_dc/pull_request_open")

    assert {:ok, %{version: 4, sha: @head, author: %{email: "ada@example.com"}} = p} =
             BitbucketDC.pull(i, "ACME/app", 101, [])

    assert {:ok, reviews} = BitbucketDC.reviews(i, "ACME/app", p)

    assert verdicts(reviews) == [
             {"edsger", :changes_requested, true},
             {"grace", :approved, true},
             {"linus", :approved, false}
           ]

    capture(c, "POST", pr <> "/merge", %{"properties" => %{"mergeCommit" => %{"id" => @base}}})
    assert BitbucketDC.merge(i, "ACME/app", p, nil) == {:ok, @base}
    merge = pr <> "/merge"
    assert_received {"POST", ^merge, "version=4", _}
  end

  test "webhooks name the pull request, the pusher and the check to run again" do
    gh = &GitHub.events(%{"x-github-event" => &1}, &2)

    assert gh.("pull_request_review", FakeForge.fixture("github/webhook_pull_request_review")) ==
             [{:pull_request, 7}]

    assert gh.("check_run", FakeForge.fixture("github/webhook_check_run")) == [{:recheck, @head}]
    assert gh.("check_run", %{"action" => "completed", "check_run" => %{}}) == []

    push =
      Map.put(FakeForge.fixture("github/webhook_push"), "sender", %{"id" => 1, "login" => "ada"})

    assert [{:push, %{branch: "env/production", sha: @head, user: %{id: "1", login: "ada"}}}] =
             gh.("push", push)

    mr = %{"object_attributes" => %{"iid" => 3}}
    assert GitLab.events(%{"x-gitlab-event" => "Merge Request Hook"}, mr) == [{:pull_request, 3}]

    pull = %{"pull_request" => %{"number" => 5}}

    for type <- ["pull_request", "pull_request_review_approved", "pull_request_sync"],
        do: assert(Gitea.events(%{"x-gitea-event" => type}, pull) == [{:pull_request, 5}])

    assert Bitbucket.events(%{"x-event-key" => "pullrequest:approved"}, %{
             "pullrequest" => %{"id" => 8}
           }) == [{:pull_request, 8}]

    assert BitbucketDC.events(%{"x-event-key" => "pr:reviewer:approved"}, %{
             "pullRequest" => %{"id" => 101}
           }) == [{:pull_request, 101}]
  end

  test "accounts are kept per host" do
    host = &Identities.host(%{kind: &1, config: %{"base_url" => &2}})
    assert host.("github", nil) == "github.com"
    assert host.("github", "https://api.github.com") == "github.com"
    assert host.("github", "https://GHE.example.com/api/v3") == "ghe.example.com"
    assert host.("gitlab", "") == "gitlab.com"
    assert host.("forgejo", "https://codeberg.org") == "codeberg.org"
  end
end
