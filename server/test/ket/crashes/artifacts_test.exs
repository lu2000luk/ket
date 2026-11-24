defmodule Ket.Crashes.ArtifactsTest do
  # Debug artifact uploads without the sidecar (06 §2.5.4, #86): upload links and KetWeb.Uploads, the artifacts.*
  # Ops and their permissions, lookups and their cache, retention, and an unavailable symbolizer. The sidecar itself
  # is Ket.Crashes.SymbolizerTest. Storage root and Oban are node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Test

  alias Ket.{Actor, Error, Ops, Storage, Tenancy}
  alias Ket.Crashes.{Artifacts, DebugArtifact, DebugArtifactUpload, Symbolicator}
  alias Ket.Crashes.Jobs.ProcessArtifact
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    old = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: dir)
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :symcache_dir, Path.join(dir, "sym")))

    on_exit(fn ->
      Application.put_env(:ket, Ket.Storage, old || [])
      Application.put_env(:ket, :boot, boot)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    owner = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    viewer = Repo.insert!(%Member{email: "v#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})

    %{
      org: org,
      p: p,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r2"}
    }
  end

  defp put(url, body) do
    [_, token] = String.split(url, "/api/v1/uploads/")
    conn = conn(:put, "/api/v1/uploads/" <> token, body)
    KetWeb.Uploads.call(conn, token)
  end

  describe "upload links" do
    test "a put token is not a download token and the reverse" do
      {:ok, up} = Storage.presign_put("o/p/project/debug-uploads/2026/11/x.bin", 60, 10)
      [_, put_tok] = String.split(up, "/api/v1/uploads/")
      {:ok, down} = Storage.presign_get("o/p/project/debug-uploads/2026/11/x.bin", 60)
      [_, get_tok] = String.split(down, "/api/v1/objects/")

      assert {:ok, %{key: "o/p/project/debug-uploads/2026/11/x.bin", max_bytes: 10}} =
               Storage.verify_put(put_tok)

      assert Storage.verify(put_tok) == {:error, :invalid}
      assert Storage.verify_put(get_tok) == {:error, :invalid}

      now = System.os_time(:second)
      {:ok, old} = Storage.presign_put("o/p/x", 60, 10, now: now - 120)

      assert old |> String.split("/api/v1/uploads/") |> List.last() |> Storage.verify_put() ==
               {:error, :expired}

      assert Storage.presign_put("../x", 60, 10) == {:error, :invalid_key}
    end

    test "PUT stores the body; over the cap is 413 and stores nothing; bad tokens and methods" do
      key = "o/p/project/debug-uploads/2026/11/a.bin"
      {:ok, url} = Storage.presign_put(key, 60, 8)

      conn = put(url, "12345678")
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body) == %{"size_bytes" => 8}
      assert Storage.get(key) == {:ok, "12345678"}

      assert put(url, "123456789").status == 413
      assert Storage.get(key) == {:ok, "12345678"}

      # streamed past the cap without a content-length
      big = :binary.copy("x", 3 * 1_048_576)
      {:ok, url2} = Storage.presign_put("o/p/project/debug-uploads/2026/11/b.bin", 60, 1_048_576)
      [_, tok2] = String.split(url2, "/api/v1/uploads/")

      conn =
        conn(:put, "/api/v1/uploads/" <> tok2, big)
        |> Map.update!(:req_headers, &List.keydelete(&1, "content-length", 0))
        |> KetWeb.Uploads.call(tok2)

      assert conn.status == 413
      assert {:error, _} = Storage.get("o/p/project/debug-uploads/2026/11/b.bin")

      assert KetWeb.Uploads.call(conn(:put, "/x", "a"), "nope.sig").status == 404
      [_, tok] = String.split(url, "/api/v1/uploads/")
      assert KetWeb.Uploads.call(conn(:get, "/x"), tok).status == 405
    end
  end

  describe "artifacts Ops" do
    test "create_upload, PUT, finalize queues the job; finalize is idempotent", c do
      assert {:error, %Error{code: :conflict}} =
               Ops.run("artifacts.finalize", c.owner, %{
                 "project_id" => c.p.id,
                 "upload_id" => create(c, "proguard").upload.id
               })

      r = create(c, "bundle", %{"release" => "web@1", "size_bytes" => 4})
      assert r.upload_method == "PUT"
      assert r.upload.status == "pending"
      assert r.upload.max_bytes == 4
      assert put(r.upload_url, "zip!").status == 200

      assert {:ok, %{status: "queued", size_bytes: 4} = u} =
               Ops.run("artifacts.finalize", c.owner, %{
                 "project_id" => c.p.id,
                 "upload_id" => r.upload.id
               })

      assert [%Oban.Job{queue: "symbolicate", args: %{"upload_id" => id}}] =
               Repo.all(
                 from(j in Oban.Job, where: j.worker == "Ket.Crashes.Jobs.ProcessArtifact")
               )

      assert id == u.id

      assert {:ok, %{status: "queued"}} =
               Ops.run("artifacts.finalize", c.owner, %{
                 "project_id" => c.p.id,
                 "upload_id" => u.id
               })

      assert Repo.aggregate(
               from(j in Oban.Job, where: j.worker == "Ket.Crashes.Jobs.ProcessArtifact"),
               :count
             ) == 1

      assert {:ok, %{status: "queued"}} =
               Ops.run("artifacts.get_upload", c.viewer, %{
                 "project_id" => c.p.id,
                 "upload_id" => u.id
               })
    end

    test "permissions and input checks", c do
      assert {:error, %Error{code: :forbidden}} =
               Ops.run("artifacts.create_upload", c.viewer, %{
                 "project_id" => c.p.id,
                 "type" => "elf"
               })

      assert {:error, %Error{code: :invalid_input}} =
               Ops.run("artifacts.create_upload", c.owner, %{
                 "project_id" => c.p.id,
                 "type" => "exe"
               })

      assert {:error, %Error{code: :payload_too_large}} =
               Ops.run("artifacts.create_upload", c.owner, %{
                 "project_id" => c.p.id,
                 "type" => "sourcemap",
                 "size_bytes" => 600 * 1_048_576
               })
    end

    test "list, get, delete and lookups", c do
      u = Repo.get!(DebugArtifactUpload, create(c, "bundle").upload.id)
      {:ok, cache_url} = Storage.presign_put("o/p/project/debug-artifacts/2026/11/c.smc", 60, 10)
      put(cache_url, "cache")

      a1 =
        artifact(c, u, %{
          kind: "sourcemap",
          debug_id: "c941d872-b1a3-4e5f-9a1b-2c3d4e5f6a7b",
          release: "web@1",
          path: "~/assets/app.js",
          cache_key: "o/p/project/debug-artifacts/2026/11/c.smc"
        })

      a2 =
        artifact(c, u, %{kind: "sourcemap", release: "web@1", dist: "a1", path: "~/assets/app.js"})

      a3 =
        artifact(c, u, %{
          kind: "elf",
          debug_id: "d61ec92b-5f19-bb86-64fa-63f84b0143f6",
          arch: "x86_64"
        })

      assert {:ok, %{artifacts: [%{id: id1}], next: next}} =
               Ops.run("artifacts.list", c.viewer, %{"project_id" => c.p.id, "limit" => 1})

      assert id1 == a3.id

      assert {:ok, %{artifacts: [_, _], next: nil}} =
               Ops.run("artifacts.list", c.viewer, %{"project_id" => c.p.id, "after" => next})

      assert {:ok, %{artifacts: [%{id: ^id1}]}} =
               Ops.run("artifacts.list", c.viewer, %{
                 "project_id" => c.p.id,
                 "debug_id" => "D61EC92B5F19BB8664FA63F84B0143F6"
               })

      assert {:ok, %{kind: "elf", arch: "x86_64"}} =
               Ops.run("artifacts.get", c.viewer, %{
                 "project_id" => c.p.id,
                 "artifact_id" => a3.id
               })

      assert Artifacts.lookup(c.p.id, {:debug_id, "C941D872-B1A3-4E5F-9A1B-2C3D4E5F6A7B"}).id ==
               a1.id

      assert Artifacts.lookup(c.p.id, {:path, "web@1", "a1", "~/assets/app.js"}).id == a2.id
      assert Artifacts.lookup(c.p.id, {:path, "web@1", nil, "~/assets/app.js"}).id == a1.id
      assert Artifacts.lookup(c.p.id, {:path, "web@2", nil, "~/assets/app.js"}) == nil

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("artifacts.delete", c.viewer, %{
                 "project_id" => c.p.id,
                 "artifact_id" => a1.id
               })

      assert {:ok, %{id: _}} =
               Ops.run("artifacts.delete", c.owner, %{
                 "project_id" => c.p.id,
                 "artifact_id" => a1.id
               })

      assert {:error, _} = Storage.get("o/p/project/debug-artifacts/2026/11/c.smc")
      assert Artifacts.lookup(c.p.id, {:debug_id, "c941d872-b1a3-4e5f-9a1b-2c3d4e5f6a7b"}) == nil

      assert {:error, %Error{code: :not_found}} =
               Ops.run("artifacts.get", c.viewer, %{
                 "project_id" => c.p.id,
                 "artifact_id" => a1.id
               })
    end

    test "processing without a symbolizer retries, then fails the upload on the last attempt",
         c do
      r = create(c, "proguard")
      put(r.upload_url, "a -> b:\n")

      {:ok, _} =
        Ops.run("artifacts.finalize", c.owner, %{
          "project_id" => c.p.id,
          "upload_id" => r.upload.id
        })

      job = %Oban.Job{args: %{"upload_id" => r.upload.id}, attempt: 1, max_attempts: 5}
      assert {:error, "no symbolizer runs on this node"} = ProcessArtifact.perform(job)

      assert %{status: "queued", error: "no symbolizer runs on this node"} =
               Repo.get!(DebugArtifactUpload, r.upload.id)

      assert :ok = ProcessArtifact.perform(%{job | attempt: 5})
      assert %{status: "failed"} = Repo.get!(DebugArtifactUpload, r.upload.id)

      # a crash with candidate frames but no symbolizer anywhere keeps its frames
      event = %{
        "platform" => "java",
        "debug_meta" => %{"images" => [%{"type" => "proguard", "uuid" => "x"}]},
        "exception" => [
          %{"stacktrace" => %{"frames" => [%{"module" => "a.b", "function" => "a"}]}}
        ]
      }

      assert {:failed, ^event} = Symbolicator.symbolicate(event, project_id: c.p.id)
      assert {:none, %{}} = Symbolicator.symbolicate(%{"exception" => []}, project_id: c.p.id)
    end

    test "a manifest with non-map headers is read from disk and does not raise", c do
      {:ok, {_, zip}} =
        :zip.create(
          ~c"b.zip",
          [
            {~c"manifest.json",
             Jason.encode!(%{
               files: %{"a/x.js.map" => %{type: "source_map", headers: "x", debug_id: 5}}
             })},
            {~c"a/x.js.map", ~s({"version":3,"sources":[],"mappings":""})}
          ],
          [:memory]
        )

      r = create(c, "bundle", %{"size_bytes" => byte_size(zip)})
      put(r.upload_url, zip)

      {:ok, _} =
        Ops.run("artifacts.finalize", c.owner, %{
          "project_id" => c.p.id,
          "upload_id" => r.upload.id
        })

      # got as far as the sidecar call: the manifest parsed and the map was unzipped
      job = %Oban.Job{args: %{"upload_id" => r.upload.id}, attempt: 1, max_attempts: 5}

      assert {:error, "a/x.js.map: no symbolizer runs on this node"} =
               ProcessArtifact.perform(job)
    end

    test "prune removes unused artifacts, orphaned and abandoned uploads", c do
      u = Repo.get!(DebugArtifactUpload, create(c, "elf").upload.id)
      old = DateTime.add(DateTime.utc_now(), -200 * 86_400)

      stale =
        artifact(c, u, %{
          kind: "elf",
          debug_id: "d61ec92b-5f19-bb86-64fa-63f84b0143f6",
          inserted_at: old
        })

      fresh =
        artifact(c, u, %{
          kind: "elf",
          debug_id: "4c4c4432-5555-3144-a10a-5465f55f61b2",
          last_used_at: DateTime.utc_now(),
          inserted_at: old
        })

      abandoned = Repo.get!(DebugArtifactUpload, create(c, "pdb").upload.id)

      abandoned
      |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -2 * 86_400))
      |> Repo.update!()

      stuck = Repo.get!(DebugArtifactUpload, create(c, "elf").upload.id)

      stuck
      |> Ecto.Changeset.change(
        status: "processing",
        updated_at: DateTime.add(DateTime.utc_now(), -4 * 86_400)
      )
      |> Repo.update!()

      assert {:ok, %{artifacts: 1, uploads: 2}} = Artifacts.prune()
      assert Repo.get(DebugArtifactUpload, stuck.id) == nil
      assert Repo.get(DebugArtifact, stale.id) == nil
      assert Repo.get(DebugArtifact, fresh.id)
      assert Repo.get(DebugArtifactUpload, abandoned.id) == nil
      assert Repo.get(DebugArtifactUpload, u.id)
    end
  end

  test "path and debug id normalization" do
    assert Artifacts.normalize_path("https://app.example.com/assets/app.js?v=2#x") ==
             "~/assets/app.js"

    assert Artifacts.normalize_path("~/static/a.js") == "~/static/a.js"
    assert Artifacts.normalize_path("/srv/app/dist/main.js") == "~/srv/app/dist/main.js"
    assert Artifacts.normalize_path("app:///main.js") == "~/main.js"

    assert Artifacts.normalize_debug_id("D1E3C1A1B2C34D5E8F90A1B2C3D4E5F60") ==
             "d1e3c1a1-b2c3-4d5e-8f90-a1b2c3d4e5f6"

    assert Artifacts.normalize_debug_id("d1e3c1a1-b2c3-4d5e-8f90-a1b2c3d4e5f6-1a") ==
             "d1e3c1a1-b2c3-4d5e-8f90-a1b2c3d4e5f6-1a"

    assert Artifacts.normalize_debug_id("nope") == nil
  end

  defp create(c, type, extra \\ %{}) do
    {:ok, r} =
      Ops.run(
        "artifacts.create_upload",
        c.owner,
        Map.merge(%{"project_id" => c.p.id, "type" => type}, extra)
      )

    r
  end

  defp artifact(c, u, attrs) do
    Repo.insert!(
      struct(
        DebugArtifact,
        Map.merge(
          %{
            project_id: c.p.id,
            upload_id: u.id,
            storage_key: u.storage_key,
            size_bytes: 1,
            inserted_at: DateTime.utc_now()
          },
          attrs
        )
      )
    )
  end
end
