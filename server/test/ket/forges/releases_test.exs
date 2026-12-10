defmodule Ket.Forges.ReleasesTest do
  # The release source (14 §5, #266) against `Ket.Test.FakeForge`: GitHub releases imported oldest first through a
  # version template (drafts skipped, idempotent, ETag 304), release commits from a paged compare with the files
  # each touched, a webhook release and a deployment marker, Bitbucket tags as releases, GitLab per-platform
  # templates with a truncated compare, polling convergence, suspect commit ranking and the Ops. Oban and the app
  # env are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.Crashes.{Release, ReleaseDeploy}
  alias Ket.{Forges, Integrations, Ops}
  alias Ket.Forges.{GitHub, ReleaseCommit, Releases, Source, Suspects}
  alias Ket.Integrations.Run
  alias Ket.Test.{ConnectorsFixture, FakeForge}

  @aaa String.duplicate("a", 40)
  @bbb String.duplicate("b", 40)
  @ccc String.duplicate("c", 40)

  setup do
    fake = FakeForge.start()

    Application.put_env(:ket, Ket.Forges,
      allow_http: true,
      allow_hosts: ["127.0.0.1"],
      max_wait_ms: 0
    )

    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
    )

    on_exit(fn ->
      FakeForge.stop(fake)
      Application.delete_env(:ket, Ket.Forges)
    end)

    c = ConnectorsFixture.tenancy()
    Map.merge(c, %{fake: fake, t: %{org_id: c.org, project_id: c.project}})
  end

  defp all_enqueued(opts), do: Oban.Testing.all_enqueued([repo: Repo.impl()] ++ opts)

  defp enqueued?(worker, args),
    do:
      Enum.any?(all_enqueued(worker: worker), fn j ->
        Enum.all?(args, fn {k, v} -> j.args[k] == v end)
      end)

  defp install(c, kind, config \\ %{}) do
    {:ok, i, _} =
      Integrations.create(
        c.t,
        %{
          kind: kind,
          name: kind,
          config: Map.merge(%{"base_url" => c.fake.url}, config),
          credentials: %{"token" => "t"}
        },
        "test"
      )

    i
  end

  defp github_routes(fake) do
    FakeForge.route(fake, "GET", "/repos/acme/web/releases", [
      {200, [{"etag", "W/\"r1\""}], FakeForge.fixture("github/releases")},
      {304, ""},
      {200, [{"etag", "W/\"r2\""}], FakeForge.fixture("github/releases")}
    ])

    # v1.4.3 targets the branch main: its tag's commit is asked for
    FakeForge.route(fake, "GET", "/repos/acme/web/commits/v1.4.3", {200, %{"sha" => @ccc}})
    compare = "/repos/acme/web/compare/#{@aaa}...#{@ccc}"
    next = "<$BASE#{compare}?page=2>; rel=\"next\""

    FakeForge.route(
      fake,
      "GET",
      compare,
      {200, [{"link", next}], FakeForge.fixture("github/compare_page1")}
    )

    FakeForge.route(
      fake,
      "GET",
      compare <> "?page=2",
      {200, FakeForge.fixture("github/compare_page2")}
    )

    FakeForge.route(
      fake,
      "GET",
      "/repos/acme/web/commits/#{@bbb}",
      {200, %{"sha" => @bbb, "files" => [%{"filename" => "src/cart.ts"}]}}
    )

    FakeForge.route(
      fake,
      "GET",
      "/repos/acme/web/commits/#{@ccc}",
      {200,
       %{
         "sha" => @ccc,
         "files" => [%{"filename" => "src/checkout.ts"}, %{"filename" => "src/cart.ts"}]
       }}
    )
  end

  defp release(c, version), do: Repo.get_by(Release, project_id: c.project, version: version)

  test "GitHub releases import oldest first through the template; commits, ETag and idempotency",
       c do
    install(c, "github", %{"auth" => "token"})
    github_routes(c.fake)

    {:ok, s, _} =
      Forges.put_source(
        c.t,
        :release,
        %{
          integration: "github",
          repository: "acme/web",
          config: %{"version_template" => "web@{tag_without_v}"}
        },
        "test"
      )

    assert enqueued?(Ket.Forges.Jobs.Sync, %{"source_id" => s.id})
    assert :ok = Forges.sync(s.id, "test")

    s = Repo.get!(Source, s.id)
    assert %{status: :ok, last_error: nil} = s
    assert %{"seen" => 3, "created" => 2, "skipped" => 1} = s.stats
    assert DateTime.diff(s.next_sync_at, s.last_sync_at) == 300

    assert %Run{kind: :sync, status: :ok, params: %{"type" => "release"}} =
             Repo.one(from r in Run, limit: 1)

    old = release(c, "web@1.4.2")
    new = release(c, "web@1.4.3")
    assert %{source: "forge", commit_sha: @aaa, prerelease: false} = old

    assert %{
             commit_sha: @ccc,
             notes: "Fixes the checkout total.",
             external_url: "https://github.com/acme/web/releases/tag/v1.4.3"
           } = new

    assert new.released_at == ~U[2026-11-20 09:55:00.000000Z]
    refute release(c, "web@1.5.0-rc.1")

    # the first forge release has no base to compare with; the second one's commits come over two pages
    assert Releases.commits(old.id) == []

    assert [
             %ReleaseCommit{sha: @ccc, position: 0} = top,
             %ReleaseCommit{sha: @bbb, message: "Refactor cart"}
           ] = Releases.commits(new.id)

    assert top.files == ["src/checkout.ts", "src/cart.ts"]
    assert top.author_email == "grace@example.com"

    # 304: nothing listed, nothing changed
    assert :ok = Forges.sync(s.id, "poll")

    assert %{stats: %{"not_modified" => true}, cursor: %{"etag" => "W/\"r1\""}} =
             Repo.get!(Source, s.id)

    # a full answer again: every release unchanged, no second set of commits
    assert :ok = Forges.sync(s.id, "poll")
    assert %{"unchanged" => 2, "skipped" => 1} = Repo.get!(Source, s.id).stats
    assert Repo.aggregate(from(x in ReleaseCommit, where: x.release_id == ^new.id), :count) == 2

    # releases.commits pages newest first
    assert {:ok, %{commits: [%{sha: @ccc}], next: "0", truncated: false}} =
             Ops.run("releases.commits", c.admin, %{
               project_id: c.project,
               version: "web@1.4.3",
               limit: 1
             })

    assert {:ok, %{commits: [%{sha: @bbb, files: ["src/cart.ts"]}], next: nil}} =
             Ops.run("releases.commits", c.admin, %{
               project_id: c.project,
               version: "web@1.4.3",
               after: "0"
             })

    assert {:ok, %{releases: [%{source: "forge"} | _]}} =
             Ops.run("releases.list", c.admin, %{project_id: c.project})
  end

  test "a release webhook imports at once; a deployment becomes one deploy marker", c do
    i = install(c, "github", %{"auth" => "token"})
    github_routes(c.fake)

    {:ok, s, _} =
      Forges.put_source(
        c.t,
        :release,
        %{
          integration: i.id,
          repository: "acme/web",
          config: %{
            "version_template" => "web@{tag_without_v}",
            "environment_map" => %{"production" => "prod"}
          }
        },
        "test"
      )

    :ok = Forges.sync(s.id, "test")
    {:ok, inst, mod} = Forges.install(c.t, i.id)

    rel = Jason.encode!(FakeForge.fixture("github/webhook_release"))

    assert {:ok, %{sources: 1, applied: 1}} =
             Forges.receive(mod, inst, %{headers: %{"x-github-event" => "release"}, body: rel})

    assert %{commit_sha: "dddddddddddddddddddddddddddddddddddddddd"} = release(c, "web@1.4.4")
    # redelivered: nothing new
    assert {:ok, %{applied: 0}} =
             Forges.receive(mod, inst, %{headers: %{"x-github-event" => "release"}, body: rel})

    dep = Jason.encode!(FakeForge.fixture("github/webhook_deployment_status"))
    headers = %{"x-github-event" => "deployment_status"}
    assert {:ok, %{applied: 1}} = Forges.receive(mod, inst, %{headers: headers, body: dep})
    assert {:ok, %{applied: 0}} = Forges.receive(mod, inst, %{headers: headers, body: dep})

    assert [%ReleaseDeploy{env_id: env, url: "https://app.example.com"}] =
             Repo.all(from d in ReleaseDeploy, where: d.release_id == ^release(c, "web@1.4.3").id)

    assert env == c.env

    # a deleted release keeps the Ket release, without its link
    del =
      Jason.encode!(%{
        "action" => "deleted",
        "release" => %{"tag_name" => "v1.4.4"},
        "repository" => %{"full_name" => "acme/web"}
      })

    assert {:ok, %{applied: 1}} =
             Forges.receive(mod, inst, %{headers: %{"x-github-event" => "release"}, body: del})

    assert %{external_url: nil} = release(c, "web@1.4.4")
  end

  test "Bitbucket tags are the releases; the compare is include/exclude", c do
    install(c, "bitbucket", %{"base_url" => c.fake.url <> "/2.0"})
    fake = c.fake

    FakeForge.route(
      fake,
      "GET",
      "/2.0/repositories/acme/api/refs/tags",
      {200, FakeForge.fixture("bitbucket/tags_page1")}
    )

    FakeForge.route(
      fake,
      "GET",
      "/2.0/repositories/acme/api/refs/tags?page=2",
      {200, FakeForge.fixture("bitbucket/tags_page2")}
    )

    FakeForge.route(fake, "GET", "/2.0/repositories/acme/api/commits", fn req ->
      q = URI.decode_query(req.query)

      assert q["include"] == String.duplicate("2", 40) and
               q["exclude"] == String.duplicate("3", 40)

      {200,
       %{
         "values" => [
           %{
             "hash" => String.duplicate("2", 40),
             "message" => "Release 3.0.1",
             "date" => "2026-11-22T09:00:00+00:00",
             "author" => %{"raw" => "Ada Lovelace <ada@example.com>"},
             "parents" => [%{"hash" => String.duplicate("3", 40)}]
           }
         ]
       }}
    end)

    FakeForge.route(
      fake,
      "GET",
      "/2.0/repositories/acme/api/diffstat/" <> String.duplicate("2", 40),
      {200, %{"values" => [%{"new" => %{"path" => "api/app.py"}}]}}
    )

    assert {:error, %Ket.Error{details: %{key: "from"}}} =
             Forges.put_source(
               c.t,
               :release,
               %{
                 integration: "bitbucket",
                 repository: "acme/api",
                 config: %{"from" => "releases"}
               },
               "test"
             )

    {:ok, s, _} =
      Forges.put_source(
        c.t,
        :release,
        %{integration: "bitbucket", repository: "acme/api"},
        "test"
      )

    assert :ok = Forges.sync(s.id, "test")
    assert %{"created" => 2} = Repo.get!(Source, s.id).stats

    assert %{released_at: ~U[2026-11-12 09:00:00.000000Z]} = release(c, "v3.0.0")
    r = release(c, "v3.0.1")

    assert [
             %{
               author_name: "Ada Lovelace",
               author_email: "ada@example.com",
               files: ["api/app.py"]
             }
           ] = Releases.commits(r.id)
  end

  test "GitLab: one template per platform, a compare that timed out marks the commits truncated",
       c do
    install(c, "gitlab")
    fake = c.fake

    FakeForge.route(
      fake,
      "GET",
      "/projects/acme%2Fmobile/releases",
      {200, FakeForge.fixture("gitlab/releases")}
    )

    FakeForge.route(
      fake,
      "GET",
      "/projects/acme%2Fmobile/repository/compare",
      {200, FakeForge.fixture("gitlab/compare")}
    )

    FakeForge.route(
      fake,
      "GET",
      "/projects/acme%2Fmobile/repository/commits/#{String.duplicate("1", 40)}/diff",
      {200, [%{"new_path" => "ios/App.swift"}]}
    )

    templates = [
      %{"match" => "ios-*", "template" => "ios@{version}"},
      %{"match" => "android-*", "template" => "android@{version}"}
    ]

    {:ok, s, _} =
      Forges.put_source(
        c.t,
        :release,
        %{integration: "gitlab", repository: "acme/mobile", config: %{"templates" => templates}},
        "test"
      )

    assert :ok = Forges.sync(s.id, "test")
    assert %{commit_sha: "ffffffffffffffffffffffffffffffffffffffff"} = release(c, "android@5.0.0")
    ios = release(c, "ios@2.1.0")
    assert %{commits_truncated: true} = ios
    assert [%{files: ["ios/App.swift"]}] = Releases.commits(ios.id)
  end

  test "versions, filters and config checks" do
    cfg =
      Releases.config(
        %{"tag_filter" => "v*", "version_template" => "app@{tag_without_v}"},
        GitHub
      )

    assert Releases.version(cfg, "v2.0.0") == "app@2.0.0"
    assert Releases.version(cfg, "nightly") == nil
    assert Releases.version(Releases.config(%{}, GitHub), "v1") == "v1"

    multi =
      Releases.config(
        %{"templates" => [%{"match" => "web-v*", "template" => "web@{version}"}]},
        GitHub
      )

    assert Releases.version(multi, "web-v3.1.0") == "web@3.1.0"
    assert Releases.version(multi, "cli-1.0") == "cli-1.0"

    assert {:error, %Ket.Error{details: %{key: "version_template"}}} =
             Releases.validate(GitHub, %{"version_template" => "no placeholder"})

    assert {:error, %Ket.Error{message: "unknown config keys: nope"}} =
             Releases.validate(GitHub, %{"nope" => 1})
  end

  test "the poll syncs due sources; a failing forge records the error and the run", c do
    install(c, "github", %{"auth" => "token"})
    # created paused (no sync queued), then enabled and due
    {:ok, s, _} =
      Forges.put_source(
        c.t,
        :release,
        %{integration: "github", repository: "acme/web", enabled: false},
        "test"
      )

    assert all_enqueued(worker: Ket.Forges.Jobs.Sync) == []
    assert Forges.poll_due() == 0

    s
    |> Ecto.Changeset.change(enabled: true, next_sync_at: DateTime.add(DateTime.utc_now(), -5))
    |> Repo.update!()

    assert Forges.poll_due() == 1

    assert enqueued?(Ket.Forges.Jobs.Sync, %{"source_id" => s.id, "trigger" => "poll"})

    FakeForge.route(
      c.fake,
      "GET",
      "/repos/acme/web/releases",
      {401, %{"message" => "Bad credentials"}}
    )

    assert {:error, "HTTP 401: Bad credentials"} = Forges.sync(s.id, "poll")
    assert %{status: :error, last_error: "HTTP 401: Bad credentials"} = Repo.get!(Source, s.id)
    assert Repo.exists?(from r in Run, where: r.status == :error)
  end

  test "suspect commits: frames normalized and mapped, top 3 by matched frames, newest first on ties" do
    commits = [
      %{
        sha: "c3",
        position: 0,
        files: ["src/a.ts"],
        message: "m3",
        author_name: "A",
        author_email: nil,
        authored_at: nil,
        url: nil
      },
      %{
        sha: "c2",
        position: 1,
        files: ["src/a.ts", "src/b.ts"],
        message: "m2",
        author_name: "B",
        author_email: nil,
        authored_at: nil,
        url: nil
      },
      %{
        sha: "c1",
        position: 2,
        files: ["src/a.ts"],
        message: "m1",
        author_name: "C",
        author_email: nil,
        authored_at: nil,
        url: nil
      },
      %{
        sha: "c0",
        position: 3,
        files: ["src/a.ts"],
        message: "m0",
        author_name: "D",
        author_email: nil,
        authored_at: nil,
        url: nil
      },
      %{
        sha: "cx",
        position: 4,
        files: ["README.md"],
        message: "mx",
        author_name: "E",
        author_email: nil,
        authored_at: nil,
        url: nil
      }
    ]

    paths = [
      "webpack://./src/a.ts",
      "https://cdn.example.com/static/b.ts?v=3",
      "app:///node_modules/x.js"
    ]

    assert [
             %{"sha" => "c2", "score" => 2, "files" => ["src/a.ts", "src/b.ts"]},
             %{"sha" => "c3"},
             %{"sha" => "c1"}
           ] =
             Suspects.rank(commits, paths, %{"static/" => "src/"})

    assert Suspects.normalize("webpack://./src/a.ts", %{}) == "src/a.ts"
    assert Suspects.normalize("/home/ci/build/src/a.ts", %{"/home/ci/build/" => ""}) == "src/a.ts"
    assert Suspects.rank(commits, [], %{}) == []
  end

  test "release_sources Ops: update validates the install and repository, get and sync_now", c do
    install(c, "github", %{"auth" => "token"})

    assert {:ok, %{source: nil}} =
             Ops.run("release_sources.get", c.admin, %{project_id: c.project})

    assert {:error, %Ket.Error{details: %{reason: "integration"}}} =
             Ops.run("release_sources.update", c.admin, %{
               project_id: c.project,
               repository: "acme/web"
             })

    assert {:error, %Ket.Error{details: %{reason: "repository"}}} =
             Ops.run("release_sources.update", c.admin, %{
               project_id: c.project,
               integration: "github",
               repository: "acme"
             })

    assert {:ok, %{source: %{repository: "acme/web", type: "release", enabled: true}}} =
             Ops.run("release_sources.update", c.admin, %{
               project_id: c.project,
               integration: "github",
               repository: "acme/web",
               config: %{"version_template" => "{tag}"}
             })

    assert {:ok, %{source: %{config: cfg}}} =
             Ops.run("release_sources.update", c.admin, %{
               project_id: c.project,
               config: %{"version_template" => nil}
             })

    assert cfg == %{}

    assert {:ok, %{source: %{status: "new"}}} =
             Ops.run("release_sources.sync_now", c.admin, %{project_id: c.project})

    assert {:error, %Ket.Error{code: :not_found}} =
             Ops.run("artifact_sources.sync_now", c.admin, %{project_id: c.project})
  end
end
