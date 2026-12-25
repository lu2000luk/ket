defmodule Ket.Forges.SetupTest do
  # What a move to an empty repository sets there (14 §7.6, #270), per forge against `Ket.Test.FakeForge`: the default
  # branch, the webhook once, branch rules without touching those that exist; and what `integrations.test` says the
  # credentials may write. The app env is node-global: not async.
  use ExUnit.Case, async: false

  alias Ket.Forges
  alias Ket.Forges.{Bitbucket, BitbucketDC, Forgejo, Gitea, GitHub, GitLab}
  alias Ket.Test.FakeForge

  @hook %{url: "https://ket.example/i/v1/hooks/whk_1", secret: "s3cret-s3cret-s3cret"}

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

  defp inst(c, kind, config \\ %{}) do
    path = if kind == "bitbucket_dc", do: "/rest/api/latest", else: ""

    %{
      id: nil,
      name: kind,
      kind: kind,
      config:
        Map.merge(
          %{"base_url" => c.fake.url <> path, "auth" => "token", "token_type" => "access_token"},
          config
        ),
      credentials: %{"token" => "tok"},
      cursor: %{}
    }
  end

  # answers `method path` and sends the decoded body here
  defp expect(c, method, path, status \\ 200) do
    me = self()

    FakeForge.route(c.fake, method, path, fn req ->
      send(me, {:sent, method, Jason.decode!(req.body)})
      {status, %{"id" => 1}}
    end)
  end

  @cases [
    {"github", GitHub, "/repos/a/b", {"PATCH", "/repos/a/b"}, "/repos/a/b/hooks"},
    {"gitlab", GitLab, "/projects/a%2Fb", {"PUT", "/projects/a%2Fb"}, "/projects/a%2Fb/hooks"},
    {"gitea", Gitea, "/repos/a/b", {"PATCH", "/repos/a/b"}, "/repos/a/b/hooks"},
    {"forgejo", Forgejo, "/repos/a/b", {"PATCH", "/repos/a/b"}, "/repos/a/b/hooks"},
    {"bitbucket", Bitbucket, "/repositories/a/b", {"PUT", "/repositories/a/b"},
     "/repositories/a/b/hooks"},
    {"bitbucket_dc", BitbucketDC, "",
     {"PUT", "/rest/api/latest/projects/a/repos/b/default-branch"},
     "/rest/api/latest/projects/a/repos/b/webhooks"}
  ]

  test "the default branch and one webhook, on every forge", c do
    for {kind, mod, _, {method, path}, hooks} <- @cases do
      i = inst(c, kind)
      expect(c, method, path)
      assert {:ok, _} = mod.set_default_branch(i, "a/b", "trunk"), kind
      assert_received {:sent, ^method, body}
      assert Jason.encode!(body) =~ "trunk"

      FakeForge.route(c.fake, "GET", hooks, {200, []})
      expect(c, "POST", hooks, 201)
      assert {:ok, :created} = mod.ensure_webhook(i, "a/b", @hook), kind
      assert_received {:sent, "POST", body}
      text = Jason.encode!(body)

      assert (text =~ @hook.url and text =~ @hook.secret and text =~ "push") or
               text =~ "refs_changed"

      # GitHub, Gitea and Forgejo keep the address in the hook's config
      listed =
        if kind in ~w(github gitea forgejo),
          do: %{"config" => %{"url" => @hook.url}},
          else: %{"url" => @hook.url}

      FakeForge.route(c.fake, "GET", hooks, {200, [listed]})
      assert {:ok, :exists} = mod.ensure_webhook(i, "a/b", @hook), kind
      refute_received {:sent, "POST", _}
    end
  end

  test "a GitHub App has a webhook already", c do
    assert {:ok, :app} =
             GitHub.ensure_webhook(inst(c, "github", %{"auth" => "app"}), "a/b", @hook)
  end

  test "a branch without rules gets them, one with rules keeps its own", c do
    classic = "/repos/a/b/branches/env%2Fproduction/protection"
    expect(c, "PUT", classic)
    assert {:ok, _} = GitHub.protect_branch(inst(c, "github"), "a/b", "env/production", true)

    assert_received {:sent, "PUT",
                     %{
                       "required_pull_request_reviews" => %{
                         "required_approving_review_count" => 1
                       },
                       "allow_force_pushes" => false
                     }}

    FakeForge.route(c.fake, "GET", classic, {200, %{}})

    assert {:ok, :exists} =
             GitHub.protect_branch(inst(c, "github"), "a/b", "env/production", true)

    refute_received {:sent, "PUT", _}

    dc = "/rest/branch-permissions/latest/projects/a/repos/b/restrictions"

    for {mod, kind, path, key, listed} <- [
          {GitLab, "gitlab", "/projects/a%2Fb/protected_branches", "push_access_level",
           %{"name" => "prod"}},
          {Gitea, "gitea", "/repos/a/b/branch_protections", "enable_push",
           %{"rule_name" => "prod"}},
          {Bitbucket, "bitbucket", "/repositories/a/b/branch-restrictions", "pattern",
           %{"pattern" => "prod"}},
          {BitbucketDC, "bitbucket_dc", dc, "matcher", %{"matcher" => %{"displayId" => "prod"}}}
        ] do
      FakeForge.route(c.fake, "GET", path, {200, []})
      expect(c, "POST", path, 201)
      assert {:ok, _} = mod.protect_branch(inst(c, kind), "a/b", "prod", true), kind
      assert_received {:sent, "POST", %{^key => _}}

      FakeForge.route(c.fake, "GET", path, {200, [listed]})
      n = length(FakeForge.calls(c.fake, "POST", path))
      assert {:ok, :exists} = mod.protect_branch(inst(c, kind), "a/b", "prod", true), kind
      assert length(FakeForge.calls(c.fake, "POST", path)) == n
    end
  end

  test "the test lists what the credentials can and cannot write, as far as the forge says", c do
    FakeForge.route(c.fake, "GET", "/user/repos", {200, []})
    assert {:ok, %{cannot: []} = quiet} = Forges.test(GitHub, inst(c, "github"))
    refute "push" in quiet.can

    FakeForge.route(c.fake, "GET", "/user", {200, [{"x-oauth-scopes", "repo, gist"}], %{}})
    assert {:ok, %{can: can, cannot: []}} = Forges.test(GitHub, inst(c, "github"))
    assert "push" in can and "open_pull_requests" in can and "post_statuses" in can

    FakeForge.route(c.fake, "GET", "/projects", {200, []})
    FakeForge.route(c.fake, "GET", "/personal_access_tokens/self", {200, %{"scopes" => ["api"]}})
    assert {:ok, %{can: can, cannot: ["push"]}} = Forges.test(GitLab, inst(c, "gitlab"))
    assert "post_statuses" in can
  end
end
