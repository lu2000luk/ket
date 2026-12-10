defmodule Ket.Forges.ClientsTest do
  # The forge clients against `Ket.Test.FakeForge` (14 §4, #265): each kind's auth header, repository and branch
  # listing with its paging style, the GitHub App JWT exchanged for an installation token that is cached and
  # replaced before expiry, Bitbucket app passwords refused with the hint, GitLab token expiry as a degraded
  # health, rate limits and conditional requests. The app env is node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Forges, Integrations}
  alias Ket.Forges.{Bitbucket, BitbucketDC, Forgejo, Gitea, GitHub, GitLab, HTTP}
  alias Ket.Integrations.Integration
  alias Ket.Test.{ConnectorsFixture, FakeForge}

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

    c = ConnectorsFixture.tenancy()
    Map.merge(c, %{fake: fake, t: %{org_id: c.org, project_id: c.project}})
  end

  defp inst(kind, config, creds),
    do: %{id: nil, name: kind, kind: kind, config: config, credentials: creds, cursor: %{}}

  defp auth_of(fake, path), do: hd(FakeForge.calls(fake, "GET", path)).headers["authorization"]

  defp rsa do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    {key, pem}
  end

  describe "GitHub App" do
    test "the JWT is RS256 with iss = client id, iat 60 s back and a 9 minute life" do
      {key, pem} = rsa()
      now = 1_800_000_000

      {:ok, jwt} =
        GitHub.app_jwt(
          inst("github", %{"client_id" => "Iv1.abc", "app_id" => "1"}, %{"private_key" => pem}),
          now
        )

      [h, c, sig] = String.split(jwt, ".")
      pub = {:RSAPublicKey, elem(key, 2), elem(key, 3)}

      assert :public_key.verify(
               h <> "." <> c,
               :sha256,
               Base.url_decode64!(sig, padding: false),
               pub
             )

      assert %{"alg" => "RS256"} = Jason.decode!(Base.url_decode64!(h, padding: false))

      assert %{"iss" => "Iv1.abc", "iat" => 1_799_999_940, "exp" => 1_800_000_540} =
               Jason.decode!(Base.url_decode64!(c, padding: false))

      assert {:error, "the App private key is not set"} =
               GitHub.app_jwt(inst("github", %{"app_id" => "1"}, %{}))
    end

    test "the installation token is minted once, cached sealed, and replaced with under 10 minutes left",
         c do
      {_key, pem} = rsa()
      fake = c.fake

      FakeForge.route(fake, "GET", "/app/installations", fn req ->
        if String.starts_with?(req.headers["authorization"], "Bearer ey"),
          do: {200, [%{"id" => 4242}]},
          else: {401, %{"message" => "Bad credentials"}}
      end)

      FakeForge.route(fake, "POST", "/app/installations/4242/access_tokens", [
        {201, %{"token" => "ghs_one", "expires_at" => iso(3600)}},
        {201, %{"token" => "ghs_two", "expires_at" => iso(3600)}}
      ])

      FakeForge.route(
        fake,
        "GET",
        "/installation/repositories",
        {200, FakeForge.fixture("github/installation_repositories")}
      )

      {:ok, i, _} =
        Integrations.create(
          c.t,
          %{
            kind: "github",
            name: "github",
            config: %{"base_url" => fake.url, "auth" => "app", "app_id" => "77"},
            credentials: %{"private_key" => pem}
          },
          "test"
        )

      assert {:ok, [%{full_name: "acme/web", private: true}, %{full_name: "acme/ios"}]} =
               Forges.repos(c.t, "github", [])

      assert {:ok, [_]} = Forges.repos(c.t, "github", q: "IOS")
      assert length(FakeForge.calls(fake, "POST", "/app/installations/4242/access_tokens")) == 1

      assert Enum.all?(
               FakeForge.calls(fake, "GET", "/installation/repositories"),
               &(&1.headers["authorization"] == "Bearer ghs_one")
             )

      # the token is sealed in the cursor, never stored in clear
      cursor = Repo.get!(Integration, i.id).cursor
      refute inspect(cursor) =~ "ghs_one"

      # at 51 minutes (9 left) the next call replaces it
      Repo.get!(Integration, i.id)
      |> Ecto.Changeset.change(cursor: Map.put(cursor, "app_token_expires_at", iso(540)))
      |> Repo.update!()

      assert {:ok, _} = Forges.repos(c.t, "github", [])
      assert length(FakeForge.calls(fake, "POST", "/app/installations/4242/access_tokens")) == 2

      assert List.last(FakeForge.calls(fake, "GET", "/installation/repositories")).headers[
               "authorization"
             ] == "Bearer ghs_two"
    end
  end

  test "GitHub token: repositories, branches over Link paging", c do
    fake = c.fake

    FakeForge.route(
      fake,
      "GET",
      "/user/repos",
      {200, [%{"full_name" => "acme/web", "private" => false}]}
    )

    [main, feature] = FakeForge.fixture("github/branches")

    FakeForge.route(
      fake,
      "GET",
      "/repos/acme/web/branches",
      {200, [{"link", "<$BASE/repos/acme/web/branches?page=2>; rel=\"next\""}], [main]}
    )

    FakeForge.route(fake, "GET", "/repos/acme/web/branches?page=2", {200, [feature]})
    i = inst("github", %{"base_url" => fake.url, "auth" => "token"}, %{"token" => "ghp_x"})

    assert {:ok, [%{full_name: "acme/web", private: false}]} = GitHub.repos(i, [])
    assert auth_of(fake, "/user/repos") == "Bearer ghp_x"

    assert {:ok, [%{name: "main", protected: true}, %{name: "feature/cart", protected: false}]} =
             GitHub.branches(i, "acme/web", [])

    assert {:error, "a personal access token is required"} =
             GitHub.validate(%{"auth" => "token"}, %{})
  end

  test "GitLab: PRIVATE-TOKEN, url-encoded project paths, token expiry as health", c do
    fake = c.fake
    FakeForge.route(fake, "GET", "/projects", {200, FakeForge.fixture("gitlab/projects")})

    FakeForge.route(
      fake,
      "GET",
      "/projects/acme%2Fmobile/repository/branches",
      {200, [%{"name" => "main", "commit" => %{"id" => "f00"}, "protected" => true}]}
    )

    soon = Date.utc_today() |> Date.add(5) |> Date.to_iso8601()

    FakeForge.route(
      fake,
      "GET",
      "/personal_access_tokens/self",
      {200, %{"scopes" => ["read_api"], "expires_at" => soon}}
    )

    i = inst("gitlab", %{"base_url" => fake.url}, %{"token" => "glpat-x"})

    assert {:ok, [%{full_name: "acme/mobile", private: true}]} = GitLab.repos(i, [])
    assert hd(FakeForge.calls(fake, "GET", "/projects")).headers["private-token"] == "glpat-x"
    assert {:ok, [%{name: "main", sha: "f00"}]} = GitLab.branches(i, "acme/mobile", [])
    assert {:degraded, "the GitLab token expires on " <> _} = GitLab.health(i, [])
    assert %{scopes: ["read_api"]} = GitLab.check(i)

    assert GitLab.expiry(nil, ~D[2026-12-01]) == :ok
    assert GitLab.expiry("2027-01-30", ~D[2026-12-01]) == :ok
    assert {:degraded, _} = GitLab.expiry("2026-12-15", ~D[2026-12-01])

    assert {:error, "the GitLab token expired on 2026-11-30"} =
             GitLab.expiry("2026-11-30", ~D[2026-12-01])
  end

  test "Bitbucket Cloud: bearer access tokens, Basic API tokens, app passwords refused with the hint",
       c do
    fake = c.fake

    FakeForge.route(
      fake,
      "GET",
      "/2.0/repositories",
      {200, FakeForge.fixture("bitbucket/repositories")}
    )

    base = fake.url <> "/2.0"

    assert {:ok, [%{full_name: "acme/api", default_branch: "main"}]} =
             Bitbucket.repos(
               inst("bitbucket", %{"base_url" => base}, %{"token" => "ATCTT-x"}),
               []
             )

    assert auth_of(fake, "/2.0/repositories") == "Bearer ATCTT-x"

    api =
      inst("bitbucket", %{"base_url" => base, "token_type" => "api_token", "email" => "a@b.c"}, %{
        "token" => "ATATT-y"
      })

    assert {:ok, [{"authorization", "Basic " <> b}]} = Bitbucket.auth(api)
    assert Base.decode64!(b) == "a@b.c:ATATT-y"

    hint = Bitbucket.app_password_hint()

    for attrs <- [
          %{config: %{"token_type" => "app_password"}, credentials: %{"token" => "secret"}},
          %{config: %{}, credentials: %{"token" => "ATBB1234"}}
        ] do
      assert {:error, %Ket.Error{message: ^hint}} =
               Integrations.create(
                 c.t,
                 Map.merge(%{kind: "bitbucket", name: "bb"}, attrs),
                 "test"
               )
    end
  end

  test "Bitbucket Data Center: isLastPage / nextPageStart paging and PROJECT/slug names", c do
    fake = c.fake

    FakeForge.route(
      fake,
      "GET",
      "/rest/api/1.0/repos",
      {200, FakeForge.fixture("bitbucket_dc/repos_page1")}
    )

    FakeForge.route(
      fake,
      "GET",
      "/rest/api/1.0/repos?limit=100&start=1",
      {200, FakeForge.fixture("bitbucket_dc/repos_page2")}
    )

    i = inst("bitbucket_dc", %{"base_url" => fake.url <> "/rest/api/1.0"}, %{"token" => "BBDC-x"})

    assert {:ok,
            [%{full_name: "PLAT/core", private: true}, %{full_name: "PLAT/tools", private: false}]} =
             BitbucketDC.repos(i, [])

    assert auth_of(fake, "/rest/api/1.0/repos") == "Bearer BBDC-x"
  end

  test "Gitea and Forgejo: token auth, version check, a server without the Actions artifacts API",
       c do
    fake = c.fake
    FakeForge.route(fake, "GET", "/api/v1/user/repos", {200, FakeForge.fixture("gitea/repos")})
    FakeForge.route(fake, "GET", "/api/v1/version", {200, %{"version" => "13.0.2"}})

    for mod <- [Gitea, Forgejo] do
      i =
        inst(mod.meta().title |> String.downcase(), %{"base_url" => fake.url <> "/api/v1"}, %{
          "token" => "t0k"
        })

      assert {:ok, [%{full_name: "acme/game"}]} = mod.repos(i, [])
      assert %{version: "13.0.2"} = mod.check(i)

      assert {:error, "this server has no Actions artifacts API" <> _} =
               mod.ci_artifacts(i, "acme/game", [])
    end

    assert auth_of(fake, "/api/v1/user/repos") == "token t0k"
  end

  describe "rate limits" do
    test "retry_wait: retry-after, reset headers, secondary limits, 5xx backoff, final answers" do
      now = 1_000

      r = fn status, headers, body -> {:ok, %{status: status, headers: headers, body: body}} end

      assert HTTP.retry_wait(r.(429, [{"retry-after", "7"}], ""), 0, 3, now) == 7000

      assert HTTP.retry_wait(
               r.(403, [{"x-ratelimit-remaining", "0"}, {"x-ratelimit-reset", "1030"}], ""),
               0,
               3,
               now
             ) == 30_000

      assert HTTP.retry_wait(r.(429, [{"ratelimit-reset", "12"}], ""), 0, 3, now) == 12_000
      secondary = ~s({"message":"You have exceeded a secondary rate limit."})
      assert HTTP.retry_wait(r.(403, [], secondary), 1, 3, now) == 120_000

      assert HTTP.retry_wait(r.(403, [], ~s({"message":"Resource not accessible"})), 0, 3, now) ==
               nil

      assert HTTP.retry_wait(r.(502, [], ""), 1, 3, now) == 2000
      assert HTTP.retry_wait({:error, :timeout}, 0, 3, now) == 1000
      assert HTTP.retry_wait(r.(429, [{"retry-after", "7"}], ""), 2, 3, now) == nil
      assert HTTP.retry_wait(r.(404, [], ""), 0, 3, now) == nil
    end

    test "a 429 with retry-after 0 is retried; a longer wait than max_wait_ms fails as rate_limited",
         c do
      fake = c.fake

      FakeForge.route(fake, "GET", "/user/repos", [
        {429, [{"retry-after", "0"}], %{"message" => "slow down"}},
        {200, [%{"full_name" => "acme/web"}]}
      ])

      i = inst("github", %{"base_url" => fake.url, "auth" => "token"}, %{"token" => "t"})
      assert {:ok, [%{full_name: "acme/web"}]} = GitHub.repos(i, [])
      assert length(FakeForge.calls(fake, "GET", "/user/repos")) == 2

      FakeForge.route(
        fake,
        "GET",
        "/user/repos",
        {403, [{"x-ratelimit-remaining", "0"}, {"retry-after", "120"}],
         %{"message" => "API rate limit exceeded"}}
      )

      assert {:error, "rate_limited: the forge asks to wait 120 s"} = GitHub.repos(i, [])
    end
  end

  test "conditional requests, https only, auth never sent to another host", c do
    fake = c.fake
    list = FakeForge.fixture("github/releases")

    FakeForge.route(fake, "GET", "/repos/acme/web/releases", [
      {200, [{"etag", "W/\"r1\""}], list},
      {304, ""}
    ])

    i = inst("github", %{"base_url" => fake.url, "auth" => "token"}, %{"token" => "t"})

    assert {:ok, [_, %{tag: "v1.4.3", assets: [%{name: "app.js.map"} | _]}, _], "W/\"r1\""} =
             GitHub.releases(i, "acme/web", [])

    assert {:ok, :not_modified} = GitHub.releases(i, "acme/web", etag: "W/\"r1\"")

    assert List.last(FakeForge.calls(fake, "GET", "/repos/acme/web/releases")).headers[
             "if-none-match"
           ] == "W/\"r1\""

    assert {:error, "the forge linked to another host"} =
             HTTP.request("GET", fake.url, "https://evil.example.com/x")

    Application.put_env(:ket, Ket.Forges, allow_http: false)
    assert {:error, "forge URLs must use https"} = HTTP.request("GET", fake.url, "/user/repos")
  end

  defp iso(seconds), do: DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.to_iso8601()
end
