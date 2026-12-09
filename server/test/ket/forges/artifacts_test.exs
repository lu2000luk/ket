defmodule Ket.Forges.ArtifactsTest do
  # The debug artifact source (14 §6, #267) against `Ket.Test.FakeForge`: a release asset source map, a dSYM zip and
  # a ProGuard mapping from GitHub Actions, a Breakpad .sym from Bitbucket Downloads, each landing as a debug
  # artifact upload with its type and release; SHA-256 dedupe, expired and oversized files as warnings, the copy in
  # Ket outliving the forge's, and the rule preview. Storage root, Oban and the app env are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.Crashes.DebugArtifactUpload
  alias Ket.{Forges, Integrations, Ops}
  alias Ket.Forges.{Artifacts, Source}
  alias Ket.Forges.Jobs.FetchArtifact
  alias Ket.Test.{ConnectorsFixture, FakeForge}

  @moduletag :tmp_dir
  @aaa String.duplicate("a", 40)
  @ccc String.duplicate("c", 40)
  @map ~s({"version":3,"sources":["src/checkout.ts"],"mappings":"AAAA"})

  setup %{tmp_dir: dir} do
    old = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: dir)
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
      Application.put_env(:ket, Ket.Storage, old || [])
    end)

    c = ConnectorsFixture.tenancy()
    Map.merge(c, %{fake: fake, t: %{org_id: c.org, project_id: c.project}})
  end

  defp all_enqueued(opts), do: Oban.Testing.all_enqueued([repo: Repo.impl()] ++ opts)

  defp install(c, kind, config) do
    {:ok, i, _} =
      Integrations.create(
        c.t,
        %{kind: kind, name: kind, config: config, credentials: %{"token" => "t"}},
        "test"
      )

    i
  end

  defp zip(files) do
    {:ok, {_, bin}} =
      :zip.create(~c"a.zip", for({n, d} <- files, do: {String.to_charlist(n), d}), [:memory])

    bin
  end

  defp github(c) do
    fake = c.fake
    install(c, "github", %{"base_url" => fake.url, "auth" => "token"})

    FakeForge.route(
      fake,
      "GET",
      "/repos/acme/web/releases",
      {200, FakeForge.fixture("github/releases")}
    )

    FakeForge.route(fake, "GET", "/repos/acme/web/commits/v1.4.3", {200, %{"sha" => @ccc}})

    FakeForge.route(
      fake,
      "GET",
      "/repos/acme/web/compare/#{@aaa}...#{@ccc}",
      {200, %{"commits" => []}}
    )

    FakeForge.route(
      fake,
      "GET",
      "/repos/acme/web/actions/runs",
      {200, FakeForge.fixture("github/workflow_runs")}
    )

    FakeForge.route(
      fake,
      "GET",
      "/repos/acme/web/actions/runs/9002/artifacts",
      {200, FakeForge.fixture("github/run_9002_artifacts")}
    )

    huge = %{
      "id" => 7100,
      "name" => "dsyms",
      "size_in_bytes" => 3 * 1_073_741_824,
      "archive_download_url" => "$BASE/repos/acme/web/actions/artifacts/7100/zip",
      "expired" => false
    }

    FakeForge.route(
      fake,
      "GET",
      "/repos/acme/web/actions/runs/9001/artifacts",
      {200, %{"artifacts" => [huge]}}
    )

    FakeForge.route(fake, "GET", "/repos/acme/web/releases/assets/2001", fn req ->
      # the asset API answers with a redirect to object storage when asked for octet-stream
      assert req.headers["accept"] == "application/octet-stream"
      {302, [{"location", "$BASE/storage/app.js.map"}], ""}
    end)

    FakeForge.route(fake, "GET", "/storage/app.js.map", {200, @map})

    dsym =
      zip([
        {"MyApp.app.dSYM/Contents/Info.plist", "<plist/>"},
        {"MyApp.app.dSYM/Contents/Resources/DWARF/MyApp", "\xCF\xFA\xED\xFEdwarf"}
      ])

    FakeForge.route(fake, "GET", "/repos/acme/web/actions/artifacts/7001/zip", {200, dsym})

    FakeForge.route(
      fake,
      "GET",
      "/repos/acme/web/actions/artifacts/7002/zip",
      {200, zip([{"mapping.txt", "a.b.C -> a:\n"}])}
    )

    {:ok, _, _} =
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

    :ok = Forges.sync(Forges.source(c.project, :release).id, "test")
  end

  @rules [
    %{"source" => "release_asset", "match" => %{"name_glob" => "*.map"}, "type" => "sourcemap"},
    %{
      "source" => "ci_artifact",
      "match" => %{"name_glob" => "dsyms", "workflow" => "build.yml"},
      "type" => "dsym",
      "unzip" => true
    },
    %{
      "source" => "ci_artifact",
      "match" => %{"name_glob" => "proguard-mapping"},
      "type" => "proguard",
      "unzip" => true
    },
    %{"source" => "ci_artifact", "match" => %{"name_glob" => "symbols-*"}, "type" => "breakpad"}
  ]

  defp fetch_all do
    for j <- all_enqueued(worker: FetchArtifact), do: Artifacts.fetch(j.args)
  end

  defp uploads(c),
    do:
      Repo.all(from u in DebugArtifactUpload, where: u.project_id == ^c.project, order_by: u.type)

  test "release assets and CI artifacts land as uploads with type, release and checksum", c do
    github(c)

    {:ok, s, _} =
      Forges.put_source(
        c.t,
        :artifact,
        %{integration: "github", repository: "acme/web", config: %{"rules" => @rules}},
        "test"
      )

    assert :ok = Forges.sync(s.id, "test")
    s = Repo.get!(Source, s.id)
    assert %{"matched" => 5, "queued" => 3} = s.stats
    codes = s.stats["warnings"] |> Enum.map(& &1["code"]) |> Enum.sort()
    assert codes == ["artifact_expired", "artifact_too_large"]
    assert s.cursor["last_run_id"] == "9002"

    assert [:ok, :ok, :ok] = fetch_all()

    assert [
             %DebugArtifactUpload{
               type: "dsym",
               name: "MyApp",
               release: "web@1.4.3",
               source: "forge"
             },
             %DebugArtifactUpload{type: "proguard", name: "mapping.txt", release: "web@1.4.3"},
             %DebugArtifactUpload{
               type: "sourcemap",
               name: "app.js.map",
               release: "web@1.4.3",
               status: "queued"
             } = map
           ] = uploads(c)

    assert map.sha256 == Base.encode16(:crypto.hash(:sha256, @map), case: :lower)
    assert map.created_by == "forge:" <> s.id

    # a second poll fetches nothing again; the same file under another key is deduped by its checksum
    assert :ok = Forges.sync(s.id, "poll")
    assert Repo.get!(Source, s.id).stats["queued"] == 0

    job =
      Enum.find(
        all_enqueued(worker: FetchArtifact),
        &String.starts_with?(&1.args["key"], "asset:")
      )

    assert :ok = Artifacts.fetch(Map.put(job.args, "key", "asset:again"))
    assert length(uploads(c)) == 3

    # the forge deleting its copy (GitHub expiry) does not touch Ket's
    FakeForge.route(c.fake, "GET", "/storage/app.js.map", {410, %{"message" => "Gone"}})
    assert {:error, "HTTP 410: Gone"} = Artifacts.fetch(Map.put(job.args, "key", "asset:later"))
    assert length(uploads(c)) == 3
  end

  test "the rule preview lists what would be fetched without fetching", c do
    github(c)

    assert {:ok, %{files: files}} =
             Ops.run("forges.preview_rules", c.admin, %{
               project_id: c.project,
               integration: "github",
               repository: "acme/web",
               config: %{"rules" => @rules}
             })

    by_name = Map.new(files, &{{&1.name, &1.status}, &1})
    assert %{type: "sourcemap", release: "web@1.4.3", rule: 0} = by_name[{"app.js.map", "fetch"}]
    assert Map.has_key?(by_name, {"symbols-old", "expired"})
    assert Map.has_key?(by_name, {"dsyms", "too_large"})
    assert all_enqueued(worker: FetchArtifact) == []
    assert uploads(c) == []

    assert {:error, %Ket.Error{message: "rules must be at most 20 rules" <> _}} =
             Ops.run("forges.preview_rules", c.admin, %{
               project_id: c.project,
               integration: "github",
               repository: "acme/web",
               config: %{"rules" => [%{"source" => "ftp", "type" => "dsym"}]}
             })
  end

  test "a Breakpad .sym from Bitbucket Downloads, typed by auto", c do
    fake = c.fake
    install(c, "bitbucket", %{"base_url" => fake.url <> "/2.0"})

    FakeForge.route(
      fake,
      "GET",
      "/2.0/repositories/acme/api/downloads",
      {200, FakeForge.fixture("bitbucket/downloads")}
    )

    FakeForge.route(
      fake,
      "GET",
      "/2.0/repositories/acme/api/downloads/api.sym",
      {200, "MODULE Linux x86_64 0 api\n"}
    )

    {:ok, s, _} =
      Forges.put_source(
        c.t,
        :artifact,
        %{
          integration: "bitbucket",
          repository: "acme/api",
          config: %{
            "rules" => [%{"source" => "download", "type" => "auto", "release" => "api-downloads"}]
          }
        },
        "test"
      )

    assert :ok = Forges.sync(s.id, "test")
    assert [:ok] = fetch_all()

    assert [%DebugArtifactUpload{type: "breakpad", name: "api.sym", release: "api-downloads"}] =
             uploads(c)

    assert hd(FakeForge.calls(fake, "GET", "/2.0/repositories/acme/api/downloads/api.sym")).headers[
             "authorization"
           ] == "Bearer t"
  end

  test "auto types and zip limits" do
    assert Artifacts.auto_type("x/My.app.dSYM/Contents/Resources/DWARF/My") == "dsym"
    assert Artifacts.auto_type("app/build/mapping.txt") == "proguard"
    assert Artifacts.auto_type("game.sym") == "breakpad"
    assert Artifacts.auto_type("libgame.so") == "elf"
    assert Artifacts.auto_type("readme.md") == nil

    assert {:error, %Ket.Error{message: "unknown config keys: nope"}} =
             Artifacts.validate(nil, %{"nope" => 1})

    assert {:error, _} = Artifacts.validate(nil, %{"per_day_bytes" => 0})
  end
end
