defmodule Ket.Scripts.Runtime.Proc do
  @moduledoc """
  One workerd process (03 §3.1): `workerd serve <cfg> --experimental` under `MuonTrap.Daemon` (in its own cgroup v2
  unless the runtime runs without cgroups), config rendered from `runtime/capnp/ket.capnp.eex`. Ready = `GET /health`
  answers the boot nonce rendered into this lifetime's config. When workerd exits (crash, OOM, watchdog kill) the
  process is restarted after 0, 100 ms, 1 s, then 5 s while it keeps dying within 10 s of becoming ready.

  `--experimental` is required by the `workerLoader` binding (S2 finding 1).
  """
  use GenServer

  require EEx
  require Logger

  @procs :ket_wd_procs
  @compat_date "2026-11-01"
  @backoff_ms [0, 100, 1_000, 5_000]
  @stable_ms 10_000
  @boot_timeout_ms 10_000
  @max_response 8 * 1024 * 1024

  @template Path.expand("../../../../../runtime/capnp/ket.capnp.eex", __DIR__)
  @host Path.expand("../../../../../runtime/host/host.js", __DIR__)
  @external_resource @template
  @external_resource @host
  @host_js File.read!(@host)
  EEx.function_from_file(:defp, :render, @template, [:assigns])

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The workerd compatibility date of the host and the default of loaded versions (03 §9.6)."
  def compat_date, do: @compat_date

  @doc "Kills the workerd lifetime `boot` (no-op if it already restarted); it is then restarted."
  def kill(pid, boot), do: GenServer.cast(pid, {:kill, boot})

  @doc "`{:ok, boot}` when the host answers `/health` within `timeout` ms."
  def health(sock, timeout) do
    with {:ok, %{status: 200, body: body}} <- request(sock, :get, "/health", [], nil, timeout),
         {:ok, %{"boot" => boot}} <- Jason.decode(body) do
      {:ok, boot}
    else
      _ -> {:error, :unhealthy}
    end
  catch
    # a failed ping is just "unhealthy", never a crash of the caller
    _, _ -> {:error, :unhealthy}
  end

  @doc "HTTP over the process socket; a response body over 8 MiB aborts with `{:error, %{reason: :too_large}}`."
  def request(sock, method, path, headers, body, timeout) do
    req = Finch.build(method, "http://wd" <> path, headers, body, unix_socket: sock)
    opts = [receive_timeout: timeout, pool_timeout: timeout]

    case Finch.stream_while(req, Ket.Scripts.Runtime.Finch, {nil, [], 0}, &collect/2, opts) do
      {:ok, {:too_large, _, _}} -> {:error, %{reason: :too_large}}
      {:ok, {status, chunks, _}} -> {:ok, %{status: status, body: IO.iodata_to_binary(chunks)}}
      {:error, e, _} -> {:error, e}
    end
  end

  defp collect({:status, s}, {_, c, n}), do: {:cont, {s, c, n}}
  defp collect({:headers, _}, acc), do: {:cont, acc}

  defp collect({:data, d}, {s, c, n}) do
    if n + byte_size(d) > @max_response,
      do: {:halt, {:too_large, [], 0}},
      else: {:cont, {s, [c | d], n + byte_size(d)}}
  end

  defp collect(_, acc), do: {:cont, acc}

  @impl true
  # dir is the pool's private runtime dir
  # sobelow_skip ["Traversal.FileModule"]
  def init(opts) do
    Process.flag(:trap_exit, true)
    {pool, n} = id = {Keyword.fetch!(opts, :pool), Keyword.fetch!(opts, :n)}
    dir = Keyword.fetch!(opts, :dir)
    File.write!(Path.join(dir, "host.js"), @host_js)

    # keep the in-flight counter if a previous incarnation left callers holding it
    :ets.insert_new(@procs, {id, self(), nil, nil, :starting, 0}) ||
      :ets.update_element(@procs, id, [{2, self()}, {4, nil}, {5, :starting}])

    st =
      Map.merge(Map.new(opts), %{
        id: id,
        sock: Path.join(dir, "wd-#{pool}-#{n}.sock"),
        conf: Path.join(dir, "wd-#{pool}-#{n}.capnp"),
        daemon: nil,
        poller: nil,
        boot: nil,
        started_at: nil,
        ready_at: nil,
        fast_deaths: 0
      })

    :ets.update_element(@procs, id, {3, st.sock})
    {:ok, start(st)}
  end

  @impl true
  def handle_cast({:kill, boot}, %{boot: boot, daemon: d} = st) when is_pid(d) do
    stop_daemon(d)
    {:noreply, st}
  end

  def handle_cast({:kill, _stale}, st), do: {:noreply, st}

  @impl true
  def handle_info({:ready, boot}, %{boot: boot, id: {pool, n} = id} = st) do
    :ets.update_element(@procs, id, [{4, boot}, {5, :ready}])
    now = System.monotonic_time(:millisecond)

    :telemetry.execute([:ket, :scripts, :proc, :ready], %{boot_ms: now - st.started_at}, %{
      pool: pool,
      n: n,
      boot: boot
    })

    {:noreply, %{st | ready_at: now}}
  end

  def handle_info({:boot_timeout, boot}, %{boot: boot, daemon: d, id: {pool, n}} = st) do
    Logger.error("workerd #{pool}-#{n} not ready after #{@boot_timeout_ms} ms, restarting it")
    stop_daemon(d)
    {:noreply, st}
  end

  def handle_info({:EXIT, d, reason}, %{daemon: d} = st), do: {:noreply, down(st, reason)}
  def handle_info(:start, st), do: {:noreply, start(st)}
  # pollers of earlier lifetimes, stale :ready / :boot_timeout
  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    if is_pid(st.daemon), do: stop_daemon(st.daemon)
    :ets.update_element(@procs, st.id, {5, :dead})
  end

  # socket and config paths under the private runtime dir
  # sobelow_skip ["Traversal.FileModule"]
  defp start(%{id: {pool, n}} = st) do
    boot = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    proc = Jason.encode!(%{pool: pool, n: n, boot: boot, compat: @compat_date})
    File.rm(st.sock)

    File.write!(
      st.conf,
      render(
        compat_date: @compat_date,
        proc_json: Jason.encode!(proc),
        bridge_sock: st.bridge_sock,
        sock: st.sock
      )
    )

    st = %{st | boot: boot, started_at: System.monotonic_time(:millisecond), ready_at: nil}

    case MuonTrap.Daemon.start_link(st.bin, ["serve", st.conf, "--experimental"], daemon_opts(st)) do
      {:ok, d} ->
        parent = self()
        deadline = st.started_at + @boot_timeout_ms
        {:ok, poller} = Task.start_link(fn -> poll_ready(st.sock, boot, parent, deadline) end)
        %{st | daemon: d, poller: poller}

      {:error, reason} ->
        down(st, reason)
    end
  end

  defp daemon_opts(%{id: {pool, n}} = st) do
    [
      cd: st.dir,
      stderr_to_stdout: true,
      log_output: :info,
      log_prefix: "workerd #{pool}-#{n}: ",
      # a CPU-bound workerd may never handle SIGTERM
      delay_to_sigkill: 100
    ] ++ if(st.cgroup, do: [cgroup_base: "ket/wd", cgroup: st.cgroup], else: [])
  end

  defp poll_ready(sock, boot, parent, deadline) do
    cond do
      health(sock, 200) == {:ok, boot} ->
        send(parent, {:ready, boot})

      System.monotonic_time(:millisecond) > deadline ->
        send(parent, {:boot_timeout, boot})

      true ->
        Process.sleep(5)
        poll_ready(sock, boot, parent, deadline)
    end
  end

  defp down(%{id: {pool, n} = id} = st, reason) do
    if st.poller, do: Process.exit(st.poller, :kill)
    :ets.update_element(@procs, id, {5, :dead})
    now = System.monotonic_time(:millisecond)
    fast = if st.ready_at && now - st.ready_at >= @stable_ms, do: 0, else: st.fast_deaths
    delay = Enum.at(@backoff_ms, min(fast, 3))

    :telemetry.execute([:ket, :scripts, :proc, :down], %{}, %{
      pool: pool,
      n: n,
      boot: st.boot,
      reason: reason,
      restart_in_ms: delay
    })

    Process.send_after(self(), :start, delay)
    %{st | daemon: nil, poller: nil, fast_deaths: fast + 1}
  end

  defp stop_daemon(d) do
    GenServer.stop(d, :shutdown)
  catch
    :exit, _ -> :ok
  end
end
