# S5-S7 harness: workerd under MuonTrap (cgroup v2), a Bandit bridge on a Unix socket, a watchdog.
# Pieces are written to be lifted into Ket.Scripts.Runtime.{Proc,Watchdog} and KetWeb.Bridge (roadmap #46/#47).
# Run through server/bench/s5_s7/run.sh (see docs/spikes/S5-S7.md).

defmodule S57.Cgroup do
  @moduledoc "Makes /sys/fs/cgroup/<base> a delegated subtree MuonTrap can create cgroups under (what the image entrypoint does in prod)."
  @root "/sys/fs/cgroup"
  @ctrl "+memory +cpu +pids"

  def delegate!(base) do
    # Docker mounts cgroup2 read-only unless --privileged; remount needs CAP_SYS_ADMIN (a prod entrypoint does this once).
    if File.touch(Path.join(@root, "cgroup.procs")) != :ok,
      do: {_, 0} = System.cmd("mount", ["-o", "remount,rw", @root])

    # cgroup v2 "no internal processes": controllers can only be enabled for children once this cgroup holds no processes.
    File.mkdir_p!(Path.join(@root, "init"))

    for pid <- @root |> Path.join("cgroup.procs") |> File.read!() |> String.split(),
        do: File.write(Path.join(@root, "init/cgroup.procs"), pid)

    File.write!(Path.join(@root, "cgroup.subtree_control"), @ctrl)

    base
    |> Path.split()
    |> Enum.reduce(@root, fn seg, dir ->
      File.mkdir_p!(Path.join(dir, seg))
      File.write!(Path.join(dir, "cgroup.subtree_control"), @ctrl)
      Path.join(dir, seg)
    end)
  end

  def read(path, file), do: path |> Path.join(file) |> File.read!() |> String.trim()
end

defmodule S57.Bridge do
  @moduledoc "workerd -> Elixir: HTTP/1.1 over a Unix socket (03 R5). Echoes the body and the ket-invocation header."
  @behaviour Plug

  def start(path) do
    File.rm(path)
    Bandit.start_link(plug: __MODULE__, ip: {:local, path}, port: 0, startup_log: false)
  end

  @impl true
  def init(o), do: o

  @impl true
  def call(%{method: "POST", path_info: ["bridge", "v1", "echo"]} = conn, _) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    inv = conn |> Plug.Conn.get_req_header("ket-invocation") |> List.first()

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(%{inv: inv, echo: Jason.decode!(body)}))
  end

  def call(conn, _), do: Plug.Conn.send_resp(conn, 404, "not found")
end

defmodule S57.Client do
  @moduledoc "Elixir -> workerd: HTTP/1.1 keep-alive over the process's Unix socket (Finch pool, 03 R4)."

  def get(sock, path, timeout), do: req(sock, :get, path, [], nil, timeout)

  def invoke(sock, key, code, args, timeout) do
    body = Jason.encode!(%{code: code, args: args})

    hdr = [
      {"ket-version-key", key},
      {"ket-invocation", "inv_#{System.unique_integer([:positive])}"}
    ]

    req(sock, :post, "/invoke", hdr, body, timeout)
  end

  def req(sock, method, path, headers, body, timeout) do
    r = Finch.build(method, "http://wd" <> path, headers, body, unix_socket: sock)

    case Finch.request(r, S57.Finch, receive_timeout: timeout, pool_timeout: timeout) do
      {:ok, %{body: b}} -> {:ok, Jason.decode!(b)}
      {:error, e} -> {:error, e}
    end
  end
end

