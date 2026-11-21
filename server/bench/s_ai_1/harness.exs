# S-AI-1 spike harness modules (docs/spikes/S-AI-1.md). Loaded by run.exs into BOTH the proxy VM and the load peer VM.

defmodule SAI1 do
  @moduledoc false
  def tls_port, do: 19_301
  def proxy_port, do: 19_302
  def direct_port, do: 19_303

  # Self-signed ECDSA cert for the mock "provider" (needs openssl in the image); Bandit's https scheme wants files.
  def write_certs(dir) do
    args =
      ~w(req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=localhost)

    {_, 0} =
      System.cmd(
        "openssl",
        args ++ ["-keyout", Path.join(dir, "key.pem"), "-out", Path.join(dir, "cert.pem")],
        stderr_to_stdout: true
      )
  end
end

defmodule SAI1.Mock do
  @moduledoc "Mock provider: OpenAI-style SSE at `rate` chunks/s for `seconds`. `?probe=1` sends one chunk and [DONE]."
  import Plug.Conn

  def start(dir, rate, seconds) do
    :persistent_term.put(:sai1_mock, {rate, seconds})
    {:ok, _} = Application.ensure_all_started(:bandit)
    ti = [num_acceptors: 100, transport_options: [backlog: 4096]]

    # Unlinked: the :peer.call process that runs start/3 exits right after.
    {:ok, tls} =
      Bandit.start_link(
        plug: __MODULE__,
        scheme: :https,
        port: SAI1.tls_port(),
        startup_log: false,
        certfile: Path.join(dir, "cert.pem"),
        keyfile: Path.join(dir, "key.pem"),
        thousand_island_options: ti
      )

    # Plain listener: the direct-to-mock TTFT baseline.
    {:ok, plain} =
      Bandit.start_link(
        plug: __MODULE__,
        scheme: :http,
        port: SAI1.direct_port(),
        startup_log: false,
        thousand_island_options: ti
      )

    Enum.each([tls, plain], &Process.unlink/1)
  end

  def init(o), do: o

  def call(conn, _) do
    {rate, seconds} = :persistent_term.get(:sai1_mock)
    {:ok, _, conn} = read_body(conn)
    probe? = conn.query_string == "probe=1"
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
    {total, interval} = if probe?, do: {1, 0}, else: {rate * seconds, div(1000, rate)}
    {:ok, conn} = chunk(conn, delta(0))
    # Random phase so 10k streams do not tick in lockstep.
    if total > 1, do: Process.sleep(:rand.uniform(max(interval, 1)))
    t0 = System.monotonic_time(:millisecond)
    conn = emit(conn, 1, total, interval, t0)

    case chunk(conn, "data: [DONE]\n\n") do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  defp emit(conn, i, total, _, _) when i >= total, do: conn

  defp emit(conn, i, total, interval, t0) do
    Process.sleep(max(t0 + i * interval - System.monotonic_time(:millisecond), 0))

    case chunk(conn, delta(i)) do
      {:ok, conn} -> emit(conn, i + 1, total, interval, t0)
      {:error, _} -> conn
    end
  end

  # ~150 B, typical OpenAI chat.completion.chunk.
  defp delta(i) do
    ~s(data: {"id":"chatcmpl-s-ai-1","object":"chat.completion.chunk","created":1,"model":"mock","choices":[{"index":0,"delta":{"content":"tok#{i} "},"finish_reason":null}]}\n\n)
  end
end

defmodule SAI1.Proxy do
  @moduledoc "Passthrough as 04 3.3 designs it: Bandit in (plain HTTP, TLS at the LB), Finch HTTP/1 pool out over TLS, each upstream binary goes to Plug.Conn.chunk/2 unchanged."
  import Plug.Conn
  @finch SAI1.Finch

  def start(max_conns) do
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:finch)
    count = System.schedulers_online()
    # verify_none: the spike mock is self-signed; handshake and record cost are the same.
    pool = [
      protocols: [:http1],
      count: count,
      size: ceil(max_conns / count),
      conn_opts: [transport_opts: [verify: :verify_none]]
    ]

    {:ok, _} =
      Finch.start_link(name: @finch, pools: %{"https://127.0.0.1:#{SAI1.tls_port()}" => pool})

    ti = [num_acceptors: 100, transport_options: [backlog: 4096]]

    {:ok, _} =
      Bandit.start_link(
        plug: __MODULE__,
        scheme: :http,
        port: SAI1.proxy_port(),
        startup_log: false,
        thousand_island_options: ti
      )

    :ok
  end

  def init(o), do: o

  def call(conn, _) do
    {:ok, body, conn} = read_body(conn)
    url = "https://127.0.0.1:#{SAI1.tls_port()}#{conn.request_path}?#{conn.query_string}"
    req = Finch.build(:post, url, [{"content-type", "application/json"}], body)

    case Finch.stream_while(req, @finch, conn, &relay/2, receive_timeout: 300_000) do
      {:ok, conn} -> conn
      {:error, _, %{state: :unset} = conn} -> send_resp(conn, 502, "upstream error")
      {:error, _, conn} -> conn
    end
  end

  defp relay({:data, bin}, conn) do
    # Headers go out on the first upstream byte (04 3.3).
    conn =
      if conn.state == :chunked,
        do: conn,
        else: conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

    case chunk(conn, bin) do
      {:ok, conn} -> {:cont, conn}
      {:error, _} -> {:halt, conn}
    end
  end

  defp relay(_status_headers_trailers, conn), do: {:cont, conn}
