defmodule Ket.Krm.LocalTest do
  # #553 (26 §10, §20 "Self-monitor"): krm_self.* and krm_instance_settings.* Ops, Ket.Krm.Local with a fake KRM
  # escript (test/support/fixtures/krm/fake_krm.escript) that says hello over the local socket: enable, toggle off
  # and on, restart backoff, the crash cap, the --parent-watch exit; the real binary under :krm_binary. Not async:
  # one registered Ket.Krm.Local, the in-memory WAL.
  use Ket.RepoCase, async: false

  import Bitwise
  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, IngestWALMemory, Ops, Tenancy}
  alias Ket.Krm.{Config, IngestState, Local, Monitor, Self}
  alias Ket.Tenancy.{Member, Membership}

  @fake Path.expand("../../support/fixtures/krm/fake_krm.escript", __DIR__)

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, other} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "stg", name: "S", kind: :staging})

    actor = fn role ->
      m = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r1"}
    end

    # a short path: Unix socket paths are limited to about 100 bytes
    dir = Path.join(System.tmp_dir!(), "krm" <> Base.encode16(:crypto.strong_rand_bytes(4)))
    File.mkdir_p!(dir)
    bin = Path.join(dir, "fake-krm")
    File.cp!(@fake, bin)
    File.chmod!(bin, 0o755)
    on_exit(fn -> File.rm_rf(dir) end)

    IngestWALMemory.reset()
    IngestState.reset()

    %{
      org: org,
      env: env,
      other: other,
      owner: actor.("owner"),
      viewer: actor.("viewer"),
      dir: dir,
      bin: bin
    }
  end

  defp start_local(c, opts \\ []) do
    start_supervised!(
      {Local,
       Keyword.merge(
         [
           bin: c.bin,
           data_dir: c.dir,
           hostname: "Test_Host",
           supervisor: :muontrap,
           backoff_ms: [20, 40],
           crash_cap: 3,
           crash_window_ms: 60_000,
           report_ms: :infinity
         ],
         opts
       )}
    )

    # the startup apply (settings off) has run once this answers
    Local.status()
  end

  defp run(name, actor, c, params \\ %{}),
    do: Ops.run(name, actor, Map.put(params, "org_id", c.org.id))

  defp node_view(view), do: Enum.find(view.nodes, &(&1.node == to_string(node())))

  defp file(c, name), do: Path.join(c.dir, name)

  defp lines(c, name) do
    case File.read(file(c, name)) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      _ -> 0
    end
  end

  # polls `fun` until it returns a truthy value (KRM is another OS process)
  defp eventually(fun, ms \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    case fun.() do
      v when v not in [nil, false] ->
        v

      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk("condition not met in time")
        else
          Process.sleep(20)
          poll(fun, deadline)
        end
    end
  end

  defp self_monitor!(env_id),
    do: Repo.one!(from(m in Monitor, where: m.env_id == ^env_id and m.self == true))

  @tag :escript
  test "enable: the monitor ket@<host>, the bootstrap and the fake's hello over the local socket; off and on",
       c do
    start_local(c)

    {:ok, view} = run("krm_self.enable", c.owner, c)
    n = node_view(view)
    assert view.enabled and view.effective_env_id == c.env.id
    assert n.state == "running" and n.monitor == "ket@test_host" and n.env_id == c.env.id
    assert is_integer(n.os_pid) and n.supervisor == "muontrap"

    sock = n.socket
    assert (File.stat!(sock).mode &&& 0o777) == 0o600
    toml = File.read!(file(c, "krm/krm.toml"))
    assert toml =~ ~s(endpoint = "unix://#{sock}")
    assert toml =~ ~s(name = "ket@test_host")

    hello =
      eventually(fn ->
        File.read(file(c, "hello")) |> then(&(elem(&1, 0) == :ok && elem(&1, 1)))
      end)

    assert hello =~ "HTTP/1.1 200"
    assert {:ok, [args]} = :file.consult(String.to_charlist(file(c, "args")))
    assert ~c"--parent-watch" in args and ~c"run" in args

    m = self_monitor!(c.env.id)
    assert hello =~ m.id

    assert m.name == "ket@test_host" and m.agent_version == "0.0.0-fake" and
             m.hostname == "fake-host"

    assert m.state == "online"
    {:ok, profile} = Ket.Krm.get_profile(%{env_id: c.env.id}, "ket-self")
    assert m.profile_ids == [profile.id]

    # Ket's own processes are watched, and the profile is a config the agent accepts
    assert ["beam.smp", "workerd", "ket-symbolizer"] =
             for(
               w <- profile.config["collectors"]["process_watch"]["watches"],
               do: w["match"]["name"]
             )

    assert Config.check(Config.resolve([{"p", profile.config}]).config) == []

    # the config stays editable through the normal Ops
    {:ok, _} =
      Ops.run("krm_config.update", c.owner, %{
        "env_id" => c.env.id,
        "monitor" => m.name,
        "patch" => %{"flush_interval" => "30s"}
      })

    {:ok, view} = run("krm_self.disable", c.owner, c)
    assert %{state: "off", socket: nil, enabled: false} = node_view(view)
    refute File.exists?(sock)
    m = Repo.get!(Monitor, m.id)
    assert m.enabled == false and m.state == "disabled"

    {:ok, view} = run("krm_self.enable", c.owner, c)
    assert node_view(view).state == "running"
    eventually(fn -> lines(c, "starts") == 2 end)
    assert Repo.get!(Monitor, m.id).enabled
    # still one self-monitor in the env
    assert [_] = Repo.all(from(x in Monitor, where: x.env_id == ^c.env.id))

    {:ok, get} = run("krm_self.get", c.owner, c)
    assert node_view(get).state == "running"

    assert {:error, %{code: :forbidden}} = run("krm_self.get", c.viewer, c)
    assert {:error, %{code: :forbidden}} = run("krm_self.enable", c.viewer, c)
  end

  @tag :escript
  test "an exit restarts KRM after the backoff", c do
    File.write!(file(c, "mode"), "crash")
    start_local(c, backoff_ms: [60_000], crash_cap: 5)

    {:ok, _} = run("krm_self.enable", c.owner, c)
    status = eventually(fn -> (s = Local.status()).state == "backoff" && s end)
    assert status.restarts == 1 and status.reason =~ "restarting in 60000 ms"
    assert lines(c, "starts") == 1
  end

  @tag :escript
  test "five exits (three here) in the window stop the restarts until enabled again", c do
    File.write!(file(c, "mode"), "crash")
    start_local(c)

    {:ok, _} = run("krm_self.enable", c.owner, c)
    status = eventually(fn -> (s = Local.status()).state == "crashed" && s end)
    assert status.restarts == 3 and lines(c, "starts") == 3
    assert status.reason =~ "enable the self-monitor again"

    m = self_monitor!(c.env.id)
    assert m.state == "degraded" and m.state_reason =~ "exited 3 times"

    # another change does not restart it; enabling again does
    {:ok, _} = run("krm_instance_settings.update", c.owner, c, %{"public_downloads" => false})
    assert Local.status().state == "crashed"

    File.rm!(file(c, "mode"))
    {:ok, view} = run("krm_self.enable", c.owner, c)
    assert node_view(view).state == "running"
    eventually(fn -> File.exists?(file(c, "hello")) end)
  end

  @tag :escript
  test "--parent-watch: KRM under a Port exits when its stdin closes", c do
    start_local(c, supervisor: :port)

    {:ok, view} = run("krm_self.enable", c.owner, c)
    assert %{state: "running", supervisor: "port"} = node_view(view)
    eventually(fn -> File.exists?(file(c, "hello")) end)

    {:ok, _} = run("krm_self.disable", c.owner, c)
    eventually(fn -> File.exists?(file(c, "parent_watch_exit")) end)
    assert Local.status().state == "off"
  end

  test "without a binary the node reports no_binary and still writes Ket's internals", c do
    start_local(c, bin: Path.join(c.dir, "missing"), report_ms: 50)

    {:ok, view} = run("krm_self.enable", c.owner, c)
    assert %{state: "no_binary", reason: reason} = node_view(view)
    assert reason =~ "KET_KRM_BIN"

    eventually(fn -> Local.status().reported_at end)
    m = self_monitor!(c.env.id)

    names =
      for {_env, entries} <- IngestWALMemory.appended(),
          {:krm_sample, %{monitor_id: mid, metric: name}} <- entries,
          mid == elem(Ket.ID.decode(m.id, "krm"), 1),
          do: name

    assert "beam.memory" in names and "beam.run_queue" in names
    assert Enum.any?(names, &String.starts_with?(&1, "ket.app_db."))
  end

  test "a KET_KRM_SOCKET parent keeps its mode; a non-socket file at the path is refused, not removed",
       c do
    pub = Path.join(c.dir, "pub")
    File.mkdir_p!(pub)
    File.chmod!(pub, 0o755)
    sock = Path.join(pub, "k.sock")
    start_local(c, bin: Path.join(c.dir, "missing"), socket: sock)

    {:ok, view} = run("krm_self.enable", c.owner, c)
    assert node_view(view).socket == sock
    assert (File.stat!(sock).mode &&& 0o777) == 0o600
    assert (File.stat!(pub).mode &&& 0o777) == 0o755
    # the temporary bind directory is gone
    assert File.ls!(pub) == ["k.sock"]

    {:ok, _} = run("krm_self.disable", c.owner, c)
    File.write!(sock, "keep")

    {:ok, view} = run("krm_self.enable", c.owner, c)
    assert %{state: "error", reason: reason, socket: nil} = node_view(view)
    assert reason =~ "not a socket"
    assert File.read!(sock) == "keep"
  end

  test "the self-report stops writing once an admin disables the monitor", c do
    start_local(c, bin: Path.join(c.dir, "missing"), report_ms: 50)
    {:ok, _} = run("krm_self.enable", c.owner, c)
    eventually(fn -> Local.status().reported_at end)

    {:ok, _} = Ket.Krm.set_enabled(self_monitor!(c.env.id), false)
    eventually(fn -> Local.status().state == "error" end)
    assert Local.status().reason =~ "disabled"

    IngestWALMemory.reset()
    at = Local.status().reported_at
    # two more report periods: nothing written, no new report
    Process.sleep(150)
    assert IngestWALMemory.appended() == []
    assert Local.status().reported_at == at
  end

  test "instance settings and node overrides: the environment moves, unknown nodes and envs are refused",
       c do
    start_local(c, bin: Path.join(c.dir, "missing"))

    {:ok, s} = run("krm_instance_settings.get", c.owner, c)
    assert s.public_downloads and s.self_env_id == nil and s.krm_socket =~ "krm.sock"

    {:ok, _} = run("krm_self.enable", c.owner, c)
    first = self_monitor!(c.env.id)

    {:ok, s} =
      run("krm_instance_settings.update", c.owner, c, %{
        "public_downloads" => false,
        "self_env_id" => c.other.id
      })

    assert s.public_downloads == false and s.self_env_id == c.other.id
    moved = self_monitor!(c.other.id)
    assert moved.name == first.name and moved.enabled
    assert Repo.get!(Monitor, first.id).state == "disabled"
    assert Local.status().env_id == c.other.id

    {:ok, s} = run("krm_instance_settings.update", c.owner, c, %{"self_env_id" => nil})
    assert s.self_env_id == nil and Local.status().env_id == c.env.id

    # a per-node override wins over the instance toggle
    me = to_string(node())
    {:ok, view} = run("krm_self.disable", c.owner, c, %{"node" => me})
    assert view.enabled and view.node_overrides == %{me => false}
    assert node_view(view).state == "off"

    {:ok, view} = run("krm_self.enable", c.owner, c, %{"node" => me})
    assert view.node_overrides == %{me => true} and node_view(view).enabled

    assert {:error, %{code: :not_found}} =
             run("krm_self.enable", c.owner, c, %{"node" => "ket@nowhere"})

    {:ok, org2} = Tenancy.create_org(%{slug: "other", name: "Other"})
    {:ok, prj2} = Tenancy.create_project(%{org_id: org2.id, slug: "x", name: "X"})

    {:ok, foreign} =
      Tenancy.create_environment(%{project_id: prj2.id, slug: "p", name: "P", kind: :production})

    assert {:error, %{code: :not_found}} =
             run("krm_self.enable", c.owner, c, %{"env_id" => foreign.id})
  end

  test "requests on the local socket act as the self-monitor without a token", c do
    {:ok, m} = Self.ensure_monitor(c.env, "ket@sock-test")
    auth = Local.auth(m)

    conn =
      Plug.Test.conn(
        :post,
        "/krm/v1/hello",
        Jason.encode!(%{"agent_version" => "1.2.3", "os" => "linux"})
      )
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> KetWeb.Krm.Local.call(KetWeb.Krm.Local.init(auth))

    assert conn.status == 200
    assert %{"monitor_id" => id, "name" => "ket@sock-test"} = Jason.decode!(conn.resp_body)
    assert id == m.id
    assert Repo.get!(Monitor, m.id).agent_version == "1.2.3"

    conn = Plug.Test.conn(:get, "/other") |> KetWeb.Krm.Local.call(auth)
    assert conn.status == 404
  end

  test "self-monitor names follow the monitor name rule" do
    assert Self.monitor_name("Web-1.Example.COM") == "ket@web-1.example.com"
    assert Self.monitor_name("ip_10 0 0 4") == "ket@ip_10-0-0-4"

    assert Regex.match?(
             Monitor.name_format(),
             Self.monitor_name(String.duplicate("a", 300))
           )
  end

  # the real agent (cargo build in packages/krm) through the local socket: hello, config, samples
  @tag :krm_binary
  test "the real KRM binary reports through the socket", c do
    bin =
      System.get_env("KET_TEST_KRM_BIN") ||
        Path.expand("../../../../packages/krm/target/debug/krm", __DIR__)

    start_local(c, bin: bin, backoff_ms: [1_000])
    {:ok, view} = run("krm_self.enable", c.owner, c)
    assert node_view(view).state == "running"

    m = eventually(fn -> (m = self_monitor!(c.env.id)).agent_version && m end, 30_000)
    assert m.state in ["online", "degraded"]
    {:ok, mid} = Ket.ID.decode(m.id, "krm")

    eventually(
      fn ->
        names =
          for {_env, entries} <- IngestWALMemory.appended(),
              {:krm_sample, %{monitor_id: ^mid, metric: name}} <- entries,
              do: name

        Enum.any?(names, &String.starts_with?(&1, "system."))
      end,
      60_000
    )
  end

  test "the krm-host compose override shares the host PID namespace and mounts the host read-only" do
    path = Path.expand("../../../../deploy/compose/krm-host.yml", __DIR__)
    %{"services" => %{"ket" => ket}} = YamlElixir.read_from_file!(path)
    assert ket["pid"] == "host"
    assert ket["environment"]["KRM_HOST_ROOT"] == "/host"
    assert Enum.all?(ket["volumes"], &String.contains?(&1, ":ro"))
    assert "/proc:/host/proc:ro" in ket["volumes"]
  end
end
