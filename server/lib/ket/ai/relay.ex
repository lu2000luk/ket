defmodule Ket.AI.Relay do
  @moduledoc """
  The upstream side of the proxy (04 §3.2 step 8, §3.3 step 9): one HTTP/1.1 request on `Mint.HTTP1` in passive
  mode, in the caller's (Bandit's) process, so no process is added per request and backpressure is the socket's.

    * `open/2` sends the request and reads until the response status and headers (bounded by `ttfb_ms`). It takes an
      idle connection from `Ket.AI.Conns` when there is one and retries once on a fresh connection when that reused
      one fails before any response byte (the provider closed it meanwhile). A fresh connection resolves the host
      through `Ket.Egress` (private networks allowed for admin-made providers, OD-29; loopback, link-local and
      metadata blocked unless in `config :ket, Ket.AI, allow_hosts:`), then connects to that address.
    * `read_body/2` buffers a whole body (non-streamed responses and error bodies, capped).
    * `stream/4` hands each `{:data, bin}` to a callback as it arrives (the same binaries, no concatenation), and
      `:ping` when the upstream was silent for `keepalive_ms`, so the caller can keep intermediaries from cutting
      the client stream. It stops after `idle_ms` of silence, or when the callback halts (the connection is then
      closed, which cancels the generation).

  A finished response gives the connection back to `Ket.AI.Conns`; anything else closes it.
  """
  alias Ket.AI.Conns

  @connect_ms 2_000

  defstruct [:conn, :ref, :key, :status, headers: [], pending: [], done: false]

  @type t :: %__MODULE__{}

  @doc """
  Sends `req` (`Ket.AI.Adapter.request/0`). Opts: `ttfb_ms` (until the status and headers). Errors:
  `{:blocked, reason}`, `:invalid_url`, `:nxdomain`, `:timeout`, `{:connect, reason}`, `{:closed, reason}`.
  """
  @spec open(map(), keyword()) :: {:ok, t()} | {:error, term()}
  def open(req, opts) do
    deadline = now() + Keyword.get(opts, :ttfb_ms, 300_000)

    with {:ok, uri} <- Ket.Egress.parse(req.url) do
      key = {String.to_existing_atom(uri.scheme), uri.host, uri.port}
      path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

      req = with_traceparent(req)

      # a pooled connection skipped the address check, so a request barred from private networks dials fresh
      case pooled(req, key) do
        {:ok, conn} -> reuse(conn, uri, key, req, path, deadline)
        :none -> fresh(uri, key, req, path, deadline)
      end
    end
  end

  # 13 §12.2: the provider sees the request's trace and the attempt's span (a caller's own traceparent stays)
  defp with_traceparent(req) do
    case Ket.Trace.traceparent() do
      nil ->
        req

      tp ->
        if List.keymember?(req.headers, "traceparent", 0),
          do: req,
          else: %{req | headers: req.headers ++ [{"traceparent", tp}]}
    end
  end

  defp pooled(req, key),
    do: if(Map.get(req, :allow_private, true), do: Conns.checkout(key), else: :none)

  # a reused connection the provider closed meanwhile is retried once on a fresh one
  defp reuse(conn, uri, key, req, path, deadline) do
    Ket.Trace.span("net.connect", %{"net.reused" => true}, fn -> :ok end)

    case start(conn, key, req, path, deadline) do
      {:error, {:closed, _}} -> fresh(uri, key, req, path, deadline)
      other -> other
    end
  end

  defp fresh(uri, key, req, path, deadline) do
    allow = Keyword.get(Application.get_env(:ket, Ket.AI, []), :allow_hosts, [])

    private = Map.get(req, :allow_private, true)

    with {:ok, ip} <- Ket.Egress.resolve(uri, allow_private: private, allow_hosts: allow) do
      opts = [
        hostname: uri.host,
        mode: :passive,
        transport_opts: [timeout: min(@connect_ms, max(deadline - now(), 1))]
      ]

      connect = fn -> Mint.HTTP1.connect(elem(key, 0), ip, uri.port, opts) end

      case Ket.Trace.span("net.connect", %{"server.address" => uri.host}, connect) do
        {:ok, conn} -> start(conn, key, req, path, deadline)
        {:error, e} -> {:error, {:connect, reason(e)}}
      end
    end
  end

  # 13 §15.1: `http.send` (request out) and `http.ttfb` (sent → status line and headers)
  defp start(conn, key, req, path, deadline) do
    send = fn -> Mint.HTTP1.request(conn, req.method, path, req.headers, req.body) end

    case Ket.Trace.span("http.send", send) do
      {:ok, conn, ref} ->
        Ket.Trace.span("http.ttfb", fn ->
          head(%__MODULE__{conn: conn, ref: ref, key: key}, deadline)
        end)

      {:error, conn, e} ->
        Mint.HTTP.close(conn)
        {:error, {:closed, reason(e)}}
    end
  end

  # until status and headers; later responses of the same read stay in `pending`
  defp head(r, deadline) do
    case r.pending do
      [] ->
        with {:ok, r} <- recv(r, deadline - now()), do: head(r, deadline)

      [{:status, ref, s} | rest] when ref == r.ref ->
        head(status(%{r | pending: rest}, s), deadline)

      [{:headers, ref, h} | rest] when ref == r.ref ->
        headers(%{r | pending: rest}, h, deadline)

      [{:error, ref, e} | _] when ref == r.ref ->
        Mint.HTTP.close(r.conn)
        {:error, {:closed, reason(e)}}

      [_ | rest] ->
        head(%{r | pending: rest}, deadline)
    end
  end

  # an informational (1xx) status is skipped
  defp status(r, s) when s in 100..199, do: r
  defp status(r, s), do: %{r | status: s}

  # informational (1xx) headers come before any final status
  defp headers(%{status: nil} = r, _h, deadline), do: head(r, deadline)
  defp headers(r, h, _deadline), do: {:ok, %{r | headers: r.headers ++ h}}

  defp recv(_r, ms) when ms <= 0, do: {:error, :timeout}

  defp recv(r, ms) do
    case Mint.HTTP.recv(r.conn, 0, ms) do
      {:ok, conn, responses} ->
        {:ok, %{r | conn: conn, pending: r.pending ++ responses}}

      {:error, conn, %Mint.TransportError{reason: :timeout}, _} ->
        Mint.HTTP.close(conn)
        {:error, :timeout}

      {:error, conn, e, _} ->
        Mint.HTTP.close(conn)
        {:error, {:closed, reason(e)}}
    end
  end

  @doc """
  The whole body, at most `max` bytes (`{:error, :too_large}` beyond), within `timeout_ms`. The connection is
  released either way.
  """
  @spec read_body(t(), pos_integer(), pos_integer()) :: {:ok, binary()} | {:error, term()}
  def read_body(r, max, timeout_ms \\ 300_000) do
    deadline = now() + timeout_ms

    result =
      stream_loop(
        r,
        [],
        fn
          {:data, bin}, acc ->
            acc = [acc | bin]

            cond do
              IO.iodata_length(acc) > max -> {:halt, :too_large}
              # a byte dripped every < 1 s never yields a :ping, so the total deadline is checked here too
              now() > deadline -> {:halt, :timeout}
              true -> {:cont, acc}
            end

          :ping, acc ->
            if now() > deadline, do: {:halt, :timeout}, else: {:cont, acc}
        end,
        1_000,
        timeout_ms
      )

    case result do
      {:ok, acc} -> {:ok, IO.iodata_to_binary(acc)}
      {:halted, reason} -> {:error, reason}
      {:error, reason, _} -> {:error, reason}
    end
  end

  @doc """
  Streams the body into `fun.(event, acc)` (`{:data, bin}` or `:ping`), which returns `{:cont, acc}` or
  `{:halt, acc}`. Opts: `keepalive_ms` (default 15 s), `idle_ms` (silence that ends the stream, default 300 s).
  Returns `{:ok, acc}` at the response end, `{:halted, acc}` when `fun` halted, `{:error, reason, acc}` when the
  upstream failed or went silent (`:timeout`).
  """
  @spec stream(t(), acc, (term(), acc -> {:cont, acc} | {:halt, acc}), keyword()) ::
          {:ok, acc} | {:halted, acc} | {:error, term(), acc}
        when acc: term()
  def stream(r, acc, fun, opts \\ []) do
    stream_loop(
      r,
      acc,
      fun,
      Keyword.get(opts, :keepalive_ms, 15_000),
      Keyword.get(opts, :idle_ms, 300_000)
    )
  end

  defp stream_loop(r, acc, fun, keepalive, idle), do: loop(r, acc, fun, keepalive, idle, now())

  defp loop(%{pending: []} = r, acc, fun, keepalive, idle, last) do
    wait = min(keepalive, max(last + idle - now(), 0))

    case Mint.HTTP.recv(r.conn, 0, max(wait, 1)) do
      {:ok, conn, responses} ->
        loop(%{r | conn: conn, pending: responses}, acc, fun, keepalive, idle, now())

      {:error, conn, %Mint.TransportError{reason: :timeout}, _} ->
        silent(%{r | conn: conn}, acc, fun, keepalive, idle, last)

      {:error, conn, e, _} ->
        Mint.HTTP.close(conn)
        {:error, {:closed, reason(e)}, acc}
    end
  end

  defp loop(%{pending: [resp | rest]} = r, acc, fun, keepalive, idle, last) do
    r = %{r | pending: rest}
    ref = r.ref

    case resp do
      {:data, ^ref, bin} ->
        case fun.({:data, bin}, acc) do
          {:cont, acc} -> loop(r, acc, fun, keepalive, idle, last)
          {:halt, acc} -> halt(r, acc)
        end

      {:done, ^ref} ->
        Conns.checkin(r.key, r.conn)
        {:ok, acc}

      {:error, ^ref, e} ->
        Mint.HTTP.close(r.conn)
        {:error, {:closed, reason(e)}, acc}

      _ ->
        loop(r, acc, fun, keepalive, idle, last)
    end
  end

  # a recv timeout: give up after `idle` of silence, else let the caller ping
  defp silent(r, acc, fun, keepalive, idle, last) do
    if now() - last >= idle do
      Mint.HTTP.close(r.conn)
      {:error, :timeout, acc}
    else
      case fun.(:ping, acc) do
        {:cont, acc} -> loop(r, acc, fun, keepalive, idle, last)
        {:halt, acc} -> halt(r, acc)
      end
    end
  end

  defp halt(r, acc) do
    Mint.HTTP.close(r.conn)
    {:halted, acc}
  end

  @doc "Closes the connection without reading the rest of the response."
  @spec close(t()) :: :ok
  def close(r) do
    Mint.HTTP.close(r.conn)
    :ok
  end

  defp reason(%{reason: reason}), do: reason
  defp reason(other), do: other

  defp now, do: System.monotonic_time(:millisecond)
end