end

defmodule SAI1.Client do
  @moduledoc "Raw gen_tcp load client (lives in the peer VM so its memory never pollutes the proxy VM)."

  defp req(query) do
    "POST /v1/chat/completions#{query} HTTP/1.1\r\nhost: x\r\ncontent-type: application/json\r\ncontent-length: 15\r\nconnection: close\r\n\r\n{\"stream\":true}"
  end

  # Opens n streams through the proxy at ~ramp/s; returns once all have their first chunk (or failed).
  def open(n, ramp) do
    counters = :counters.new(1, [:atomics])
    me = self()

    pids =
      for i <- 1..n do
        if rem(i, ramp) == 0, do: Process.sleep(1000)
        spawn(fn -> stream(me, counters) end)
      end

    :persistent_term.put(:sai1_client, {counters, pids})

    results =
      for _ <- pids do
        receive do
          {:first, r} -> r
        after
          120_000 -> :timeout
        end
      end

    %{established: Enum.count(results, &(&1 == :ok)), failed: Enum.count(results, &(&1 != :ok))}
  end

  defp stream(parent, counters) do
    with {:ok, s} <-
           :gen_tcp.connect(~c"127.0.0.1", SAI1.proxy_port(), [
             :binary,
             active: false,
             nodelay: true
           ]),
         :ok <- :gen_tcp.send(s, req("")),
         {:ok, d} <- :gen_tcp.recv(s, 0, 60_000) do
      send(parent, {:first, :ok})
      count(s, d, counters)
    else
      e -> send(parent, {:first, {:error, e}})
    end
  end

  defp count(s, d, counters) do
    :counters.add(counters, 1, length(:binary.matches(d, "data:")))

    case :gen_tcp.recv(s, 0, 120_000) do
      {:ok, d} -> count(s, d, counters)
      _ -> :ok
    end
  end

  # Sequential fresh-connection probes (first 20 are warm-up): µs from request send to the first "data:" byte,
  # interleaved direct/proxy so both see the same background load.
  def probe(k) do
    for i <- 1..(k + 20), reduce: {[], []} do
      {d, p} ->
        dt = ttft(SAI1.direct_port())
        pt = ttft(SAI1.proxy_port())
        if i <= 20, do: {d, p}, else: {[dt | d], [pt | p]}
    end
  end

  defp ttft(port) do
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, nodelay: true])
    t0 = System.monotonic_time(:microsecond)
    :ok = :gen_tcp.send(s, req("?probe=1"))
    t1 = wait_data(s, "")
    drain(s)
    # Lets the proxy return the upstream connection to the Finch pool before the next probe.
    Process.sleep(2)
    t1 - t0
  end

  defp wait_data(s, acc) do
    {:ok, d} = :gen_tcp.recv(s, 0, 10_000)
    acc = acc <> d

    if :binary.match(acc, "data:") == :nomatch,
      do: wait_data(s, acc),
      else: System.monotonic_time(:microsecond)
  end

  defp drain(s), do: if(match?({:ok, _}, :gen_tcp.recv(s, 0, 10_000)), do: drain(s), else: :ok)

  def finish do
    {counters, pids} = :persistent_term.get(:sai1_client)
    chunks = :counters.get(counters, 1)
    Enum.each(pids, &Process.exit(&1, :kill))
    chunks
  end
end

defmodule SAI1.Measure do
  @moduledoc false

  def snapshot do
    for p <- Process.list(), do: :erlang.garbage_collect(p)

    groups =
      for p <- Process.list(), info = Process.info(p, :memory), info != nil, reduce: %{} do
        acc ->
          {:memory, m} = info
          Map.update(acc, group(p), {1, m}, fn {c, b} -> {c + 1, b + m} end)
      end

    %{
      mem: Map.new(:erlang.memory()),
      procs: :erlang.system_info(:process_count),
      ports: :erlang.system_info(:port_count),
      groups: groups,
      rss: rss()
    }
  end

  defp group(pid) do
    {m, _, _} = :proc_lib.translate_initial_call(pid)
    m = Atom.to_string(m)

    cond do
      String.starts_with?(m, ["tls_", "ssl", "dtls_"]) -> :ssl
      String.starts_with?(m, ["Elixir.Bandit", "Elixir.ThousandIsland"]) -> :bandit_in
      String.starts_with?(m, ["Elixir.Finch", "Elixir.NimblePool", "Elixir.Mint"]) -> :finch_out
      true -> :other
    end
  end

  # Linux only (the harness is meant to run in the container).
  defp rss do
    case File.read("/proc/self/statm") do
      {:ok, s} -> s |> String.split() |> Enum.at(1) |> String.to_integer() |> Kernel.*(4096)
      _ -> nil
    end
  end

  def pct(sorted, p), do: Enum.at(sorted, max(ceil(p * length(sorted)) - 1, 0))
end
