defmodule Ket.Docs.BundlesTest do
  # 30 §14.3, §17 (#611): bundle checks, refresh against a fake bundle server, activation and rollback, delete,
  # pruning, auto refresh. Node-global app env and the docs store: not async.
  use Ket.RepoCase, async: false

  alias Ket.Backups.Tables
  alias Ket.Docs
  alias Ket.Docs.{Bundle, Bundles, Store}
  alias Ket.Docs.Jobs.Refresh
  alias Ket.DocsFixture, as: Fx

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    boot = Application.get_env(:ket, :boot, [])
    docs = Application.get_env(:ket, Ket.Docs)
    storage = Application.get_env(:ket, Ket.Storage)

    File.mkdir_p!(Path.join(tmp, "bundled"))
    File.write!(Path.join(tmp, "bundled/README.md"), "# Bundled docs\n\nFrom the image.\n")

    Application.put_env(:ket, Ket.Docs,
      root: Path.join(tmp, "bundled"),
      data_dir: Path.join(tmp, "data"),
      allow_hosts: ["127.0.0.1"]
    )

    Application.put_env(:ket, Ket.Storage, root: Path.join(tmp, "objects"))
    {:ok, _} = Store.swap(nil)

    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
    )

    {_srv, base} = Fx.serve(Fx.BundleServer)

    on_exit(fn ->
      Store.swap(nil)
      Application.put_env(:ket, :boot, boot)
      restore(Ket.Docs, docs)
      restore(Ket.Storage, storage)
      Application.delete_env(:ket, Fx.BundleServer)
    end)

    %{base: base, boot: boot}
  end

  defp restore(key, nil), do: Application.delete_env(:ket, key)
  defp restore(key, v), do: Application.put_env(:ket, key, v)

  defp publish(gz, entries) do
    Application.put_env(:ket, Fx.BundleServer,
      files: %{
        "/b/index.json" => Jason.encode!(entries),
        "/b/ket-docs-#{Bundles.line()}.tar.gz" => gz
      }
    )
  end

  defp put_boot(kv),
    do: Application.put_env(:ket, :boot, Keyword.merge(Application.get_env(:ket, :boot, []), kv))

  # the job the refresh queued, run here
  defp run_job(%Bundle{id: id}, activate \\ true),
    do:
      Refresh.perform(%Oban.Job{
        args: %{"bundle_id" => id, "activate" => activate, "by" => "member:m"}
      })

  describe "check_tar/1" do
    test "a good tree passes, with its file count" do
      assert {:ok, %{files: 4, tar: tar}} = Bundles.check_tar(Fx.tar_gz(Fx.good_entries()))
      assert is_binary(tar)
    end

    test "refuses links, paths leaving the tree, other files, big files and records" do
      bad = [
        {[{"x.md", {:symlink, "/etc/passwd"}}], "is not a regular file"},
        {[{"../evil.md", "x"}], "leaves the bundle"},
        {[{"guides/../../evil.md", "x"}], "leaves the bundle"},
        {[{"/abs.md", "x"}], "is an absolute path"},
        {[{"run.sh", "x"}], "is not .md, .txt or .json"},
        {[{"big.md", String.duplicate("a", 512 * 1024 + 1)}], "is over 512 KB"},
        {[{"plan/secret.md", "x"}], "is not docs"},
        {[{"empty", :dir}], "holds no file"}
      ]

      for {entries, why} <- bad do
        assert {:error, %Ket.Error{code: :invalid_input, message: msg}} =
                 Bundles.check_tar(Fx.tar_gz(entries))

        assert msg =~ why, "#{inspect(entries |> hd() |> elem(0))}: #{msg}"
      end

      assert {:error, %Ket.Error{message: "the bundle is not a gzip file"}} =
               Bundles.check_tar("nope")
    end
  end

  test "source_url: the setting, else the docs container, else the public site", %{boot: boot} do
    Application.put_env(
      :ket,
      :boot,
      Keyword.drop(boot, [:docs_bundle_url, :docs_upstream, :docs_public_url])
    )

    assert Bundles.source_url() == nil
    put_boot(docs_public_url: "https://docs.example.com/")
    assert Bundles.source_url() == "https://docs.example.com/bundles"
    put_boot(docs_upstream: "http://ket-docs:3000")
    assert Bundles.source_url() == "http://ket-docs:3000/docs/bundles"
    put_boot(docs_bundle_url: "https://mirror.example.com/b/index.json")
    assert Bundles.source_url() == "https://mirror.example.com/b"
    assert Bundles.source_url("https://x.example.com/y/") == "https://x.example.com/y"
  end

  test "refresh downloads, checks, stores and activates; the same commit is skipped", %{
    base: base
  } do
    gz = Fx.tar_gz(Fx.good_entries())
    publish(gz, [Fx.entry(gz, "0.0"), Fx.entry(gz, Bundles.line())])

    assert {:ok, %{bundle: %Bundle{status: :downloading} = b, skipped: false}} =
             Bundles.refresh(%{source_url: base <> "/b", by: "member:m"})

    assert :ok = run_job(b)
    b = Repo.get!(Bundle, b.id)
    assert %{status: :active, file_count: 4, activated_by: "member:m", commit: "c0ffee1"} = b
    assert {:ok, ^gz} = Ket.Storage.get(Bundle.object_key(b.sha256))

    assert Docs.root() == Path.join([Store.dir(), b.sha256])
    assert {:ok, "# Quickstart" <> _} = Docs.read("guides/quick.md")
    assert Docs.version() == Bundles.line()
    assert [%{path: "guides/quick.md"} | _] = Docs.search("refreshed install")

    assert {:ok, %{bundle: %Bundle{id: same}, skipped: true}} =
             Bundles.refresh(%{source_url: base <> "/b"})

    assert same == b.id

    # rollback to the image's tree
    assert {:ok, %{active: nil, previous: previous}} = Bundles.activate("bundled", "member:m")
    assert previous == b.id
    assert Docs.root() == Docs.bundled_root()
    assert {:ok, "# Bundled docs" <> _} = Docs.read("README.md")
    assert Repo.get!(Bundle, b.id).status == :ready

    # and back
    assert {:ok, %{active: %Bundle{id: id}, previous: "bundled"}} = Bundles.activate(b.id, nil)
    assert id == b.id
  end

  test "a refresh without activate leaves the tree; wrong sha256, size and release line fail", %{
    base: base
  } do
    gz = Fx.tar_gz(Fx.good_entries())

    publish(gz, [Fx.entry(gz, Bundles.line())])
    {:ok, %{bundle: b}} = Bundles.refresh(%{source_url: base <> "/b", activate: false})
    run_job(b, false)
    assert Repo.get!(Bundle, b.id).status == :ready
    assert Docs.root() == Docs.bundled_root()

    bad_sha = %{Fx.entry(gz, Bundles.line(), "c2") | "sha256" => String.duplicate("0", 64)}
    publish(gz, [bad_sha])
    {:ok, %{bundle: b}} = Bundles.refresh(%{source_url: base <> "/b"})
    run_job(b)

    assert %{status: :failed, error: "the bundle's sha256 does not match the index"} =
             Repo.get!(Bundle, b.id)

    bad_size = %{Fx.entry(gz, Bundles.line(), "c3") | "bytes" => byte_size(gz) + 1}
    publish(gz, [bad_size])
    {:ok, %{bundle: b}} = Bundles.refresh(%{source_url: base <> "/b"})
    run_job(b)
    assert %{status: :failed, error: "the bundle has " <> _} = Repo.get!(Bundle, b.id)

    evil = Fx.tar_gz([{"../evil.md", "x"}])
    publish(evil, [Fx.entry(evil, Bundles.line(), "c4")])
    {:ok, %{bundle: b}} = Bundles.refresh(%{source_url: base <> "/b"})
    run_job(b)

    assert %{status: :failed, error: "bundle entry \"../evil.md\" leaves the bundle"} =
             Repo.get!(Bundle, b.id)

    publish(gz, [Fx.entry(gz, "0.0")])

    assert {:error, %Ket.Error{message: "the bundle index lists no bundle for " <> _}} =
             Bundles.refresh(%{source_url: base <> "/b"})

    assert {:error, %Ket.Error{code: :upstream_error}} =
             Bundles.refresh(%{source_url: base <> "/nothing"})

    assert Docs.root() == Docs.bundled_root()
  end

  test "delete refuses the active bundle; refreshes keep the 3 newest", %{base: base} do
    ids =
      for n <- 1..5 do
        gz = Fx.tar_gz(Fx.good_entries("Tree #{n}"))
        publish(gz, [Fx.entry(gz, Bundles.line(), "c#{n}")])
        {:ok, %{bundle: b}} = Bundles.refresh(%{source_url: base <> "/b"})
        :ok = run_job(b)
        b.id
      end

    left = Repo.all(from(b in Bundle, select: b.id))
    assert Enum.sort(left) == Enum.sort(Enum.take(ids, -3))
    active = List.last(ids)

    assert {:error, %Ket.Error{code: :conflict}} = Bundles.delete(active)
    older = Enum.at(ids, 2)
    sha = Repo.get!(Bundle, older).sha256
    assert {:ok, _} = Bundles.delete(older)
    assert {:error, _} = Ket.Storage.get(Bundle.object_key(sha))
    assert {:error, %Ket.Error{code: :not_found}} = Bundles.delete(older)

    assert {:ok, {[%Bundle{id: ^active}], next}} = Bundles.list(1, nil)
    assert {:ok, {[%Bundle{}], nil}} = Bundles.list(1, next)
  end

  test "builds without git (commit unknown) are told apart by sha256; the old tree's caches go",
       %{
         base: base
       } do
    gz1 = Fx.tar_gz(Fx.good_entries("Tree 1"))
    publish(gz1, [Fx.entry(gz1, Bundles.line(), "unknown")])
    {:ok, %{bundle: b1, skipped: false}} = Bundles.refresh(%{source_url: base <> "/b"})
    :ok = run_job(b1)
    root1 = Docs.root()
    assert [_ | _] = Docs.search("refreshed install")
    assert :persistent_term.get({Docs, root1}, nil)

    gz2 = Fx.tar_gz(Fx.good_entries("Tree 2"))
    publish(gz2, [Fx.entry(gz2, Bundles.line(), "unknown")])
    assert {:ok, %{bundle: b2, skipped: false}} = Bundles.refresh(%{source_url: base <> "/b"})
    :ok = run_job(b2)
    assert Docs.root() != root1
    assert :persistent_term.get({Docs, root1}, nil) == nil
  end

  test "failed and stuck rows do not push ready bundles out", %{base: base} do
    good =
      for n <- 1..3 do
        gz = Fx.tar_gz(Fx.good_entries("Tree #{n}"))
        publish(gz, [Fx.entry(gz, Bundles.line(), "c#{n}")])
        {:ok, %{bundle: b}} = Bundles.refresh(%{source_url: base <> "/b"})
        :ok = run_job(b)
        b.id
      end

    for n <- 4..6 do
      gz = Fx.tar_gz(Fx.good_entries("Bad #{n}"))
      publish(gz, [%{Fx.entry(gz, Bundles.line(), "c#{n}") | "bytes" => 1}])
      {:ok, %{bundle: b}} = Bundles.refresh(%{source_url: base <> "/b"})
      run_job(b)
    end

    gz = Fx.tar_gz(Fx.good_entries("Stuck"))
    publish(gz, [Fx.entry(gz, Bundles.line(), "c7")])
    {:ok, %{bundle: stuck}} = Bundles.refresh(%{source_url: base <> "/b"})

    stuck
    |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -7200, :second))
    |> Repo.update!()

    gz = Fx.tar_gz(Fx.good_entries("Tree 8"))
    publish(gz, [Fx.entry(gz, Bundles.line(), "c8")])
    {:ok, %{bundle: last}} = Bundles.refresh(%{source_url: base <> "/b"})
    :ok = run_job(last)

    left = Repo.all(from(b in Bundle, select: {b.id, b.status}))
    assert Enum.sort(Enum.map(left, &elem(&1, 0))) == Enum.sort(Enum.drop(good, 1) ++ [last.id])
  end

  test "a missing object refuses activation and marks the bundle missing", %{base: base} do
    gz = Fx.tar_gz(Fx.good_entries())
    publish(gz, [Fx.entry(gz, Bundles.line())])
    {:ok, %{bundle: b}} = Bundles.refresh(%{source_url: base <> "/b", activate: false})
    run_job(b, false)
    :ok = Ket.Storage.delete(Bundle.object_key(b.sha256))

    assert {:error, %Ket.Error{code: :unavailable}} = Bundles.activate(b.id, nil)
    assert Repo.get!(Bundle, b.id).status == :missing
    assert Docs.root() == Docs.bundled_root()
  end

  test "auto refresh: off, daily, weekly", %{base: base} do
    gz = Fx.tar_gz(Fx.good_entries())
    publish(gz, [Fx.entry(gz, Bundles.line())])
    put_boot(docs_bundle_url: base <> "/b", docs_auto_refresh: :off)
    assert Bundles.auto_refresh() == :skipped
    assert Refresh.perform(%Oban.Job{args: %{}}) == :ok
    assert Repo.aggregate(Bundle, :count) == 0

    put_boot(docs_auto_refresh: :daily)
    assert {:ok, %{active: %Bundle{}}} = Bundles.auto_refresh()
    assert Bundles.auto_refresh() == :skipped

    gz2 = Fx.tar_gz(Fx.good_entries("Two"))
    publish(gz2, [Fx.entry(gz2, Bundles.line(), "c2")])
    put_boot(docs_auto_refresh: :weekly)
    assert Bundles.auto_refresh() == :skipped
    assert {:ok, _} = Bundles.auto_refresh(DateTime.add(DateTime.utc_now(), 7 * 86_400))
    assert Repo.aggregate(Bundle, :count) == 2
  end

  test "next_run follows the 04:29 UTC cron" do
    now = ~U[2026-12-11 10:00:00Z]
    assert Bundles.next_run(:off, nil, now) == nil
    assert Bundles.next_run(:daily, nil, now) == ~U[2026-12-12 04:29:00Z]
    assert Bundles.next_run(:daily, nil, ~U[2026-12-11 03:00:00Z]) == ~U[2026-12-11 04:29:00Z]
    assert Bundles.next_run(:weekly, ~U[2026-12-11 04:29:00Z], now) == ~U[2026-12-18 04:29:00Z]
  end

  test "docs_bundles is never backed up" do
    assert {:excluded, _} = Tables.classes()["docs_bundles"]
  end
end
