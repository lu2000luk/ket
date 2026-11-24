defmodule Ket.Crashes.Symbolizer do
  @moduledoc """
  The `ket-symbolizer` sidecar of a `jobs` node (06 §2.5.2): one process under `MuonTrap.Daemon`, in its own cgroup
  v2 (`memory.max` `KET_SYMBOLIZER_MEMORY_MAX`, default 1.5 GiB; `cpu.max` one core per thread) unless
  `KET_SYMBOLIZER_MODE=nocgroup`, listening on a unix socket in a private runtime dir. Ready = `GET /health` answers
  this lifetime's boot nonce; the process then joins the cluster group `:ket_symbolizer`, which
  `Ket.Crashes.Symbolicator` routes to.

  Watchdog: `/health` every second; no answer for 2 s kills the process (in-flight requests fail and callers fall
  back to unsymbolicated frames). A process that exits is restarted after 0, 100 ms, 1 s, then 5 s while it keeps
  dying within 10 s of becoming ready. A missing binary (`KET_SYMBOLIZER_BIN`, default `ket-symbolizer` on PATH)
  leaves the node without a symbolizer and says so in `status/0` instead of failing the role.

  This process also owns the artifact lookup cache (`Ket.Crashes.Artifacts.lookup/2`, ETS `:ket_art_idx`) and
  clears a project's entries when `Ket.Crashes.Artifacts.changed/1` broadcasts.
  """
  use GenServer

  alias Ket.Crashes.Artifacts
  alias Ket.Scripts.Runtime.Cgroup

  require Logger

  @group :ket_symbolizer
  @idx :ket_art_idx
  @finch Ket.Crashes.Symbolizer.Finch
  @backoff_ms [0, 100, 1_000, 5_000]
  @stable_ms 10_000
  @boot_timeout_ms 10_000
  @health_every_ms 1_000
  @unhealthy_ms 2_000

  defmodule Supervisor do
    @moduledoc "The symbolizer subtree of a `jobs` node: the Finch pool of the socket, then the daemon owner."
    use Elixir.Supervisor

    def start_link(opts), do: Elixir.Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

    @impl true
    def init(opts) do
      Elixir.Supervisor.init(
        [
          # 16 conns (06 §2.5.2) plus headroom so health pings never queue behind requests
          {Finch, name: Ket.Crashes.Symbolizer.Finch, pools: %{default: [size: 20, count: 1]}},
          {Ket.Crashes.Symbolizer, opts}
        ],
        strategy: :rest_for_one
      )
    end
  end

  @doc "Whether `jobs` nodes start the sidecar (`config :ket, start_symbolizer: false` turns it off, as in tests)."
  def enabled?, do: Application.get_env(:ket, :start_symbolizer, true)

  @doc "The cluster group of ready symbolizers (`Ket.Cluster.group/1`)."
  def group, do: @group

  @doc "The Finch instance for requests to the socket."
  def finch, do: @finch

  @doc """
  Starts the owner. Opts override the `config :ket, :boot` keys: `bin`, `threads`, `memory_max`, `mode`
  (`:process | :nocgroup`), `dir` (the work dir, `KET_SYMCACHE_DIR`), `cache_bytes` (`KET_SYMCACHE_MAX_BYTES`).
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "`{:ok, socket_path}` when this node's symbolizer is ready, else `{:error, :unavailable}`."
  @spec socket() :: {:ok, String.t()} | {:error, :unavailable}
  def socket do
    case :ets.lookup(@idx, :socket) do
      [{:socket, sock}] -> {:ok, sock}
      [] -> {:error, :unavailable}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  @doc "The work dir processing uses (`KET_SYMCACHE_DIR`)."
  @spec work_dir() :: String.t()
  def work_dir do
    case :ets.lookup(@idx, :dir) do
      [{:dir, dir}] -> dir
      [] -> config(:symcache_dir, Application.get_env(:ket, :boot, []))
    end
  rescue
    ArgumentError -> config(:symcache_dir, Application.get_env(:ket, :boot, []))
  end

  @doc "This node's sidecar: running, ready, the boot nonce, restarts and the last error."
  @spec status() :: map()
  def status do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, :status, 5_000),
      else: %{node: Atom.to_string(node()), running: false, ready: false, error: "not started"}
  end

  @doc "`status/0` of every `jobs` node and ready symbolizer (5 s each); an unreachable node is `%{node, error}`."
  @spec cluster_status() :: [map()]
  def cluster_status do
    nodes =
      (Ket.Cluster.members(:jobs) ++ Enum.map(Ket.Cluster.group(@group), &node/1))
      |> Enum.uniq()
      |> Enum.sort()

    nodes
    |> :erpc.multicall(__MODULE__, :status, [], 5_000)
    |> Enum.zip(nodes)
    |> Enum.map(fn
      {{:ok, s}, _node} ->
        s

      {_error, node} ->
        %{node: Atom.to_string(node), running: false, ready: false, error: "unreachable"}
    end)
  end

  @doc "Kills the running sidecar (tests, chaos); it is restarted like after a crash."
  def kill, do: GenServer.call(__MODULE__, :kill)

  @doc "`{:ok, boot, health}` when the sidecar on `sock` answers `/health` within `timeout` ms."
  def health(sock, timeout) do
    req = Finch.build(:get, "http://symbolizer/health", [], nil, unix_socket: sock)

    with {:ok, %{status: 200, body: body}} <-
           Finch.request(req, @finch, receive_timeout: timeout, pool_timeout: timeout),
         {:ok, %{"boot" => boot} = h} <- Jason.decode(body) do
      {:ok, boot, h}
    else
      _ -> {:error, :unhealthy}
    end
  catch
    _, _ -> {:error, :unhealthy}
  end

  # -- server

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    boot = Application.get_env(:ket, :boot, [])
    :ets.new(@idx, [:named_table, :public, :set, read_concurrency: true])
    Phoenix.PubSub.subscribe(Ket.PubSub, Artifacts.topic())

    st = %{
      bin: Keyword.get_lazy(opts, :bin, fn -> config(:symbolizer_bin, boot) end),
      threads: Keyword.get_lazy(opts, :threads, fn -> config(:symbolizer_threads, boot) end),
      memory_max:
        Keyword.get_lazy(opts, :memory_max, fn -> config(:symbolizer_memory_max, boot) end),
      mode: Keyword.get_lazy(opts, :mode, fn -> config(:symbolizer_mode, boot) end),
      dir: Keyword.get_lazy(opts, :dir, fn -> config(:symcache_dir, boot) end),
      cache_bytes:
        Keyword.get_lazy(opts, :cache_bytes, fn -> config(:symcache_max_bytes, boot) end),
      run_dir: run_dir(),
      cgroup: nil,
      daemon: nil,
      boot: nil,
      version: nil,
      started_at: nil,
      ready_at: nil,
      last_ok: nil,
      restarts: 0,
      fast_deaths: 0,
      error: nil
    }

    :ets.insert(@idx, {:dir, st.dir})
    exe = executable(st.bin)

    if exe do
      {:ok, start(%{st | bin: exe, cgroup: cgroup(st)})}
    else
      Logger.warning(
        "no ket-symbolizer binary (#{inspect(st.bin)}, KET_SYMBOLIZER_BIN): crashes stay unsymbolicated on this node"
      )

      {:ok, %{st | error: "binary #{st.bin} not found"}}
    end
  end

  @impl true
  def handle_call(:status, _from, st) do
    {:reply,
     %{
       node: Atom.to_string(node()),
       running: is_pid(st.daemon),
       ready: st.ready_at != nil,
       version: st.version,
       boot: st.boot,
       restarts: st.restarts,
       threads: st.threads,
       memory_max: st.memory_max,
       cgroup: st.cgroup != nil,
       error: st.error
     }, st}
  end

  def handle_call(:kill, _from, st) do
    if is_pid(st.daemon), do: stop_daemon(st.daemon)
    {:reply, :ok, st}
  end

  @impl true
  def handle_info({:ready, boot, h}, %{boot: boot} = st) do
    now = System.monotonic_time(:millisecond)
    :ets.insert(@idx, {:socket, sock(st)})
    Ket.Cluster.join_group(@group)

    :telemetry.execute(
      [:ket, :crashes, :symbolizer, :ready],
      %{boot_ms: now - st.started_at},
      %{}
    )

    Process.send_after(self(), {:health, boot}, @health_every_ms)
    {:noreply, %{st | ready_at: now, last_ok: now, version: h["version"], error: nil}}
  end

  def handle_info({:boot_timeout, boot}, %{boot: boot, daemon: d} = st) do
    Logger.error("ket-symbolizer not ready after #{@boot_timeout_ms} ms, restarting it")
    if is_pid(d), do: stop_daemon(d)
    {:noreply, %{st | error: "not ready after #{@boot_timeout_ms} ms"}}
  end

  def handle_info({:health, boot}, %{boot: boot} = st) do
    parent = self()
    sock = sock(st)
    Task.start(fn -> send(parent, {:health_result, boot, health(sock, @health_every_ms)}) end)
    Process.send_after(self(), {:health, boot}, @health_every_ms)
    {:noreply, st}
  end

  def handle_info({:health_result, boot, result}, %{boot: boot} = st) do
    now = System.monotonic_time(:millisecond)

    case result do
      {:ok, ^boot, _} ->
        {:noreply, %{st | last_ok: now}}

      _ when now - st.last_ok >= @unhealthy_ms ->
        Logger.error("ket-symbolizer stopped answering /health, restarting it")
        if is_pid(st.daemon), do: stop_daemon(st.daemon)
        {:noreply, %{st | error: "stopped answering /health"}}

      _ ->
        {:noreply, st}
    end
  end

  def handle_info({:art_changed, project_id}, st) do
    :ets.match_delete(@idx, {{project_id, :_}, :_, :_})
    {:noreply, st}
  end

  def handle_info({:EXIT, d, reason}, %{daemon: d} = st), do: {:noreply, down(st, reason)}
  def handle_info(:start, st), do: {:noreply, start(st)}
  # stale pings and results of earlier lifetimes, the boot poller's exit
  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    if is_pid(st.daemon), do: stop_daemon(st.daemon)
  end

  # the socket is in our private run dir, the work dir from KET_SYMCACHE_DIR
  # sobelow_skip ["Traversal.FileModule"]
  defp start(st) do
    boot = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    sock = sock(st)
    File.rm(sock)
    File.mkdir_p(st.dir)

    args = [
      "--socket",
      sock,
      "--threads",
      Integer.to_string(st.threads),
      "--cache-bytes",
      Integer.to_string(st.cache_bytes),
      "--boot",
      boot,
      "--allow",
      st.dir,
      "--allow",
      Ket.Storage.root()
    ]

    st = %{st | boot: boot, started_at: System.monotonic_time(:millisecond), ready_at: nil}

    case MuonTrap.Daemon.start_link(st.bin, args, daemon_opts(st)) do
      {:ok, d} ->
        parent = self()
        deadline = st.started_at + @boot_timeout_ms
        Task.start_link(fn -> poll_ready(sock, boot, parent, deadline) end)
        %{st | daemon: d}

      {:error, reason} ->
        down(st, reason)
    end
  end

  defp daemon_opts(st) do
    [
      cd: st.run_dir,
      stderr_to_stdout: true,
      log_output: :info,
      log_prefix: "ket-symbolizer: ",
      delay_to_sigkill: 500
    ] ++ if(st.cgroup, do: [cgroup_base: "ket/sym", cgroup: st.cgroup], else: [])
  end

  defp poll_ready(sock, boot, parent, deadline) do
    case health(sock, 200) do
      {:ok, ^boot, h} ->
        send(parent, {:ready, boot, h})

      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          send(parent, {:boot_timeout, boot})
        else
          Process.sleep(10)
          poll_ready(sock, boot, parent, deadline)
        end
    end
  end

  defp down(st, reason) do
    :ets.delete(@idx, :socket)
    Ket.Cluster.leave_group(@group)
    now = System.monotonic_time(:millisecond)
    fast = if st.ready_at && now - st.ready_at >= @stable_ms, do: 0, else: st.fast_deaths
    delay = Enum.at(@backoff_ms, min(fast, 3))

    :telemetry.execute([:ket, :crashes, :symbolizer, :down], %{}, %{
      reason: reason,
      restart_in_ms: delay
    })

    Process.send_after(self(), :start, delay)
    %{st | daemon: nil, ready_at: nil, restarts: st.restarts + 1, fast_deaths: fast + 1}
  end

  defp stop_daemon(d) do
    GenServer.stop(d, :shutdown)
  catch
    :exit, _ -> :ok
  end

  defp cgroup(%{mode: :nocgroup}) do
    Logger.warning("ket-symbolizer runs without cgroup limits (KET_SYMBOLIZER_MODE=nocgroup)")
    nil
  end

  defp cgroup(st) do
    case Cgroup.delegate("ket/sym") do
      :ok ->
        %{
          memory_max: st.memory_max,
          memory_oom_group: true,
          cpu_max: {st.threads * 100_000, 100_000}
        }

      {:error, reason} ->
        Logger.warning(
          "ket-symbolizer runs WITHOUT cgroup limits: cannot delegate a cgroup v2 subtree (#{reason}); set " <>
            "KET_SYMBOLIZER_MODE=nocgroup to run unlimited on purpose and silence this"
        )

        nil
    end
  end

  defp executable(bin) do
    cond do
      Path.type(bin) == :absolute -> if File.regular?(bin), do: bin
      String.contains?(bin, "/") -> if File.regular?(bin), do: Path.expand(bin)
      true -> System.find_executable(bin)
    end
  end

  defp sock(st), do: Path.join(st.run_dir, "symbolizer.sock")

  # the socket lives in a fresh private dir (a unix socket path must stay under ~100 bytes)
  # a random private dir under System.tmp_dir!/0
  # sobelow_skip ["Traversal.FileModule"]
  defp run_dir do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ket-sym-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      )

    :ok = File.mkdir(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  @defaults [
    symbolizer_bin: "ket-symbolizer",
    symbolizer_threads: 2,
    symbolizer_memory_max: 1_610_612_736,
    symbolizer_mode: :process,
    symcache_dir: "/var/lib/ket/symcache",
    symcache_max_bytes: 10 * 1024 * 1024 * 1024
  ]

  defp config(key, boot), do: Keyword.get(boot, key) || Keyword.fetch!(@defaults, key)
end
