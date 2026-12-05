defmodule Ket.Backups.RunTest do
  # Backup runs of the app DB, objects, config and keyring (13 §3, §4, #251): exactly the registry's rows per scope,
  # vault rows still wrapped, manifest counts equal to the sources, writes after the cut absent, object GC held.
  use Ket.RepoCase, async: false

  alias Ket.Analytics.Freeze
  alias Ket.{Backups, Secrets, Tenancy}
  alias Ket.Backups.{Backup, Format, Tables}
  alias Ket.Migrate.AppDB.Conn
  alias Ket.Test.BackupFixtures, as: F

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))

    on_exit(fn ->
      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)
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

    %{
      a: a,
      b: b,
      p1: p1,
      p2: p2,
      e1: e1,
      e2: e2,
      e3: e3,
      keys: keys,
      staging: F.staging()
    }
  end

  # a catalog row and its run (the job's body), unencrypted unless asked
  defp backup(c, scope, input \\ %{}, opts \\ []) do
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

    Backups.run(id, spec, [staging_dir: c.staging] ++ opts)
  end

  defp read(c, row, opts \\ []) do
    path = Path.join(c.staging, row.location)
    acc = %{entries: %{}, ends: %{}, manifest: nil}
    assert {:ok, got, report} = Format.reduce(path, acc, &collect/2, opts)
    Map.put(got, :header, report.header)
  end

  defp collect({:manifest, m}, acc), do: %{acc | manifest: m}

  defp collect({:end, %{"path" => p}, meta} = e, acc),
    do: %{acc | ends: Map.put(acc.ends, p, meta), entries: F.collect(e, acc.entries)}

  defp collect(event, acc), do: %{acc | entries: F.collect(event, acc.entries)}

  defp rows(got, table) do
    case got.entries["app_db/" <> table] do
      {:rows, rows} -> rows
      nil -> nil
    end
  end

  defp raw(prefixed), do: prefixed |> Ket.ID.decode() |> elem(1) |> elem(1)
  defp bin({:blob, b}), do: b
  defp bin(b), do: b

  defp live_conn do
    repo = Ket.Repo.impl()
    kind = if Ket.Repo.dialect() == :postgres, do: "postgres", else: "sqlite"
    %Conn{kind: kind, repo: repo, pid: repo, dialect: Ket.Repo.dialect()}
  end

  defp live_count(table) do
    where = if f = Tables.filter(table), do: " WHERE " <> f, else: ""
    %{rows: [[n]]} = Repo.query!(~s|SELECT count(*) FROM "#{table}"| <> where)
    n
  end

  test "an instance backup holds every row of every backed-up table and every object", c do
    assert {:ok, row} = backup(c, %{kind: :instance})
    assert row.status == "ok" and row.consistency == "strict"
    got = read(c, row)

    live = Conn.tables(live_conn())
    included = live |> Map.keys() |> Enum.filter(&Tables.included?(&1, :instance)) |> Enum.sort()

    app = for {"app_db/" <> t, _} <- got.entries, do: t
    assert Enum.sort(app) == included
    refute "backups" in app or "storage_gc_holds" in app

    # the manifest counts are the sources' counts
    by_path = Map.new(got.manifest["entries"], &{&1["path"], &1})

    for t <- included do
      assert by_path["app_db/" <> t]["rows"] == live_count(t), t
      assert length(rows(got, t)) == live_count(t), t

      assert %{"n" => _, "total" => _, "sha256" => "sha256:" <> _} =
               got.ends["app_db/" <> t]["sample"]
    end

    total = Enum.sum(for t <- included, do: live_count(t))
    assert got.header["contents"]["appDb"] == %{"tables" => length(included), "rows" => total}
    assert got.header["scope"]["kind"] == "instance"
    assert got.header["cutAt"] == got.manifest["cutAt"]

    # objects as stored, the config dump; no keyring unless asked
    for {_, key} <- c.keys do
      assert got.entries["objects/" <> key] ==
               {:raw, File.read!(Path.join(Ket.Storage.root(), key))}
    end

    assert got.header["contents"]["objects"]["count"] == 3
    assert {:raw, json} = got.entries["config/instance.json"]
    assert %{"config" => _, "envVars" => _} = Jason.decode!(json)
    refute Map.has_key?(got.entries, "keyring/keyring.json")
  end

  test "an environment backup holds only that environment's rows and objects", c do
    assert {:ok, row} =
             backup(c, %{kind: :env, org_id: c.a.id, project_id: c.p1.id, env_id: c.e1.id})

    assert row.status == "ok"
    got = read(c, row)
    e1 = raw(c.e1.id)

    assert [[id | _]] = rows(got, "environments")
    assert bin(id) == e1
    assert rows(got, "orgs") == [] and rows(got, "projects") == []
    refute Map.has_key?(got.entries, "app_db/oban_jobs")

    # every row with an env_id is the environment's; no other environment or org appears anywhere
    live = Conn.tables(live_conn())

    for {"app_db/" <> t, {:rows, rs}} <- got.entries,
        cols = Enum.map(live[t].columns, &elem(&1, 0)),
        i = Enum.find_index(cols, &(&1 == "env_id")),
        i != nil,
        r <- rs,
        do: assert(bin(Enum.at(r, i)) == e1, t)

    others = Enum.map([c.e2.id, c.e3.id, c.b.id, c.p2.id], &raw/1)

    for {"app_db/" <> t, {:rows, rs}} <- got.entries,
        r <- rs,
        v <- r,
        do: refute(bin(v) in others, t)

    assert [_] = rows(got, "secret_values")

    # vault rows stay wrapped: the ciphertext as stored, never the plaintext
    refute :erlang.term_to_binary(got.entries) =~ "plain-e1-value"

    assert Map.keys(got.entries) |> Enum.filter(&String.starts_with?(&1, "objects/")) ==
             ["objects/" <> c.keys.e1]

    by_path = Map.new(got.manifest["entries"], &{&1["path"], &1})
    assert by_path["app_db/secret_values"]["rows"] == 1
    assert got.manifest["envs"] == [c.e1.id]
    assert got.header["scope"]["envId"] == c.e1.id
    refute Map.has_key?(got.entries, "config/instance.json")
  end

  test "an org backup holds its projects and their org-level secret values", c do
    {:ok, _} = Secrets.create_org(c.a.id, %{name: "ORG_KEY"}, "plain-org-value", "t")
    assert {:ok, row} = backup(c, %{kind: :org, org_id: c.a.id})
    got = read(c, row)

    assert [[id | _]] = rows(got, "orgs")
    assert bin(id) == raw(c.a.id)
    assert length(rows(got, "projects")) == 1 and length(rows(got, "environments")) == 2
    # two env values of TOKEN plus the org-level value of ORG_KEY
    assert length(rows(got, "secret_values")) == 3
    refute :erlang.term_to_binary(got.entries) =~ "plain-org-value"
  end

  test "a write after the cut is not in the backup; GC is held for the run", c do
    path = Path.join(Ket.Storage.root(), c.keys.e1)
    # written well before the delete (a key written again after its deferral is kept)
    File.touch!(path, System.os_time(:second) - 60)

    after_cut = fn _snap ->
      {:ok, _} =
        Secrets.create(
          %{org_id: c.a.id, project_id: c.p1.id},
          %{name: "LATE", values: %{c.e1.id => "plain-late"}},
          "t"
        )

      # a delete during the run is deferred: the object stays for the copy
      assert :ok = Ket.Storage.delete(c.keys.e1)
      assert File.exists?(path)
    end

    assert {:ok, row} =
             backup(
               c,
               %{kind: :env, org_id: c.a.id, project_id: c.p1.id, env_id: c.e1.id},
               %{},
               after_cut: after_cut
             )

    got = read(c, row)
    assert Map.has_key?(got.entries, "objects/" <> c.keys.e1)

    # the deferred delete ran once the hold was released
    refute File.exists?(path)
    assert Repo.aggregate("storage_deferred_deletes", :count) == 0
    assert Repo.aggregate("storage_gc_holds", :count) == 0

    # strict on a real snapshot; a sandboxed Postgres test transaction sees its own writes
    if Ket.Repo.dialect() == :sqlite do
      assert row.consistency == "strict"
      assert [_] = rows(got, "secret_values")
      assert length(Repo.all(from(v in "secret_values", select: v.version))) == 4
    end
  end

  test "encryption, keyring entry and failures", c do
    pw = "correct horse battery staple"

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Backups.normalize(%{"include" => %{"keyring" => true}, "encryption" => "keyring"})

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Backups.normalize(%{"encryption" => "passphrase", "passphrase" => "short"})

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Backups.normalize(%{"destination" => %{"kind" => "local", "path" => "rel/dir"}})

    assert {:ok, row} =
             backup(
               c,
               %{kind: :instance},
               %{
                 "encryption" => "passphrase",
                 "passphrase" => pw,
                 "include" => %{"analytics" => "skip", "keyring" => true}
               }
             )

    assert row.header["encrypted"] == true
    got = read(c, row, passphrase: pw)
    assert {:raw, json} = got.entries["keyring/keyring.json"]
    assert %{"keys" => [%{"kid" => "test"}]} = Jason.decode!(json)
    assert got.header["contents"]["keyring"] == true

    # a scope that is gone fails the run and records it
    assert {:error, %Ket.Error{code: :not_found}} =
             backup(c, %{
               kind: :env,
               org_id: c.a.id,
               project_id: c.p1.id,
               env_id: Ket.ID.generate("env")
             })

    assert %{status: "failed", error: "the backup's env does not exist"} =
             Repo.one(from(b in Backup, where: b.status == "failed"))
  end

  test "reap fails a run that died and lifts its freeze and GC hold; a live run is kept", c do
    old = DateTime.add(DateTime.utc_now(), -600)
    old_ms = System.os_time(:millisecond) - 600_000

    row = fn status, started ->
      Repo.insert!(%Backup{
        id: Ket.ID.generate("bkp"),
        scope: "instance",
        org_id: c.a.id,
        source: "manual",
        status: status,
        destination: %{"kind" => "staging"},
        started_at: started,
        created_by: "test"
      })
    end

    dead = row.("running", old)
    path = Path.join(Ket.Storage.root(), c.keys.e1)
    File.touch!(path, System.os_time(:second) - 3_600)

    Repo.insert_all("storage_gc_holds", [%{holder: dead.id, held_at_ms: old_ms}])

    Repo.insert_all("storage_deferred_deletes", [
      %{key: c.keys.e1, deferred_at_ms: old_ms + 1_000}
    ])

    Repo.insert_all("analytics_freezes", [
      %{scope: "analytics", frozen_by: "backup:" <> dead.id, frozen_at_ms: old_ms}
    ])

    assert Backups.reap() == [dead.id]
    assert %{status: "failed", error: "the backup run stopped" <> _} = Repo.get!(Backup, dead.id)
    assert Repo.aggregate("storage_gc_holds", :count) == 0
    assert Repo.aggregate("storage_deferred_deletes", :count) == 0
    refute File.exists?(path)
    assert {:ok, nil} = Freeze.stored()

    # started recently, or its hold refreshed: alive
    live = row.("running", DateTime.utc_now())
    assert Backups.reap() == []
    assert %{status: "running"} = Repo.get!(Backup, live.id)

    # the partial unique index keeps one running row
    assert_raise Ecto.ConstraintError, fn -> row.("running", DateTime.utc_now()) end
  end
end
