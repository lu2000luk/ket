defmodule Ket.Krm.Local do
  @moduledoc """
  The self-monitor of this node (26 §10.1): one process per `api` node, a child of that role's supervisor.

  When the self-monitor is enabled for this node (`Ket.Krm.Self`), it

    * creates or adopts the monitor `ket@<hostname>` (`self = true`, profile `ket-self`) in the chosen environment,
    * serves the agent API (`KetWeb.Krm` routes, `config :ket, Ket.Krm.Local, plug:`) on the local socket
      `KET_KRM_SOCKET` (default `<KET_DATA_DIR>/krm/krm.sock`, mode 0600): no network and no token, every request
      acts as this node's self-monitor,
    * writes `<KET_DATA_DIR>/krm/krm.toml` (`endpoint = "unix://…"`, the buffer next to it) and starts
      `KET_KRM_BIN … run --parent-watch`, under `MuonTrap.Daemon` on Linux and macOS (in its own cgroup v2 with
      `memory.max` 64 MiB and `cpu.max` half a core where a subtree can be delegated, as workerd) or an Erlang
      `Port` elsewhere (Windows), so KRM also exits when its stdin closes,
    * restarts KRM after an exit with backoff (1 s doubling to 60 s; a run of 60 s resets it); five exits in 10
      minutes mark the monitor `degraded` and stop the restarts until the self-monitor is enabled again,
    * writes Ket's internals every 10 s (`Ket.Krm.SelfReport`), also when the binary is missing.

  Turned off, it stops KRM and the listener, removes the socket and disables the monitor (its data and config
  stay; the config stays editable). Opts (tests): `bin`, `data_dir`, `socket`, `hostname`, `supervisor`
  (`:muontrap | :port`), `backoff_ms`, `crash_cap`, `crash_window_ms`, `stable_ms`, `report_ms` (`:infinity` off),
  `cgroup_delegate` (a 1-arity function; nil runs without limits), `plug`, `analytics` (`Ket.Analytics.health/1`).
  """
  use GenServer

  require Logger

  alias Ket.Krm.{Monitor, SelfReport}
  alias Ket.Krm.Self, as: Settings

  @group :ket_krm_local
  @backoff_ms [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 60_000]
  @scopes ~w(ingest logs config otlp)
  @retry_ms 30_000

  @doc "Whether `api` nodes start it (`config :ket, start_krm_local: false` turns it off, as in tests)."
  def enabled?, do: Application.get_env(:ket, :start_krm_local, true)

  @doc "The names of the nodes running it."
  @spec nodes() :: [String.t()]
  def nodes, do: @group |> Ket.Cluster.group() |> Enum.map(&to_string(node(&1))) |> Enum.uniq()

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Applies the stored settings on every node running it and returns their states; `reset: true` lifts a crash stop
  (`krm_self.enable`).
  """
  @spec apply_all(keyword()) :: [map()]
  def apply_all(opts \\ []) do
    for pid <- Ket.Cluster.group(@group), do: call(pid, {:apply, opts[:reset] == true}, 30_000)
  end

  @doc "The state of every node running it (`krm_self.get`)."
  @spec statuses() :: [map()]
  def statuses do
    @group
    |> Ket.Cluster.group()
    |> Enum.map(&call(&1, :status, 5_000))
    |> Enum.sort_by(& &1.node)
  end

  @doc "This node's state (`server` defaults to the registered process)."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__), do: call(server, :status, 5_000)

  defp call(server, msg, timeout) do
    GenServer.call(server, msg, timeout)
  catch
    :exit, reason ->
      %{node: node_of(server), state: "unreachable", reason: Exception.format_exit(reason)}
  end

  defp node_of(pid) when is_pid(pid), do: to_string(node(pid))
  defp node_of(_), do: to_string(node())

  @doc """
  The agent auth of a request on the local socket (the shape of `Ket.Krm.authenticate/2`): the self-monitor's
  actor, every agent scope, no key.
  """
  @spec auth(Monitor.t()) :: map()
  def auth(%Monitor{} = m),
    do: %{
      actor: %Ket.Actor{
        kind: :krm,
        id: m.id,
        org_id: m.org_id,
        env_ids: [m.env_id],
        scopes: @scopes
      },
      key_id: nil,
      org_id: m.org_id,
      env_id: m.env_id,
      scopes: @scopes,
      monitor_id: m.id,
      enroll: nil,
      enroll_ip_allow: nil,
      local: true
    }

  ## server

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    # scheduler utilization for the self-report: the flag stays on while this process lives
    :erlang.system_flag(:scheduler_wall_time, true)
    :ok = Ket.Cluster.join_group(@group)
    send(self(), {:apply, false})

    {:ok,
     %{
       opts: options(opts),
       want: false,
       monitor: nil,
       state: "off",
       reason: nil,
       listener: nil,
       proc: nil,
       os_pid: nil,
       started_at: nil,
       crashes: [],
       fast: 0,
       restarts: 0,
       timer: nil,
       retry: nil,
       report: nil,
       report_timer: nil,
       report_state: SelfReport.init(),
       reported_at: nil
     }}
  end

  defp options(opts) do
    boot = Application.get_env(:ket, :boot, [])
    env = Application.get_env(:ket, __MODULE__, [])
    data = Keyword.get(opts, :data_dir, boot[:data_dir] || "/var/lib/ket")
    dir = Path.join(data, "krm")

    %{
      bin: Keyword.get(opts, :bin, boot[:krm_bin] || "/opt/ket/krm/krm"),
      dir: dir,
      socket: Keyword.get(opts, :socket) || boot[:krm_socket] || Path.join(dir, "krm.sock"),
      hostname: Keyword.get_lazy(opts, :hostname, &Settings.hostname/0),
      supervisor: Keyword.get_lazy(opts, :supervisor, &default_supervisor/0),
      backoff_ms: Keyword.get(opts, :backoff_ms, @backoff_ms),
      crash_cap: Keyword.get(opts, :crash_cap, 5),
      crash_window_ms: Keyword.get(opts, :crash_window_ms, 600_000),
      stable_ms: Keyword.get(opts, :stable_ms, 60_000),
      report_ms: Keyword.get(opts, :report_ms, 10_000),
      cgroup_delegate: Keyword.get(opts, :cgroup_delegate),
      plug: Keyword.get(opts, :plug, env[:plug]),
      analytics: Keyword.get(opts, :analytics, [])
    }
  end

  # MuonTrap is POSIX only (the Ket server builds there); a Windows dev build supervises through a Port
  defp default_supervisor do
    if match?({:win32, _}, :os.type()), do: :port, else: :muontrap
  end

  @impl true
  def handle_call({:apply, reset}, _from, st) do
    st = apply_settings(st, reset)
    {:reply, view(st), st}
  end

  def handle_call(:status, _from, st), do: {:reply, view(st), st}

  @impl true
  def handle_info({:apply, reset}, st), do: {:noreply, apply_settings(%{st | retry: nil}, reset)}

  def handle_info(:start, %{want: true} = st), do: {:noreply, start_process(%{st | timer: nil})}
  def handle_info(:start, st), do: {:noreply, %{st | timer: nil}}

  def handle_info(:report, st), do: {:noreply, report(%{st | report_timer: nil})}

  # the report task's answer
  def handle_info({ref, result}, %{report: ref} = st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    st =
      case result do
        {:ok, state, m} ->
          reported(st, state, m)

        # deleted or disabled by an admin: nothing is written until it is enabled again
        {:error, %Ket.Error{code: code} = e} when code in [:forbidden, :unauthenticated] ->
          mark(st, "error", e.message)

        {:error, _} ->
          st
      end

    {:noreply, schedule_report(%{st | report: nil})}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{report: ref} = st),
    do: {:noreply, schedule_report(%{st | report: nil})}

  # KRM exited (MuonTrap.Daemon stops with it, a Port reports the status)
  def handle_info({:EXIT, pid, reason}, %{proc: pid} = st) when is_pid(pid),
    do: {:noreply, exited(st, reason)}

  def handle_info({port, {:exit_status, status}}, %{proc: port} = st) when is_port(port),
    do: {:noreply, exited(st, {:exit_status, status})}

  def handle_info({port, {:data, data}}, %{proc: port} = st) when is_port(port) do
    for line <- String.split(data, "\n", trim: true), do: Logger.info("krm: " <> line)
    {:noreply, st}
  end

  def handle_info({:EXIT, pid, reason}, %{listener: pid} = st) do
    Logger.warning("KRM local socket listener exited: #{inspect(reason)}")
    {:noreply, retry(%{st | listener: nil})}
  end

  # stale exits of processes stopped on purpose, the report task's link
  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    st |> stop_process() |> stop_listener()
    :ok
  end

  ## applying the settings

  defp apply_settings(st, reset) do
    st = if reset, do: %{st | crashes: [], fast: 0}, else: st
    settings = Settings.settings()

    if Settings.enabled_on?(settings, to_string(node())),
      do: enable(%{st | want: true}, settings, reset),
      else: disable(%{st | want: false})
  rescue
    # the app DB may be away at boot: try again later
    e ->
      Logger.warning("KRM self-monitor: settings not applied: #{Exception.message(e)}")
      retry(%{st | state: "error", reason: Exception.message(e)})
  end

  defp retry(%{retry: nil} = st),
    do: %{st | retry: Process.send_after(self(), {:apply, false}, @retry_ms)}

  defp retry(st), do: st

  defp enable(st, settings, reset) do
    with env when env != nil <- Settings.env(settings),
         {:ok, m} <- Settings.ensure_monitor(env, Settings.monitor_name(st.opts.hostname)) do
      st = if st.monitor && st.monitor.id != m.id, do: retire(st), else: st
      st = %{st | monitor: m}

      st =
        if st.state == "crashed" and not reset,
          do: st,
          else: st |> ensure_listener() |> ensure_process()

      schedule_report(st)
    else
      nil ->
        st |> stop_process() |> stop_listener() |> mark("error", "no environment to write into")

      {:error, e} ->
        st |> stop_process() |> stop_listener() |> mark("error", reason(e))
    end
  end

  defp reason(%Ket.Error{message: msg}), do: msg
  defp reason(%Ecto.Changeset{} = cs), do: Ket.Error.from_changeset(cs).message
  defp reason(other), do: inspect(other)

  # the monitor moved to another environment: the old one is disabled, the listener serves the new one
  defp retire(st) do
    st = st |> stop_process() |> stop_listener()
    disable_monitor(st.monitor)
    st
  end

  defp disable(st) do
    st = st |> cancel_timer() |> stop_process() |> stop_listener()
    if st.monitor, do: disable_monitor(st.monitor)
    if st.report_timer, do: Process.cancel_timer(st.report_timer)
    %{st | report_timer: nil, crashes: [], fast: 0} |> mark("off", nil)
  end

  defp disable_monitor(%Monitor{id: id}) do
    case Ket.Repo.get(Monitor, id) do
      %Monitor{enabled: true} = m -> Ket.Krm.set_enabled(m, false)
      _ -> :ok
    end
  end

  defp mark(st, state, reason), do: %{st | state: state, reason: reason}

  defp cancel_timer(%{timer: nil} = st), do: st

  defp cancel_timer(st) do
    Process.cancel_timer(st.timer)
    %{st | timer: nil}
  end

  ## the local socket

  defp ensure_listener(%{listener: pid} = st) when is_pid(pid), do: st
  defp ensure_listener(%{opts: %{plug: nil}} = st), do: mark(st, "error", "no local socket plug")

  # the socket lives in Ket's own data directory (or KET_KRM_SOCKET), never a request path
  # sobelow_skip ["Traversal.FileModule"]
  defp ensure_listener(st) do
    sock = st.opts.socket
    parent = Path.dirname(sock)

    # only Ket's own directory is made private; a KET_KRM_SOCKET parent (/run, /tmp) keeps its mode
    if parent == st.opts.dir, do: private_dir(parent), else: File.mkdir_p!(parent)

    with :ok <- clear_socket(sock),
         {:ok, pid} <- bind(st, sock) do
      %{st | listener: pid}
    else
      {:error, reason} -> mark(st, "error", "the local socket #{sock}: #{socket_reason(reason)}")
    end
  end

  defp socket_reason(reason) when is_binary(reason), do: reason
  defp socket_reason(reason), do: inspect(reason)

  # a stale socket is removed; any other file at the path is left alone and refused
  # sobelow_skip ["Traversal.FileModule"]
  defp clear_socket(sock) do
    case File.lstat(sock) do
      {:error, :enoent} -> :ok
      {:ok, %File.Stat{type: :other}} -> File.rm(sock)
      {:ok, %File.Stat{type: type}} -> {:error, "#{type} exists at the path and is not a socket"}
      {:error, reason} -> {:error, reason}
    end
  end

  # binds in a fresh 0700 directory next to the path, makes the socket 0600 and renames it into place, so it is
  # never reachable with the umask mode
  # sobelow_skip ["Traversal.FileModule"]
  defp bind(st, sock) do
    tmp =
      Path.join(
        Path.dirname(sock),
        ".krm-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
      )

    File.mkdir!(tmp)
    File.chmod!(tmp, 0o700)
    tmp_sock = Path.join(tmp, "s")

    try do
      case Bandit.start_link(
             plug: {st.opts.plug, auth(st.monitor)},
             ip: {:local, tmp_sock},
             port: 0,
             startup_log: false
           ) do
        {:ok, pid} ->
          with :ok <- File.chmod(tmp_sock, 0o600),
               :ok <- File.rename(tmp_sock, sock) do
            {:ok, pid}
          else
            err ->
              stop(pid)
              err
          end

        err ->
          err
      end
    after
      File.rm(tmp_sock)
      File.rmdir(tmp)
    end
  end

  defp stop_listener(%{listener: nil} = st), do: st

  # sobelow_skip ["Traversal.FileModule"]
  defp stop_listener(st) do
    stop(st.listener)
    File.rm(st.opts.socket)
    %{st | listener: nil}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp private_dir(dir) do
    File.mkdir_p!(dir)
    File.chmod(dir, 0o700)
  end

  ## the KRM process

  defp ensure_process(%{proc: proc} = st) when proc != nil, do: st
  defp ensure_process(%{timer: t} = st) when t != nil, do: st
  defp ensure_process(%{listener: nil} = st), do: st
  defp ensure_process(st), do: start_process(st)

  defp start_process(st) do
    case executable(st.opts.bin) do
      nil ->
        mark(st, "no_binary", "KET_KRM_BIN #{st.opts.bin} is not an executable file")

      bin ->
        conf = write_bootstrap(st)
        args = ["--config", conf, "run", "--parent-watch"]
        spawn_krm(st, bin, args)
    end
  end

  defp spawn_krm(%{opts: %{supervisor: :port}} = st, bin, args) do
    port =
      Port.open({:spawn_executable, bin}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        args: args,
        cd: st.opts.dir
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    running(st, port, os_pid)
  end

  # No output capture: a captured child's flow-control acks travel on muontrap's stdin, which KRM shares and reads
  # for --parent-watch; uncaptured, KRM's log goes to Ket's own stderr and stdin carries nothing until it closes.
  defp spawn_krm(st, bin, args) do
    opts = [cd: st.opts.dir, delay_to_sigkill: 2_000] ++ cgroup(st)

    case MuonTrap.Daemon.start_link(bin, args, opts) do
      {:ok, d} ->
        os_pid =
          case MuonTrap.Daemon.os_pid(d) do
            n when is_integer(n) -> n
            _ -> nil
          end

        running(st, d, os_pid)

      {:error, reason} ->
        exited(st, reason)
    end
  end

  defp running(st, proc, os_pid),
    do: %{
      st
      | proc: proc,
        os_pid: os_pid,
        started_at: System.monotonic_time(:millisecond),
        state: "running",
        reason: nil
    }

  # 26 §10.1: 64 MiB and half a core where a cgroup v2 subtree can be delegated, else unlimited
  defp cgroup(%{opts: %{cgroup_delegate: fun}}) when is_function(fun, 1) do
    case fun.("ket/krm") do
      :ok ->
        [
          cgroup_base: "ket/krm",
          cgroup: %{memory_max: 67_108_864, memory_oom_group: true, cpu_max: {50_000, 100_000}}
        ]

      {:error, reason} ->
        Logger.info("KRM self-monitor runs without cgroup limits (#{reason})")
        []
    end
  end

  defp cgroup(_st), do: []

  defp exited(st, reason) do
    now = System.monotonic_time(:millisecond)
    o = st.opts
    crashes = [now | Enum.filter(st.crashes, &(now - &1 < o.crash_window_ms))]
    fast = if st.started_at && now - st.started_at >= o.stable_ms, do: 0, else: st.fast

    st = %{
      st
      | proc: nil,
        os_pid: nil,
        started_at: nil,
        crashes: crashes,
        restarts: st.restarts + 1
    }

    Logger.warning("KRM self-monitor exited: #{inspect(reason)}")

    if length(crashes) >= o.crash_cap do
      msg =
        "KRM exited #{o.crash_cap} times within #{div(o.crash_window_ms, 60_000)} min; " <>
          "enable the self-monitor again to restart it"

      degrade(st.monitor, msg)
      %{st | fast: fast} |> mark("crashed", msg)
    else
      delay = Enum.at(o.backoff_ms, min(fast, length(o.backoff_ms) - 1))

      %{st | fast: fast + 1, timer: Process.send_after(self(), :start, delay)}
      |> mark("backoff", "KRM exited (#{exit_text(reason)}); restarting in #{delay} ms")
    end
  end

  defp exit_text({:exit_status, n}), do: "status #{n}"
  defp exit_text(reason), do: inspect(reason)

  defp degrade(nil, _msg), do: :ok

  defp degrade(%Monitor{id: id}, msg) do
    case Ket.Repo.get(Monitor, id) do
      %Monitor{} = m -> Ket.Krm.set_state(m, "degraded", msg)
      nil -> :ok
    end
  end

  defp stop_process(%{proc: nil} = st), do: st

  defp stop_process(%{proc: port} = st) when is_port(port) do
    # closing stdin is the stop signal (--parent-watch)
    Port.close(port)
    %{st | proc: nil, os_pid: nil, started_at: nil}
  catch
    :error, _ -> %{st | proc: nil, os_pid: nil, started_at: nil}
  end

  defp stop_process(st) do
    stop(st.proc)
    %{st | proc: nil, os_pid: nil, started_at: nil}
  end

  defp stop(pid) do
    GenServer.stop(pid, :shutdown)
  catch
    :exit, _ -> :ok
  end

  # the bootstrap of 26 §10.1 in Ket's own data directory; the token is not needed on the socket
  # sobelow_skip ["Traversal.FileModule"]
  defp write_bootstrap(st) do
    private_dir(st.opts.dir)
    path = Path.join(st.opts.dir, "krm.toml")

    File.write!(path, """
    # Written by Ket for the self-monitor of #{node()}; edit the configuration in Ket, not here (26 §10.1).
    name = #{toml(st.monitor.name)}
    endpoint = #{toml("unix://" <> st.opts.socket)}
    buffer_dir = #{toml(Path.join(st.opts.dir, "buffer"))}
    """)

    File.chmod(path, 0o600)
    path
  end

  defp toml(s), do: ~s("#{s |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")}")

  defp executable(bin) do
    cond do
      Path.type(bin) == :absolute -> if File.regular?(bin), do: bin
      String.contains?(bin, "/") -> if File.regular?(bin), do: Path.expand(bin)
      true -> System.find_executable(bin)
    end
  end

  ## the self-report

  defp schedule_report(%{want: true, monitor: %Monitor{}, report: nil, report_timer: nil} = st) do
    case st.opts.report_ms do
      ms when is_integer(ms) -> %{st | report_timer: Process.send_after(self(), :report, ms)}
      _ -> st
    end
  end

  defp schedule_report(st), do: st

  defp report(%{want: true, monitor: %Monitor{} = m, report: nil} = st) do
    prev = st.report_state
    analytics = st.opts.analytics
    task = Task.async(fn -> SelfReport.report(m, prev, analytics: analytics) end)
    %{st | report: task.ref}
  end

  defp report(st), do: st

  # keep the fresh row unless the monitor changed while the task ran
  defp reported(%{monitor: %Monitor{id: id}} = st, state, %Monitor{id: id} = m),
    do: %{st | report_state: state, reported_at: DateTime.utc_now(), monitor: m}

  defp reported(st, state, _m), do: %{st | report_state: state, reported_at: DateTime.utc_now()}

  ## the view

  defp view(st) do
    m = st.monitor

    %{
      node: to_string(node()),
      hostname: st.opts.hostname,
      enabled: st.want,
      state: st.state,
      reason: st.reason,
      monitor_id: m && m.id,
      monitor: m && m.name,
      env_id: m && m.env_id,
      os_pid: st.os_pid,
      restarts: st.restarts,
      supervisor: to_string(st.opts.supervisor),
      binary: st.opts.bin,
      socket: if(st.listener, do: st.opts.socket),
      reported_at: st.reported_at
    }
  end
end
