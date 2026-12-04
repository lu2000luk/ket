defmodule Ket.CLI.BackupRestoreTest do
  # `ket backup create|list|inspect|verify|restore` with the server stopped (13 §9, #253), against Ket.Test.FakeS3
  # through KET_BACKUP_TARGET and the credential variables only.
  use Ket.RepoCase, async: false

  import ExUnit.CaptureIO

  alias Ket.{CLI, Tenancy}
  alias Ket.Test.{BackupFixtures, FakeS3}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))
    prev = Application.get_env(:ket, Ket.Backups)
    Application.put_env(:ket, Ket.Backups, staging_dir: BackupFixtures.staging())
    store = Application.get_env(:ket, Ket.ObjectStore)

    Application.put_env(:ket, Ket.ObjectStore,
      allow_hosts: ["localhost", "127.0.0.1"],
      retry_base_ms: 1
    )

    fake = FakeS3.start()

    on_exit(fn ->
      FakeS3.stop(fake)
      restore_env(Ket.ObjectStore, store)
      restore_env(Ket.Storage, storage)
      restore_env(Ket.Backups, prev)
      Ket.Maintenance.apply_state(%{instance: nil, envs: %{}})
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "a", name: "A"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "p", name: "P"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "e1", name: "e1", kind: :staging})

    q = "?endpoint=#{URI.encode_www_form(fake.endpoint)}&path_style=1"

    vars = %{
      "KET_BACKUP_ACCESS_KEY_ID" => "AKTEST",
      "KET_BACKUP_SECRET_ACCESS_KEY" => "fake-secret",
      "KET_BACKUP_TARGET" => "s3://ket/backups" <> q
    }

    %{fake: fake, env: env, q: q, vars: vars}
  end

  defp restore_env(key, nil), do: Application.delete_env(:ket, key)
  defp restore_env(key, value), do: Application.put_env(:ket, key, value)

  defp run(argv, vars, input \\ "") do
    me = self()
    io = [tty: false, color: false, env: vars, analytics: nil]

    err =
      capture_io(:stderr, fn ->
        out = capture_io(input, fn -> send(me, {:code, CLI.run(argv, io)}) end)
        send(me, {:out, out})
      end)

    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, err}
  end

  test "create, list, inspect, verify and restore through KET_BACKUP_TARGET", c do
    scope = "env:" <> c.env.id

    {0, out, _} =
      run(
        [
          "backup",
          "create",
          "--scope",
          scope,
          "--encrypt",
          "none",
          "--include",
          "analytics=skip"
        ],
        c.vars
      )

    assert [_, key] = Regex.run(~r/uploaded to (backups\/bkp_\w+\.ketbak)/, out)
    assert Map.has_key?(FakeS3.objects(c.fake), "ket/" <> key)

    {0, out, _} = run(["backup", "list", "--json"], c.vars)

    assert %{"files" => [%{"key" => ^key, "header" => %{"scope" => %{"kind" => "env"}}}]} =
             Jason.decode!(out)

    url = "s3://ket/" <> key <> c.q
    {0, out, _} = run(["backup", "inspect", url], c.vars)
    assert out =~ "format 1"
    {0, out, _} = run(["backup", "verify", "--deep", url], c.vars)
    assert out =~ "the manifest and rawHash match"

    {0, out, _} = run(["backup", "restore", url, "--json"], c.vars)
    assert %{"mode" => "dry_run", "scope" => %{"kind" => "env"}} = Jason.decode!(out)

    # a destructive mode asks first
    {2, _, err} = run(["backup", "restore", url, "--mode", "replace"], c.vars, "n\n")
    assert err =~ "not confirmed"

    {0, out, _} = run(["backup", "restore", url, "--mode", "replace", "--yes"], c.vars)
    assert out =~ "replace env" and out =~ "pre_restore backup bkp_"

    # KET_BACKUP_TARGET names the file: the restore needs no argument
    {0, _, _} = run(["backup", "restore"], Map.put(c.vars, "KET_BACKUP_TARGET", url))
  end

  test "usage and refusals: bad scope, wider scope, missing target", c do
    {2, _, err} = run(["backup", "create", "--scope", "env:nope"], c.vars)
    assert err =~ "--scope"

    {2, _, err} = run(["backup", "list"], Map.delete(c.vars, "KET_BACKUP_TARGET"))
    assert err =~ "--from"

    {2, _, err} = run(["backup", "restore"], Map.delete(c.vars, "KET_BACKUP_TARGET"))
    assert err =~ "KET_BACKUP_TARGET"
  end
end
