defmodule Ket.CLITest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Ket.Analytics.CH, as: AnalyticsCH
  alias Ket.Analytics.CH.Migrator
  alias Ket.CLI
  alias Ket.CLI.{Doctor, Migrate, Remote}

  @io [tty: false, color: false]

  defp run(argv, opts \\ [], input \\ "") do
    me = self()

    err =
      capture_io(:stderr, fn ->
        out = capture_io(input, fn -> send(me, {:code, CLI.run(argv, @io ++ opts)}) end)
        send(me, {:out, out})
      end)

    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, err}
  end

  test "help lists every command; help <cmd> and usage errors" do
    {0, out, _} = run(["help"])

    for cmd <- ~w(migrate schema doctor secrets admin analytics setup version),
        do: assert(out =~ "  #{cmd} ")

    assert {0, ^out, _} = run([])
    {0, out, _} = run(["help", "doctor"])
    assert out =~ "ket doctor [--offline] [--json]"
    {0, out, _} = run(["help", "migrate"])
    assert out =~ "clickhouse | duckdb | doris"

    assert {2, _, err} = run(["nope"])
    assert err =~ ~s(unknown command "nope")
    assert {2, _, err} = run(["remote"])
    assert err =~ "release command"
  end

  test "version and setup need no config" do
    {0, out, _} = run(["version"], config_error: "KET_SECRET_KEY_BASE: required")
    assert out =~ ~r/^ket \d+\.\d+\.\d+/
    {0, out, _} = run(["setup"], config_error: "x")
    assert out =~ "ket-setup"
  end

  test "commands that need the config report its error and exit 1" do
    for argv <- [["schema", "status"], ["admin", "create", "a@b.co"], ["analytics", "status"]] do
      assert {1, _, err} =
               run(argv,
                 config_error: "KET_SECRET_KEY_BASE: required in production, but it is not set"
               )

      assert err =~ "invalid configuration: KET_SECRET_KEY_BASE: required"
    end

    assert {2, _, err} = run(["schema", "sideways"], boot: [roles: []])
    assert err =~ "usage: ket schema up | status"
  end

  describe "migrate arguments (11 §10.1)" do
    test "kinds, family and flags" do
      assert {:ok, %{from: "clickhouse", to: "duckdb", family: :analytics, opts: opts}} =
               Migrate.parse(
                 ~w(clickhouse duckdb --tables events,persons --batch-rows 10 --yes --json)
               )

      assert opts[:tables] == ["events", "persons"]
      assert {opts[:batch_rows], opts[:yes], opts[:json]} == {10, true, true}

      assert {:ok, %{family: :app_db}} =
               Migrate.parse(~w(sqlite postgres --to-url postgres://h/k))

      assert {:ok, %{from: "doris", to: "doris"}} = Migrate.parse(~w(doris doris))

      assert {:error, "unknown source kind (one of " <> _} = Migrate.parse(~w(mysql postgres))
      assert {:error, msg} = Migrate.parse(~w(sqlite postgres://u:pw-secret@h/d))
      assert msg =~ "unknown target kind"
      refute msg =~ "pw-secret"

      assert {:error, "clickhouse and sqlite are not the same family" <> _} =
               Migrate.parse(~w(clickhouse sqlite))

      assert {:error, "--resume and --restart" <> _} =
               Migrate.parse(~w(sqlite turso --resume --restart))

      assert {:error, "--batch-rows must be at least 1"} =
               Migrate.parse(~w(sqlite turso --batch-rows 0))

      assert {:error, "unknown or invalid flag --bogus"} = Migrate.parse(~w(sqlite turso --bogus))
      assert {:error, "expected <from> and <to>"} = Migrate.parse(~w(sqlite))
    end

    test "a usage error exits 2 with the usage; a valid plan goes to the configured engine" do
      assert {2, _, err} = run(~w(migrate clickhouse sqlite))
      assert err =~ "not the same family"
      assert err =~ "usage: ket migrate"

      Application.put_env(:ket, :migrate_engine, __MODULE__.Engine)
      on_exit(fn -> Application.delete_env(:ket, :migrate_engine) end)
      assert {7, out, _} = run(~w(migrate clickhouse duckdb --yes))
      assert out =~ "engine clickhouse->duckdb analytics yes=true"
    end
  end

  defmodule Engine do
    def run(%{from: f, to: t, family: fam, opts: o}, _cli) do
      IO.puts("engine #{f}->#{t} #{fam} yes=#{o[:yes]}")
      7
    end
  end

  describe "secrets (KET_SECRETS_DIR)" do
    @describetag :tmp_dir

    test "put from stdin, list names only, rm; the boot config reads them back", %{tmp_dir: dir} do
      env = %{"KET_SECRETS_DIR" => dir}
      assert {0, out, _} = run(~w(secrets put KET_CH_PASSWORD), [env: env], "hunter2-pass\n")
      assert out =~ "KET_CH_PASSWORD written"
      refute out =~ "hunter2"
      assert File.read!(Path.join(dir, "KET_CH_PASSWORD")) == "hunter2-pass"
      assert %File.Stat{mode: mode} = File.stat!(Path.join(dir, "KET_CH_PASSWORD"))
      assert Bitwise.band(mode, 0o777) == 0o600

      File.write!(Path.join(dir, "README"), "not a secret")
      {0, out, _} = run(~w(secrets list), env: Map.put(env, "KET_CH_PASSWORD", "from-env"))
      assert out == "KET_CH_PASSWORD  (overridden by the env var)\n"

      assert {:ok, %{"KET_CH_PASSWORD" => "hunter2-pass"}} = Ket.Config.with_secrets_dir(env)

      assert {1, _, err} = run(~w(secrets rm KET_CH_PASSWORD), env: env)
      assert err =~ "not confirmed"
      assert err =~ "--yes"
      assert {0, _, _} = run(~w(secrets rm KET_CH_PASSWORD --yes), env: env)
      assert {1, _, err} = run(~w(secrets rm KET_CH_PASSWORD --yes), env: env)
      assert err =~ "is not in"
      {0, "", _} = run(~w(secrets list), env: env)
    end

    test "bad names, empty values, no dir and bad usage", %{tmp_dir: dir} do
      env = %{"KET_SECRETS_DIR" => dir}
      assert {2, _, err} = run(~w(secrets put ../etc/passwd), env: env)
      assert err =~ "secret names are KET_ vars"
      assert {2, _, _} = run(~w(secrets put lower_case), env: env)
      assert {1, _, err} = run(~w(secrets put KET_X), [env: env], "")
      assert err =~ "nothing written"
      assert File.ls!(dir) == []
      assert {1, _, err} = run(~w(secrets list), env: %{})
      assert err =~ "KET_SECRETS_DIR is not set"
      assert {2, _, _} = run(~w(secrets put), env: env)
    end

    test "a failed write leaves no partial temp file", %{tmp_dir: dir} do
      # the target is a non-empty directory, so the final rename fails
      File.mkdir_p!(Path.join([dir, "KET_X", "sub"]))
      assert {1, _, _} = run(~w(secrets put KET_X), [env: %{"KET_SECRETS_DIR" => dir}], "v\n")
      assert File.ls!(dir) == ["KET_X"]
    end
  end

  test "a missing CH database or table counts as all migrations pending, not unreachable" do
    assert AnalyticsCH.missing_schema?(%Ch.Error{code: 81, message: "UNKNOWN_DATABASE"})
    assert AnalyticsCH.missing_schema?(%Ch.Error{code: 60, message: "UNKNOWN_TABLE"})

    refute AnalyticsCH.missing_schema?(%Ch.Error{
             code: 516,
             message: "AUTHENTICATION_FAILED"
           })

    refute AnalyticsCH.missing_schema?(%Mint.TransportError{reason: :econnrefused})
    assert [_ | _] = versions = Migrator.versions()
    assert versions == Enum.sort(versions)
  end

  describe "doctor" do
    @describetag :tmp_dir

    test "--offline runs the host checks only", %{tmp_dir: dir} do
      {:ok, boot} =
        Ket.Config.from_env(%{
          "KET_DATA_DIR" => dir,
          "KET_WORKERD_MODE" => "nocgroup",
          "KET_SYMBOLIZER_MODE" => "nocgroup",
          "KET_ROLES" => "query"
        })

      {code, out, _} = run(~w(doctor --offline), boot: boot)
      assert code == 0, out
      assert out =~ "✔ config: parsed"
      assert out =~ "✔ preflight"
      assert out =~ "disk KET_DATA_DIR"
      assert out =~ "✔ cgroups: not needed"
      assert out =~ "ℹ online checks: skipped (--offline)"
      assert out =~ ~r/\d+ checks, 0 errors/

      {0, json, _} = run(~w(doctor --offline --json), boot: boot)
      assert [%{"check" => "config", "status" => "ok"} | _] = JSON.decode!(String.trim(json))
    end

    test "a config error is the first and only check" do
      assert {1, _, err} = run(~w(doctor), config_error: "KET_CH_URL: expected a URL")
      assert err =~ "✖ config: KET_CH_URL: expected a URL"
    end

    test "check parsers" do
      limits =
        "Limit                     Soft Limit           Hard Limit           Units\nMax open files            1024                 1048576              files\n"

      assert {"open files", :warn, "soft limit 1024 is below 65536" <> _} = Doctor.nofile(limits)
      assert {_, :ok, _} = Doctor.nofile(String.replace(limits, "1024 ", "1048576 "))
      assert {_, :info, _} = Doctor.nofile(nil)

      df =
        "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/sda1 100000000 1 #{3 * 1024 * 1024} 1% /\n"

      assert {"disk KET_DATA_DIR", :warn, "3.0 GiB free at /d"} =
               Doctor.disk_free("KET_DATA_DIR", "/d", df)

      assert {_, :error, _} =
               Doctor.disk_free("V", "/d", String.replace(df, "#{3 * 1024 * 1024}", "1000"))

      assert {_, :warn, "cannot read" <> _} = Doctor.disk_free("V", "/d", "garbage")

      assert {"clock skew", :ok, _} = Doctor.skew_check(10, 60_000)
      assert {_, :warn, _} = Doctor.skew_check(5_000, 60_000)
      assert {_, :error, _} = Doctor.skew_check(70_000, 60_000)
    end

    test "cgroup delegation", %{tmp_dir: dir} do
      boot = [workerd_mode: :process, symbolizer_mode: :nocgroup]
      assert {_, :warn, "no cgroup v2" <> _} = Doctor.cgroups(boot, dir, "0::/ket\n")
      File.write!(Path.join(dir, "cgroup.controllers"), "cpu memory pids")
      assert {_, :warn, "this process cannot write" <> _} = Doctor.cgroups(boot, dir, "0::/ket\n")
      File.mkdir_p!(Path.join(dir, "ket"))
      File.write!(Path.join(dir, "ket/cgroup.subtree_control"), "")
      assert {_, :ok, _} = Doctor.cgroups(boot, dir, "0::/ket\n")
    end
  end

  test "remote target node from the release env" do
    assert Remote.target(%{}, "box.example.com") == :ket@box
    assert Remote.target(%{"RELEASE_NODE" => "api"}, "box.example.com") == :api@box

    assert Remote.target(
             %{"RELEASE_NODE" => "api", "RELEASE_DISTRIBUTION" => "name"},
             "box.example.com"
           ) == :"api@box.example.com"

    assert Remote.target(%{"RELEASE_NODE" => "ket@10.0.0.2"}, "box") == :"ket@10.0.0.2"
  end
end
