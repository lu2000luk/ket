defmodule Ket.AI.Realtime.Upstream do
  @moduledoc """
  The provider side of a realtime session (04 §25.7): one WebSocket on `Mint.HTTP1` with `Mint.WebSocket`, owned by
  the session process.

    * `connect/2` resolves the host through `Ket.Egress` like `Ket.AI.Relay` (private networks allowed for
      admin-made providers, loopback only via `config :ket, Ket.AI, allow_hosts:`), sends the upgrade from an
      adapter's `realtime/2` request and reads the handshake in passive mode within `timeout_ms`, then switches
      the socket to active mode. Frames that came with the handshake are returned with the connection.
    * `stream/2` turns a socket message into frames (`{:text | :binary | :ping | :pong, data}`,
      `{:close, code, reason}`; a socket closed without a close frame gives `{:close, 1006, ""}`), `:unknown` for
      any other message.
    * `send_frame/2` writes one (masked) frame; `close/3` sends a close frame and closes the socket.

  Errors: `{:blocked, reason}`, `:invalid_url`, `:nxdomain`, `:timeout`, `{:connect, reason}`,
  `{:closed, reason}`, `{:status, http_status}` (the provider refused the upgrade), `{:handshake, reason}`.
  """
  defstruct [:conn, :ref, :ws]

  @type t :: %__MODULE__{}
  @type frame ::
          {:text | :binary | :ping | :pong, binary()} | {:close, non_neg_integer(), binary()}

  @doc "Opens the WebSocket of `req` (`Ket.AI.Adapter.request/0`, an `http(s)` URL). Opts: `timeout_ms` (10 s)."
  @spec connect(map(), keyword()) :: {:ok, t(), [frame()]} | {:error, term()}
  def connect(req, opts \\ []) do
    deadline = now() + Keyword.get(opts, :timeout_ms, 10_000)
    allow = Keyword.get(Application.get_env(:ket, Ket.AI, []), :allow_hosts, [])

    with {:ok, uri} <- Ket.Egress.parse(req.url),
         {:ok, ip} <- Ket.Egress.resolve(uri, allow_private: true, allow_hosts: allow),
         {:ok, conn} <- open(uri, ip, deadline),
         {:ok, conn, ref} <- upgrade(conn, uri, req.headers),
         {:ok, conn, head} <-
           head(conn, ref, deadline, %{status: nil, headers: [], data: [], done: false}),
         {:ok, conn, ws} <- accept(conn, ref, head) do
      activate(conn, ref, ws, head.data)
    end
  end

  defp activate(conn, ref, ws, data) do
    case Mint.HTTP.set_mode(conn, :active) do
      {:ok, conn} ->
        up = %__MODULE__{conn: conn, ref: ref, ws: ws}

        case decode(up, IO.iodata_to_binary(data)) do
          {:ok, up, frames} -> {:ok, up, frames}
          {:error, up, reason} -> close_conn(up.conn, {:handshake, reason})
        end

      {:error, e} ->
        close_conn(conn, {:closed, reason(e)})
    end
  end

  defp open(uri, ip, deadline) do
    scheme = if uri.scheme == "https", do: :https, else: :http

    opts = [
      hostname: uri.host,
      mode: :passive,
      transport_opts: [timeout: max(deadline - now(), 1)]
    ]

    case Mint.HTTP1.connect(scheme, ip, uri.port, opts) do
      {:ok, conn} -> {:ok, conn}
      {:error, e} -> {:error, {:connect, reason(e)}}
    end
  end

  defp upgrade(conn, uri, headers) do
    scheme = if uri.scheme == "https", do: :wss, else: :ws
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

    case Mint.WebSocket.upgrade(scheme, conn, path, headers) do
      {:ok, conn, ref} -> {:ok, conn, ref}
      {:error, conn, e} -> close_conn(conn, {:closed, reason(e)})
    end
  end

  # status and headers of the upgrade response; with a 101 also any frame bytes that came with it
  defp head(conn, ref, deadline, acc) do
    ms = deadline - now()

    if ms <= 0,
      do: close_conn(conn, :timeout),
      else: recv_head(conn, ref, deadline, acc, ms)
  end

  defp recv_head(conn, ref, deadline, acc, ms) do
    case Mint.HTTP.recv(conn, 0, ms) do
      {:ok, conn, responses} ->
        acc = Enum.reduce(responses, acc, &response(&1, &2, ref))

        if acc.done or (acc.status not in [nil, 101] and acc.headers != []),
          do: {:ok, conn, acc},
          else: head(conn, ref, deadline, acc)

      {:error, conn, %Mint.TransportError{reason: :timeout}, _} ->
        close_conn(conn, :timeout)

      {:error, conn, e, _} ->
        close_conn(conn, {:closed, reason(e)})
    end
  end

  defp response({:status, ref, s}, acc, ref), do: %{acc | status: s}
  defp response({:headers, ref, h}, acc, ref), do: %{acc | headers: acc.headers ++ h}
  defp response({:data, ref, d}, acc, ref), do: %{acc | data: [acc.data | d]}
  defp response({:done, ref}, acc, ref), do: %{acc | done: true}
  defp response(_other, acc, _ref), do: acc

  defp accept(conn, ref, %{status: 101} = head) do
    case Mint.WebSocket.new(conn, ref, 101, head.headers) do
      {:ok, conn, ws} -> {:ok, conn, ws}
      {:error, conn, e} -> close_conn(conn, {:handshake, reason(e)})
    end
  end

  defp accept(conn, _ref, head), do: close_conn(conn, {:status, head.status})

  @doc "The frames in a socket message of this connection, or `:unknown`."
  @spec stream(t(), term()) :: {:ok, t(), [frame()]} | {:error, t(), term()} | :unknown
  def stream(up, msg) do
    case Mint.WebSocket.stream(up.conn, msg) do
      :unknown ->
        :unknown

      {:ok, conn, responses} ->
        data = for {:data, ref, d} <- responses, ref == up.ref, do: d
        up |> Map.put(:conn, conn) |> decode(IO.iodata_to_binary(data)) |> closed_frame()

      {:error, conn, e, _} ->
        {:error, %{up | conn: conn}, reason(e)}
    end
  end

  # a socket closed without a close frame
  defp closed_frame({:ok, up, frames}) do
    if Mint.HTTP.open?(up.conn),
      do: {:ok, up, frames},
      else: {:ok, up, frames ++ [{:close, 1006, ""}]}
  end

  defp closed_frame(error), do: error

  defp decode(up, ""), do: {:ok, up, []}

  defp decode(up, data) do
    case Mint.WebSocket.decode(up.ws, data) do
      {:ok, ws, frames} ->
        case Enum.find(frames, &match?({:error, _}, &1)) do
          nil -> {:ok, %{up | ws: ws}, frames}
          {:error, e} -> {:error, %{up | ws: ws}, e}
        end

      {:error, ws, e} ->
        {:error, %{up | ws: ws}, e}
    end
  end

  @doc "Sends one frame."
  @spec send_frame(t(), frame()) :: {:ok, t()} | {:error, t(), term()}
  def send_frame(up, frame) do
    with {:ok, ws, data} <- Mint.WebSocket.encode(up.ws, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(up.conn, up.ref, data) do
      {:ok, %{up | ws: ws, conn: conn}}
    else
      {:error, %Mint.WebSocket{} = ws, e} -> {:error, %{up | ws: ws}, reason(e)}
      {:error, conn, e} -> {:error, %{up | conn: conn}, reason(e)}
    end
  end

  @doc "Sends a close frame (best effort) and closes the socket."
  @spec close(t(), non_neg_integer(), binary()) :: :ok
  def close(up, code \\ 1000, reason \\ "") do
    if Mint.HTTP.open?(up.conn), do: send_frame(up, {:close, code, reason})
    Mint.HTTP.close(up.conn)
    :ok
  end

  defp close_conn(conn, error) do
    Mint.HTTP.close(conn)
    {:error, error}
  end

  defp reason(%{reason: reason}), do: reason
  defp reason(other), do: other

  defp now, do: System.monotonic_time(:millisecond)
end
