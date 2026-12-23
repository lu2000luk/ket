defmodule Ket.Backups.DrillTest do
  # The restore drill (08 §7, 13 §8.8, #124) in one process: an instance with flags, events and a deployed script is
  # backed up with `ket backup create` to a file and to Ket.Test.FakeS3 in its R2 and Hugging Face profiles, then
  # restored into an empty SQLite file and an empty DuckDB with new storage (cross-kind when the suite runs Postgres
  # or ClickHouse), and `Ket.Backups.Check` finds the same rows, event checksums, flag evaluations and deployments.
  # `scripts/backup-drill` runs the same steps over real containers.
  use Ket.AnalyticsCase, repo: true

  import ExUnit.CaptureIO

  alias Ket.{Actor, CLI, Ops, Tenancy}
  alias Ket.Analytics.{Freeze, Migrate}
  alias Ket.Backups.{Check, Restore, URL}
  alias Ket.Flags.Store, as: Flags
  alias Ket.Migrate.AppDB.Conn
  alias Ket.QueryFixture, as: Q
  alias Ket.Scripts.{Bundles, Hook, Store, Version}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.{BackupFixtures, FakeS3}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    fx = Q.setup_db()
    on_exit(fn -> Q.drop(fx) end)
    put_env(Ket.Backups, staging_dir: BackupFixtures.staging())
    put_env(Ket.Storage, root: Path.join(dir, "source"))
    put_env(Ket.ObjectStore, allow_hosts: ["localhost", "127.0.0.1"], retry_base_ms: 1)

    oban = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(oban, :testing, :manual)})

    on_exit(fn ->
      Ket.Maintenance.apply_state(%{instance: nil, envs: %{}})
      if Freeze.frozen?(), do: Freeze.unfreeze("test")
    end)

    side =
      case fx.backend do
        :duckdb -> Migrate.side(:duckdb, fx.w)
        :clickhouse -> Migrate.side(:clickhouse, Q.db_conn(fx), ch_url: "http://x/#{fx.db}")
      end

    Map.merge(fixture(fx), %{fx: fx, side: side, dir: dir})
  end

  defp put_env(key, value) do
    prev = Application.get_env(:ket, key)
    Application.put_env(:ket, key, value)

    on_exit(fn ->
      if prev, do: Application.put_env(:ket, key, prev), else: Application.delete_env(:ket, key)
    end)
  end

  defp fixture(fx) do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "dev", name: "D", kind: :development})

    member = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: member.id, role: "admin"})
    admin = %Actor{kind: :member, id: member.id, org_id: org.id}

    for {key, rule} <- [
          {"half", %{"expr" => "true", "rollout" => 50_000, "split" => [["on", 100_000]]}},
          {"italians", %{"expr" => ~s(geo.country == "IT"), "serve" => "on"}},
          {"grown-ups", %{"expr" => "user.props.age >= 40", "serve" => "on"}}
        ] do
      {:ok, _} = Flags.create(p.id, %{key: key, name: key, value_type: "boolean"}, admin)
      {:ok, _} = Flags.update(env.id, key, %{rules: [rule]}, admin)
      {:ok, _} = Flags.toggle(env.id, key, true, admin)
    end

    deploy(p, env, admin)
    uuid = env.id |> Ket.ID.decode() |> elem(1) |> elem(1) |> Ecto.UUID.cast!()

    Q.events(
      fx,
      for i <- 1..20 do
        {"u#{i}", i, "$pageview", "2026-03-01 10:00:#{10 + i}",
         env: uuid, path: "/#{i}", props: %{"plan" => "pro", "n" => i, "price" => 1.5}}
      end
    )

    %{env: env, uuid: uuid}
  end

  defp deploy(p, env, admin) do
    {:ok, script} =
      Store.create_script(%{
        project_id: p.id,
        slug: "welcome",
        name: "Welcome",
        runtime: :js,
        origin: :dashboard,
        created_by: admin.id
      })

    {:ok, source} = Bundles.put(:source, Bundles.encode_source(%{"index.ts" => "// v1\n"}, nil))
    {:ok, bundle} = Bundles.put(:bundle, ~s({"mainModule":"index.js","modules":{}}))
    hook = %{"id" => "events.trigger:signup", "options" => %{}}

    v =
      Repo.insert!(%Version{
        script_id: script.id,
        project_id: p.id,
        number: 1,
        status: :ready,
        api_version: "2026-11",
        compat_date: "2026-11-01",
        bundle_sha256: bundle,
        source_sha256: source,
        manifest: %{"hooks" => [hook], "capabilities" => %{}, "schedules" => []},
        deps: %{},
        created_by: admin.id
      })

    Repo.insert!(%Hook{
      script_version_id: v.id,
      hook_id: hook["id"],
      durable: false,
      timeout_ms: 50,
      priority: 100,
      options: %{}
    })

    {:ok, _} =
      Ops.run("scripts.deploy", admin, %{env_id: env.id, script_id: "welcome", version_id: v.id})
  end

  defp ket(argv, c, vars \\ %{}, side \\ nil) do
    me = self()

    io = [
      tty: false,
      color: false,
      env: vars,
      analytics: if(side == :none, do: nil, else: side || c.side)
    ]

    err =
      capture_io(:stderr, fn ->
        out = capture_io(fn -> send(me, {:code, CLI.run(argv, io)}) end)
        send(me, {:out, out})
      end)

    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, err}
  end

  # a new machine: an empty SQLite file, an empty DuckDB and an empty storage directory
  defp restore(c, file, name) do
    Application.put_env(:ket, Ket.Storage, root: Path.join(c.dir, name))
    to = Migrate.target(:duckdb, Ket.DuckDBFixture.start().duck)
    {:ok, app} = Conn.open("sqlite", "file:" <> Path.join(c.dir, name <> ".db"), create: true)
    Ket.Repo.impl().put_dynamic_repo(Ket.Repo.impl())
    on_exit(fn -> Conn.close(app) end)
    assert {:ok, report} = Restore.execute(file, %{mode: "empty"}, app: app, analytics: to)
    assert report["mismatches"] == []
    %{app: app, to: to}
  end

  # the target is SQLite whatever the suite's app DB is: the contexts' queries go to its repo meanwhile
  defp check(%{app: app, to: to}, expected) do
    prev = Ket.Repo.impl()
    :persistent_term.put({Ket.Repo, :impl}, app.repo)

    try do
      Check.report(to, app: app, now: expected["now"]) |> json()
    after
      :persistent_term.put({Ket.Repo, :impl}, prev)
    end
  end

  defp json(report), do: report |> Jason.encode!() |> Jason.decode!()

  # three backups and three whole restores: over a minute on a busy host
  @tag timeout: 300_000
  test "a file, an R2 and a Hugging Face backup restore cross-kind into the same instance", c do
    {0, out, _} = ket(["backup", "check", "--json"], c)
    expected = Jason.decode!(out)
    assert expected["problems"] == []
    assert %{"rows" => 20, "checksum" => <<_::binary>>} = expected["analytics"]["events"]
    assert %{"flags" => 3} = expected["flags"][c.env.id]

    assert %{"bundle" => true, "handlers" => ["events.trigger:signup"], "version" => 1} =
             expected["scripts"]["#{c.env.id}/welcome/stable"]

    creds = %{"KET_BACKUP_ACCESS_KEY_ID" => "AKTEST", "KET_BACKUP_SECRET_ACCESS_KEY" => "s"}
    [r2, hf] = for mode <- [:r2, :hf], do: FakeS3.start(mode: mode)
    on_exit(fn -> Enum.each([r2, hf], &FakeS3.stop/1) end)
    at = &URI.encode_www_form(&1.endpoint)

    for {name, to} <- [
          {"file", "file://" <> Path.join(c.dir, "out")},
          {"r2", "r2://acc/ket/drill.ketbak?endpoint=#{at.(r2)}"},
          {"hf", "hf://buckets/ns/ket/drill.ketbak?endpoint=#{at.(hf)}"}
        ] do
      Application.put_env(:ket, Ket.Storage, root: Path.join(c.dir, "source"))
      File.mkdir_p!(Path.join(c.dir, "out"))
      {0, _, _} = ket(["backup", "create", "--to", to, "--encrypt", "none"], c, creds)

      file =
        if name == "file" do
          assert [file] = Path.wildcard(Path.join(c.dir, "out/**/*.ketbak"))
          file
        else
          {:ok, s3, key} = URL.parse(to, creds)
          file = Path.join(c.dir, name <> ".ketbak")
          {:ok, _} = URL.download(s3, key, file)
          file
        end

      target = restore(c, file, name)
      actual = check(target, expected)
      assert Check.problems(actual) == [], name
      assert Check.compare(expected, actual) == [], name

      if name == "file", do: assert_noticed(c, target, expected)
    end
  end

  # what the drill is for: a restore that lost or changed something is seen
  defp assert_noticed(c, target, expected) do
    %{app: app, to: to} = target

    # a rule on a user property with another threshold (what is evaluated is its compiled form)
    where = "WHERE rules LIKE '%user.props.age >= 40%'"

    assert %{rows: [[rules]]} =
             Conn.query!(app, "SELECT rules FROM flag_env_states #{where}")

    assert rules =~ ",40]"
    Conn.query!(app, "UPDATE flag_env_states SET rules = replace(rules, ',40]', ',18]') #{where}")
    Ket.Repo.impl().put_dynamic_repo(Ket.Repo.impl())
    assert [changed] = Check.compare(expected, check(target, expected))
    assert changed =~ "flag evaluations of #{c.env.id}"

    Conn.query!(app, "UPDATE flag_env_states SET enabled = 0")
    File.rm_rf!(Path.join(c.dir, "file/script-bundles"))

    {:ok, _} =
      to.backend.query({"DELETE FROM events WHERE distinct_id = 'u3'", %{}},
        conn: to.conn,
        write: true
      )

    Ket.Repo.impl().put_dynamic_repo(Ket.Repo.impl())
    broken = check(target, expected)
    assert [problem] = Check.problems(broken)
    assert problem =~ "welcome/stable: its bundle is missing"
    found = Check.compare(expected, broken) |> Enum.join("\n")
    assert found =~ "analytics events"
    assert found =~ "flag evaluations of #{c.env.id}"
    assert found =~ "script #{c.env.id}/welcome/stable"
  end

  test "check --against: exit 3 with what differs, 2 for a file that is no report", c do
    report = Path.join(c.dir, "report.json")
    {0, out, _} = ket(["backup", "check", "--json"], c)
    File.write!(report, out)
    {0, out, _} = ket(["backup", "check", "--against", report], c)
    assert out =~ "nothing is missing against"

    Q.events(c.fx, [{"late", 99, "$pageview", "2026-03-02 10:00:00", env: c.uuid}])
    {3, out, err} = ket(["backup", "check", "--against", report], c)
    assert out <> err =~ "analytics events"
    {3, out, _} = ket(["backup", "check", "--against", report, "--json"], c)
    assert [_ | _] = Jason.decode!(out)["problems"]

    {0, out, _} = ket(["backup", "check", "--checksum-max", "1"], c)
    assert out =~ ~r/only counted, their values were not compared: .*events/

    {3, out, err} = ket(["backup", "check"], c, %{}, :none)
    assert out <> err =~ "analytics database did not open"

    File.write!(report, "{}")
    {2, _, err} = ket(["backup", "check", "--against", report], c)
    assert err =~ "not a report"
    {2, _, err} = ket(["backup", "check", "--against", report <> ".nope"], c)
    assert err =~ "no such file"
  end

  test "a secret sealed with a key this instance does not have is a problem", c do
    ok = Check.report(nil)
    assert Check.problems(ok) == []

    Repo.insert!(%Ket.Storage.DataKeys{
      env_id: c.env.id,
      kid: "dek_1",
      n: 1,
      wrapped_key: <<0>>,
      wrap_kid: "gone",
      state: :active
    })

    assert ["stored secrets need the encryption key gone" <> _] =
             Check.problems(Check.report(nil))
  end
end