defmodule S57.Proc do
  @moduledoc """
  One workerd process: MuonTrap.Daemon in its own cgroup, restarted when it dies.
  The subscriber gets `{:proc, :ready, ms}` (daemon start -> /health answers with the new boot nonce)
  and `{:proc, :down, reason}`.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  def kill(p), do: GenServer.cast(p, :kill)
  def info(p), do: GenServer.call(p, :info)

  @doc "Block (in the subscriber) until the next ready message; returns its boot time in ms."
  def await_ready(timeout \\ 10_000) do
    receive do
      {:proc, :ready, ms} -> ms
    after
      timeout -> exit(:await_ready_timeout)
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    dir = Keyword.fetch!(opts, :dir)

    st = %{
      dir: dir,
      sock: Path.join(dir, "wd.sock"),
      bridge: Keyword.fetch!(opts, :bridge),
      bin: System.get_env("KET_WORKERD_BIN", "/opt/workerd/bin/workerd"),
      cgroup_base: Keyword.get(opts, :cgroup_base, "ket/wd"),
      memory_max: Keyword.get(opts, :memory_max, 1024 * 1024 * 1024),
      sub: Keyword.fetch!(opts, :subscriber),
      daemon: nil,
      boot: nil,
      status: :starting,
      t0: nil
    }

    {:ok, spawn_daemon(st)}
  end

  @impl true
  def handle_call(:info, _, st), do: {:reply, Map.take(st, [:status, :boot, :sock, :daemon]), st}

  @impl true
  def handle_cast(:kill, %{daemon: d} = st) when is_pid(d) do
    # Daemon stop = MuonTrap kills every process in the cgroup, then removes it; the :EXIT below restarts.
    GenServer.stop(d, :shutdown)
    {:noreply, st}
  end

  def handle_cast(:kill, st), do: {:noreply, st}

  @impl true
  def handle_info({:ready, boot}, %{boot: boot} = st) do
    send(st.sub, {:proc, :ready, ms_since(st.t0)})
    {:noreply, %{st | status: :ready}}
  end

  # The daemon exits when workerd dies (kill, OOM, crash); restart at once (backoff is #47's job).
  def handle_info({:EXIT, d, reason}, %{daemon: d} = st) do
    send(st.sub, {:proc, :down, reason})
    {:noreply, spawn_daemon(%{st | daemon: nil, status: :dead})}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp spawn_daemon(st) do
    boot = Base.encode16(:crypto.strong_rand_bytes(4))
    File.rm(st.sock)
    File.cp!(Path.join(__DIR__, "host.js"), Path.join(st.dir, "host.js"))
    conf = Path.join(st.dir, "wd.capnp")
    File.write!(conf, config(st.sock, st.bridge, boot))

    {:ok, d} =
      MuonTrap.Daemon.start_link(st.bin, ["serve", conf, "--experimental"],
        cd: st.dir,
        cgroup_base: st.cgroup_base,
        cgroup: %{
          memory_max: st.memory_max,
          memory_oom_group: true,
          cpu_max: {200_000, 100_000},
          pids_max: 64
        },
        stderr_to_stdout: true,
        log_output: :warning,
        log_prefix: "workerd: "
      )

    parent = self()
    Task.start_link(fn -> poll_ready(st.sock, boot, parent) end)
    %{st | daemon: d, boot: boot, status: :starting, t0: System.monotonic_time()}
  end

  defp poll_ready(sock, boot, parent) do
    case S57.Client.get(sock, "/health", 200) do
      {:ok, %{"boot" => ^boot}} ->
        send(parent, {:ready, boot})

      _ ->
        Process.sleep(2)
        poll_ready(sock, boot, parent)
    end
  end

  defp ms_since(t0),
    do: System.convert_time_unit(System.monotonic_time() - t0, :native, :microsecond) / 1000

  defp config(sock, bridge, boot) do
    """
    using Workerd = import "/workerd/workerd.capnp";
    const config :Workerd.Config = (
      services = [
        ( name = "host",
          worker = (
            modules = [ (name = "host.js", esModule = embed "host.js") ],
            compatibilityDate = "2026-11-01",
            bindings = [
              (name = "LOADER", workerLoader = (id = "versions")),
              (name = "BRIDGE", service = "bridge"),
              (name = "BOOT", json = "\\"#{boot}\\"")
            ],
            globalOutbound = "deny-all" ) ),
        ( name = "bridge", external = ( address = "unix:#{bridge}", http = () ) ),
        ( name = "deny-all", network = ( allow = [], deny = ["0.0.0.0/0", "::/0"] ) )
      ],
      sockets = [ ( name = "invoke", address = "unix:#{sock}", http = (), service = "host" ) ]
    );
    """
  end
end

defmodule S57.Watchdog do
  @moduledoc """
  Runaway detection (03 §3.4, reduced to one in-flight call): an invocation overdue by deadline + 100 ms whose
  process then fails a 500 ms health ping is killed via the cgroup. Returns `{:ok, reply}` or `{:killed, ms}`
  where ms is invoke start -> kill issued and the cgroup gone.
  """
  def invoke(proc, key, code, args, deadline_ms) do
    sock = S57.Proc.info(proc).sock
    t0 = System.monotonic_time()
    task = Task.async(fn -> S57.Client.invoke(sock, key, code, args, 60_000) end)

    case Task.yield(task, deadline_ms + 100) do
      {:ok, res} ->
        res

      nil ->
        case S57.Client.get(sock, "/health", 500) do
          {:ok, _} ->
            Task.await(task, 60_000)

          {:error, _} ->
            S57.Proc.kill(proc)
            Task.shutdown(task, :brutal_kill)
            {:killed, ms(t0)}
        end
    end
  end

  def ms(t0),
    do: System.convert_time_unit(System.monotonic_time() - t0, :native, :microsecond) / 1000
end

defmodule S57 do
  @moduledoc false
  def stats(xs) do
    s = Enum.sort(xs)
    n = length(s)
    q = fn p -> Enum.at(s, min(n - 1, floor(p * n))) end
    %{n: n, p50: q.(0.5), p99: q.(0.99), max: List.last(s)}
  end

  @doc "Starts Finch, the bridge and one workerd; blocks until it is ready. Returns {proc, cgroup_base_path, dir}."
  def boot(opts \\ []) do
    for app <- [:finch, :bandit, :muontrap], do: {:ok, _} = Application.ensure_all_started(app)
    {:ok, _} = Finch.start_link(name: S57.Finch, pools: %{default: [size: 256]})
    base = S57.Cgroup.delegate!("ket/wd")
    dir = Path.join(System.tmp_dir!(), "s57_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    bridge = Path.join(dir, "bridge.sock")
    {:ok, _} = S57.Bridge.start(bridge)
    {:ok, p} = S57.Proc.start_link([dir: dir, bridge: bridge, subscriber: self()] ++ opts)
    S57.Proc.await_ready()
    {p, base}
  end
end
