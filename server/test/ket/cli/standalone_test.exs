defmodule Ket.CLI.StandaloneTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Ket.CLI.{Remote, Standalone}

  @moduletag :tmp_dir
  @io [tty: false, color: false, env: %{}, boot: []]

  defp run(argv) do
    me = self()

    err =
      capture_io(:stderr, fn ->
        out = capture_io(fn -> send(me, {:code, Standalone.run(argv, @io)}) end)
        send(me, {:out, out})
      end)

    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, err}
  end

  test "standalone?/1 and mode/1" do
    assert Standalone.standalone?(%{"__BURRITO" => "1"})
    refute Standalone.standalone?(%{})
    refute Standalone.standalone?(%{"__BURRITO" => ""})
    assert Standalone.mode([]) == :server
    assert Standalone.mode(["start"]) == :server
    assert Standalone.mode(["doctor", "--offline"]) == {:command, ["doctor", "--offline"]}
    assert Standalone.mode(["start", "x"]) == {:command, ["start", "x"]}
  end

  test "release commands map to the binary's own; Ket commands go to Ket.CLI" do
    assert {0, "", _} = run(["eval", "send(self(), :evaluated)"])
    assert_received :evaluated
    assert {1, _, err} = run(["eval", ~s(raise "boom")])
    assert err =~ "boom"
    assert {2, _, err} = run(["eval"])
    assert err =~ "usage: ket-server eval EXPR"
    assert {2, _, err} = run(["daemon"])
    assert err =~ "not available in the single-file binary"
    assert {1, _, err} = run(["pid"])
    assert err =~ "no cookie"
    assert {0, out, _} = run(["version"])
    assert out =~ ~r/^ket \d/
    assert {2, _, err} = run(["nope"])
    assert err =~ ~s(unknown command "nope")
  end

  test "standalone_env/2 fills the binary's defaults and keeps set vars" do
    env = %{"HOME" => "/home/a", "RELEASE_ROOT" => "/home/a/.local/share/.burrito/ket"}
    linux = Ket.Config.standalone_env(env, os: :linux, delegated?: true)

    assert linux["KET_DATA_DIR"] == "/home/a/.local/share/ket"
    assert linux["KET_PUBLIC_URL"] == "http://localhost:8080"
    assert linux["KET_WORKERD_BIN"] == "/home/a/.local/share/.burrito/ket/bin/workerd"
    assert linux["KET_ESBUILD_BIN"] == "/home/a/.local/share/.burrito/ket/bin/esbuild"
    assert linux["KET_TSC_BIN"] == "/home/a/.local/share/.burrito/ket/tsc/lib/tsc"
    assert linux["KET_SYMBOLIZER_BIN"] == "/home/a/.local/share/.burrito/ket/bin/ket-symbolizer"
    refute Map.has_key?(linux, "KET_WORKERD_MODE")

    no_cgroup = Ket.Config.standalone_env(env, os: :linux, delegated?: false)
    assert no_cgroup["KET_WORKERD_MODE"] == "nocgroup"
    assert no_cgroup["KET_SYMBOLIZER_MODE"] == "nocgroup"

    mac = Ket.Config.standalone_env(env, os: :darwin, delegated?: true)
    assert mac["KET_DATA_DIR"] == "/home/a/Library/Application Support/Ket"
    assert mac["KET_WORKERD_MODE"] == "nocgroup"

    xdg =
      Ket.Config.standalone_env(Map.put(env, "XDG_DATA_HOME", "/x"), os: :linux, delegated?: true)

    assert xdg["KET_DATA_DIR"] == "/x/ket"

    set = %{"KET_DATA_DIR" => "/srv/ket", "KET_WORKERD_MODE" => "process", "HOME" => "/h"}
    kept = Ket.Config.standalone_env(set, os: :darwin, delegated?: false)
    assert kept["KET_DATA_DIR"] == "/srv/ket"
    assert kept["KET_WORKERD_MODE"] == "process"
    refute Map.has_key?(kept, "KET_WORKERD_BIN")

    assert Ket.Config.standalone_env(%{}, os: :linux, delegated?: true)["KET_DATA_DIR"] == nil
  end

  test "the defaults parse as a config with the data dir under $HOME" do
    env =
      %{"HOME" => "/home/a", "KET_ANALYTICS_DB" => "duckdb"}
      |> Ket.Config.standalone_env(os: :linux, delegated?: false)

    assert {:ok, boot} = Ket.Config.from_env(env)
    assert boot[:app_db_url] == "file:/home/a/.local/share/ket/app.db"
    assert boot[:duckdb_path] == "/home/a/.local/share/ket/analytics.duckdb"
    assert boot[:workerd_mode] == :nocgroup
  end

  test "first_run/2 hints only when nothing is configured" do
    assert {:hint, text} = Ket.Config.first_run(%{"KET_DATA_DIR" => "/d"}, "/d")
    assert text =~ "KET_ANALYTICS_DB=duckdb"
    assert text =~ "under /d"
    assert Ket.Config.first_run(%{"KET_ANALYTICS_DB" => "duckdb"}, "/d") == :ok
    assert Ket.Config.first_run(%{"KET_CH_URL" => "http://ch:8123/ket"}, "/d") == :ok
    assert Ket.Config.first_run(%{"KET_APP_DB_URL" => "file:/a.db"}, "/d") == :ok
  end

  test "cookie/2: env first, else the data dir file, created with mode 0600", %{tmp_dir: dir} do
    assert Remote.cookie(%{"KET_ERLANG_COOKIE" => " c1 ", "RELEASE_COOKIE" => "c2"}) == "c1"
    assert Remote.cookie(%{"RELEASE_COOKIE" => "c2", "KET_DATA_DIR" => dir}) == "c2"
    assert Remote.cookie(%{}) == nil
    assert Remote.cookie(%{"KET_DATA_DIR" => dir}) == nil
    refute File.exists?(Path.join(dir, "COOKIE"))

    created = Remote.cookie(%{"KET_DATA_DIR" => dir}, create: true)
    assert created =~ ~r/\A[A-Z2-7]{52}\z/
    assert Remote.cookie(%{"KET_DATA_DIR" => dir}) == created
    assert Remote.cookie(%{"KET_DATA_DIR" => dir}, create: true) == created

    if match?({:unix, _}, :os.type()),
      do: assert(File.stat!(Path.join(dir, "COOKIE")).mode |> Bitwise.band(0o777) == 0o600)
  end

  test "cgroup_delegated?/2 needs cgroup v2 and a writable subtree", %{tmp_dir: dir} do
    refute Ket.Config.cgroup_delegated?(dir, "0::/svc\n")
    File.write!(Path.join(dir, "cgroup.controllers"), "cpu memory")
    refute Ket.Config.cgroup_delegated?(dir, "0::/svc\n")
    File.mkdir_p!(Path.join(dir, "svc"))
    File.write!(Path.join(dir, "svc/cgroup.subtree_control"), "")
    assert Ket.Config.cgroup_delegated?(dir, "0::/svc\n")
    refute Ket.Config.cgroup_delegated?(dir, "")
  end
end
