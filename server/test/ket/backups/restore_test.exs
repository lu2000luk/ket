defmodule Ket.Backups.RestoreTest do
  # Restore (13 §8, #253) on the app DB: a dry run writes nothing and reports counts and schema steps; `empty` loads
  # an instance backup into a fresh SQLite app DB with equal counts and sampled rows; a killed restore resumes;
  # `replace` of one env restores it, keeps the target's audit rows and leaves the other envs byte-identical; a key
  # mismatch and a :contract migration are refused before any write.
  use Ket.RepoCase, async: false

  alias Ket.Audit.Entry
  alias Ket.{Backups, Keys, Secrets, Tenancy}
  alias Ket.Backups.{Backup, Restore, RestoreRun, Tables}
  alias Ket.Backups.Restore.{Loader, Schema}
  alias Ket.Backups.Sources.AppDB
  alias Ket.Migrate.AppDB.{Conn, Copy}
  alias Ket.Test.BackupFixtures, as: F

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))
    prev = Application.get_env(:ket, Ket.Backups)
    staging = F.staging()
    Application.put_env(:ket, Ket.Backups, staging_dir: staging)
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    on_exit(fn ->
      restore_env(Ket.Storage, storage)
      restore_env(Ket.Backups, prev)
      Ket.Maintenance.apply_state(%{instance: nil, envs: %{}})
    end)

    {:ok, a} = Tenancy.create_org(%{slug: "a", name: "A"})
    {:ok, b} = Tenancy.create_org(%{slug: "b", name: "B"})
    {:ok, p1} = Tenancy.create_project(%{org_id: a.id, slug: "p1", name: "P1"})
    {:ok, p2} = Tenancy.create_project(%{org_id: b.id, slug: "p2", name: "P2"})

    env = fn p, slug ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: p.id, slug: slug, name: slug, kind: :staging})

      e
    end

    [e1, e2, e3] = [env.(p1, "e1"), env.(p1, "e2"), env.(p2, "e3")]

    {:ok, _} =
      Secrets.create(
        %{org_id: a.id, project_id: p1.id},
        %{name: "TOKEN", values: %{e1.id => "plain-e1-value", e2.id => "plain-e2-value"}},
        "t"
      )

    {:ok, _} =
      Secrets.create(
        %{org_id: b.id, project_id: p2.id},
        %{name: "TOKEN", values: %{e3.id => "plain-e3-value"}},
        "t"
      )

    keys = %{
      e1: "#{a.id}/#{p1.id}/#{e1.id}/attachments/one.bin",
      e2: "#{a.id}/#{p1.id}/#{e2.id}/attachments/two.bin",
      e3: "#{b.id}/#{p2.id}/#{e3.id}/attachments/three.bin"
    }

    for {k, key} <- keys, do: {:ok, _} = Ket.Storage.put(key, "object #{k}")

    %{a: a, b: b, p1: p1, p2: p2, e1: e1, e2: e2, e3: e3, keys: keys, staging: staging, dir: dir}
  end

  defp restore_env(key, nil), do: Application.delete_env(:ket, key)
  defp restore_env(key, value), do: Application.put_env(:ket, key, value)

  defp backup(c, scope, input \\ %{}) do
    {:ok, spec} =
      Backups.normalize(
        Map.merge(%{"encryption" => "none", "include" => %{"analytics" => "skip"}}, input)
      )

    id = Ket.ID.generate("bkp")

    Repo.insert!(%Backup{
      id: id,
      scope: to_string(scope.kind),
      org_id: scope[:org_id] || c.a.id,
      project_id: scope[:project_id],
      env_id: scope[:env_id],
      source: "manual",
      status: "running",
      destination: %{"kind" => "staging"},
      started_at: DateTime.utc_now(),
      created_by: "test"
    })

    {:ok, row} = Backups.run(id, spec, staging_dir: c.staging)
    Path.join(c.staging, row.location)
  end

  defp env_scope(c, e \\ :e1),
    do: %{kind: :env, org_id: c.a.id, project_id: c.p1.id, env_id: c[e].id}

  # a fresh SQLite app DB next to the live one
  defp fresh(c) do
    path = Path.join(c.dir, "target-#{System.unique_integer([:positive])}.db")
    {:ok, conn} = Conn.open("sqlite", "file:" <> path, create: true)
    Ket.Repo.impl().put_dynamic_repo(Ket.Repo.impl())
    on_exit(fn -> Conn.close(conn) end)
    conn
  end

  # rows per table of the live app DB, but the restore's own row and the jobs its webhooks enqueue
  defp counts do
    live = Restore.live_conn()

    Loader.on(live, fn ->
      for {t, _} <- Conn.tables(live),
          t not in ["restore_runs", "oban_jobs"],
          into: %{},
          do: {t, Copy.count(live, t, nil)}
    end)
  end

  # every table holding rows in the live app DB has the same count and sampled rows (by key) in `target`
  defp assert_same(target) do
    src = Restore.live_conn()
    # repo_fixtures: a test-only migration the fresh target does not run
    src_tables = Loader.on(src, fn -> Map.delete(Conn.tables(src), "repo_fixtures") end)
    dst_tables = Loader.on(target, fn -> Conn.tables(target) end)

    only =
      for {t, _} <- src_tables,
          Tables.included?(t, :instance),
          Map.has_key?(dst_tables, t),
          t not in ["oban_jobs", "audit_entries", "backups"],
          do: t

    assert {:ok, specs} = Copy.plan(src_tables, dst_tables, only)
    assert Loader.on(src, fn -> Copy.verify(src, target, specs, 500) end) == []
    assert Loader.on(target, fn -> Copy.count(target, "environments", nil) end) == 3
  end

  test "a dry run writes nothing and reports per-table counts and the schema steps", c do
    file = backup(c, %{kind: :instance})
    before = counts()

    assert {:ok, report} =
             Restore.execute(file, %{mode: "dry_run", scope: %{kind: :env, env_id: c.e1.id}},
               analytics: nil
             )

    assert counts() == before
    assert report["partial"] and report["scope"]["env_id"] == c.e1.id

    assert %{"backup" => 3, "kept" => 1, "target_before" => 1} =
             report["tables"]["app_db/environments"]

    assert %{"kept" => 1} = report["tables"]["app_db/secret_values"]
    assert report["schema"]["steps"] == [%{"step" => "load"}]
    assert report["objects"]["restored"] == 1
    assert %RestoreRun{status: "ok", mode: "dry_run"} = Repo.get!(RestoreRun, report["id"])
  end

  test "empty restores an instance backup into a fresh SQLite app DB: counts and sampled rows match",
       c do
    file = backup(c, %{kind: :instance})
    target = fresh(c)

    assert {:ok, report} = Restore.execute(file, %{mode: "empty"}, app: target, analytics: nil)
    assert report["mismatches"] == []
    assert [%{"step" => "migrate_to"}, %{"step" => "load"}] = report["schema"]["steps"]
    assert report["objects"]["restored"] == 3
    assert_same(target)

    # the scope exists now: a second empty restore is refused
    assert {:error, %Ket.Error{code: :invalid_input, message: m}} =
             Restore.execute(file, %{mode: "empty"}, app: target, analytics: nil)

    assert m =~ "without orgs"
  end

  test "a killed restore resumes from its checkpoints", c do
    file = backup(c, %{kind: :instance})
    target = fresh(c)
    id = Ket.ID.generate("rst")

    assert {:error, %Ket.Error{details: %{stopped: 3}}} =
             Restore.execute(file, %{mode: "empty"},
               app: target,
               analytics: nil,
               id: id,
               stop_after: 3
             )

    assert %RestoreRun{status: "running"} = Repo.get!(RestoreRun, id)

    assert {:ok, report} =
             Restore.execute(file, %{mode: "empty", resume: true},
               app: target,
               analytics: nil,
               id: id
             )

    assert report["mismatches"] == []
    assert %RestoreRun{status: "ok"} = Repo.get!(RestoreRun, id)
    assert_same(target)
  end

  test "replace of one env restores it, keeps the target's audit rows, other envs stay byte-identical",
       c do
    file = backup(c, env_scope(c))

    # after the backup: e1 is renamed, gets a key, an audit row and loses its object; e2 and e3 are left alone
    {:ok, _} = Tenancy.update_environment(c.e1, %{name: "renamed"})
    {:ok, _token, late} = Keys.issue(%{kind: :sk, org_id: c.a.id, env_id: c.e1.id, name: "late"})

    {:ok, note} =
      Ket.Audit.record(%{
        org_id: c.a.id,
        env_id: c.e1.id,
        actor_kind: "system",
        actor_id: "t",
        op: "test.note",
        resource_type: "test"
      })

    :ok = Ket.Storage.delete(c.keys.e1)
    others = other_envs(c)

    assert {:ok, report} =
             Restore.execute(file, %{mode: "replace", scope: %{kind: :env, env_id: c.e1.id}},
               analytics: nil
             )

    assert report["mismatches"] == []
    assert "bkp_" <> _ = pre = report["pre_restore_backup_id"]
    assert %Backup{source: "pre_restore", scope: "env"} = Repo.get!(Backup, pre)

    assert Tenancy.get_environment(c.e1.id).name == "e1"
    assert Repo.get(Keys.Key, late.id) == nil
    assert Repo.get(Entry, note.id)
    assert {:ok, "object e1"} = Ket.Storage.get(c.keys.e1)
    assert other_envs(c) == others
    assert Ket.Maintenance.env(c.e1.id) == nil

    ops = Repo.all(from(e in Entry, where: e.resource_type == "restore", select: e.op))
    assert Enum.sort(ops) == ["restore.finished", "restore.started"]
  end

  # every row of e2 and e3, as stored, in every table with env_id
  defp other_envs(c) do
    live = Restore.live_conn()
    raws = Enum.map([c.e2, c.e3], &(&1.id |> Ket.ID.decode() |> elem(1) |> elem(1)))
    ids = Enum.map_join(raws, ", ", &AppDB.lit(live, &1))

    Loader.on(live, fn ->
      for {t, %{columns: cols}} <- Conn.tables(live),
          col <- ["env_id", "id"],
          col in Enum.map(cols, &elem(&1, 0)),
          col == "env_id" or t == "environments",
          into: %{} do
        sql = ~s|SELECT * FROM "#{t}" WHERE "#{col}" IN (#{ids})|
        {t, Enum.sort(Conn.query!(live, sql).rows)}
      end
    end)
  end

  test "a key mismatch is refused before any write", c do
    file =
      backup(c, env_scope(c), %{"encryption" => "passphrase", "passphrase" => F.passphrase()})

    before = counts()

    for pw <- [nil, "not the passphrase at all"] do
      assert {:error, %Ket.Error{code: :backup_key_failed}} =
               Restore.execute(file, %{mode: "replace", passphrase: pw}, analytics: nil)
    end

    assert counts() == before
    assert Repo.aggregate(Backup, :count) == 1

    assert {:ok, %{"backup" => %{"auth" => "verified"}}} =
             Restore.execute(file, %{mode: "dry_run", passphrase: F.passphrase()}, analytics: nil)
  end

  test "a :contract migration in between: refused for a scoped replace, accepted for an empty instance",
       c do
    versions = Schema.versions()
    future = List.last(versions) + 1
    schema = [versions: versions ++ [future], contract: [future]]

    file = backup(c, env_scope(c))
    before = counts()

    assert {:error, %Ket.Error{code: :invalid_input, details: %{contract: [^future]}}} =
             Restore.execute(file, %{mode: "replace"}, [analytics: nil] ++ schema)

    assert counts() == before

    file = backup(c, %{kind: :instance})

    assert {:ok, report} =
             Restore.execute(file, %{mode: "empty"}, [app: fresh(c), analytics: nil] ++ schema)

    assert %{"step" => "migrate_up", "versions" => [^future]} =
             List.last(report["schema"]["steps"])
  end

  test "scope rules: no wider scope, no other ids, empty only where the scope is absent", c do
    file = backup(c, env_scope(c))

    assert {:error, %Ket.Error{code: :invalid_input, message: m}} =
             Restore.execute(
               file,
               %{mode: "dry_run", scope: %{kind: :project, project_id: c.p1.id}},
               analytics: nil
             )

    assert m =~ "wider scope"

    assert {:error, %Ket.Error{code: :invalid_input, message: m}} =
             Restore.execute(file, %{mode: "dry_run", scope: env_scope(c, :e2)}, analytics: nil)

    assert m =~ "other ids"

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Restore.execute(file, %{mode: "empty"}, analytics: nil)

    # an org's queued restore without instance admin: the header's scope must be its own org, never the instance
    assert {:error, %Ket.Error{code: :forbidden}} =
             Restore.execute(file, %{mode: "dry_run", org_id: c.b.id, instance_admin: false},
               analytics: nil
             )

    assert {:ok, _} =
             Restore.execute(file, %{mode: "dry_run", org_id: c.a.id, instance_admin: false},
               analytics: nil
             )

    inst = backup(c, %{kind: :instance})

    assert {:error, %Ket.Error{code: :forbidden}} =
             Restore.execute(inst, %{mode: "dry_run", org_id: c.a.id, instance_admin: false},
               analytics: nil
             )
  end

  test "a replace that stops halfway keeps the env in maintenance", c do
    file = backup(c, env_scope(c))
    params = %{mode: "replace", scope: %{kind: :env, env_id: c.e1.id}}

    assert {:error, %Ket.Error{details: %{stopped: 1}}} =
             Restore.execute(file, params, analytics: nil, stop_after: 1)

    assert Ket.Maintenance.env(c.e1.id) != nil
  end

  test "a write that crashes is audited, keeps maintenance on and writes no keyring", c do
    pw = "correct horse battery staple"

    file =
      backup(c, env_scope(c), %{
        "encryption" => "passphrase",
        "passphrase" => pw,
        "include" => %{"analytics" => "skip", "keyring" => true}
      })

    out = Path.join([c.dir, "missing-dir", "keyring.json"])
    params = %{mode: "replace", scope: %{kind: :env, env_id: c.e1.id}, passphrase: pw}

    assert {:error, %Ket.Error{message: m}} =
             Restore.execute(file, params, analytics: nil, keyring_out: out)

    assert m =~ "maintenance stays on"
    assert Ket.Maintenance.env(c.e1.id) != nil
    refute File.exists?(out)

    assert Repo.exists?(
             from(e in Entry, where: e.resource_type == "restore" and e.op == "restore.failed")
           )
  end
end
