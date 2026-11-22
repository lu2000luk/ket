defmodule KetWeb.Edge.ComputedSocket do
  @moduledoc """
  `GET /c/v1/socket` (02 §11.3): computed value push over a plain WebSocket (Bandit through `WebSockAdapter`), with
  the semantics of `KetWeb.Edge.ComputedStream`. JSON text frames:

  | client | |
  |---|---|
  | `{"op":"auth","key":"ket_pk_…","token":"…"?}` | must be the first frame (within 10 s; no secrets in the URL). Sent again later (same env) it replaces the key and user token, e.g. after `token_expired` |
  | `{"op":"sub","keys":[…],"user":"…"?}` | subscribes and answers the current value of every listed key (also already-subscribed ones) |
  | `{"op":"unsub","keys":[…],"user":"…"?}` | |

  | server | |
  |---|---|
  | `{"op":"value","key","user","value","version","updated_at","expires_at"}` | `value: null` for a missing or deleted value |
  | `{"op":"error","code","message","key"?,"user"?}` | a rejected frame or `sub` (nothing subscribed), or a pair dropped later (`token_expired`, `forbidden`); a failed `auth` closes the socket (1008) |

  The server pings every heartbeat; a connection with no frame (pong included) for 90 s is closed. A connection that
  sends data frames faster than `frame_rate` per second (burst `frame_burst`), or an invalid frame before `auth`, is
  closed (1008). A `sub`/`unsub` lists at most 100 keys.
  """
  @behaviour WebSock

  alias Ket.Keys
  alias KetWeb.Edge.ComputedStream, as: Stream

  @doc "Upgrades the request; `ip` is the client address the caps count."
  def upgrade(conn, ip) do
    WebSockAdapter.upgrade(conn, __MODULE__, %{ip: ip},
      timeout: Stream.config(:idle_ms),
      max_frame_size: 65_536
    )
  rescue
    e in WebSockAdapter.UpgradeError ->
      KetWeb.Problem.send(conn, Ket.Error.new(:invalid_input, Exception.message(e)))
  end

  @impl true
  def init(state) do
    Process.send_after(self(), :ket_cmp_auth_timeout, Stream.config(:auth_timeout_ms))

    {:ok,
     Map.merge(state, %{
       stream: nil,
       started: System.monotonic_time(),
       tokens: Stream.config(:frame_burst),
       at: System.monotonic_time(:millisecond)
     })}
  end

  @impl true
  def handle_in(frame, st) do
    case take(st) do
      {:ok, st} -> handle_frame(frame, st)
      :error -> close(error(:rate_limited, "too many frames"), st)
    end
  end

  defp handle_frame({text, opcode: :text}, st) do
    case Jason.decode(text) do
      {:ok, %{"op" => op} = frame} -> op(op, frame, st)
      _ -> invalid_frame("frames are JSON objects with an op", st)
    end
  end

  defp handle_frame(_binary, st), do: invalid_frame("frames are JSON text", st)

  defp invalid_frame(msg, %{stream: nil} = st), do: close(error(:invalid_input, msg), st)
  defp invalid_frame(msg, st), do: reply([error(:invalid_input, msg)], st)

  # token bucket: `frame_rate` frames per second, at most `frame_burst` banked
  defp take(st) do
    now = System.monotonic_time(:millisecond)

    tokens =
      min(
        Stream.config(:frame_burst),
        st.tokens + (now - st.at) * Stream.config(:frame_rate) / 1000
      )

    if tokens >= 1, do: {:ok, %{st | tokens: tokens - 1, at: now}}, else: :error
  end

  @impl true
  def handle_control(_pong, st), do: {:ok, st}

  @impl true
  def handle_info(:ket_cmp_auth_timeout, %{stream: nil} = st),
    do: close(error(:unauthenticated, "auth must be the first frame"), st)

  def handle_info({:computed_changed, msg}, %{stream: s} = st) when s != nil,
    do: {:ok, %{st | stream: Stream.changed(s, msg)}}

  def handle_info(:ket_cmp_flush, %{stream: s} = st) when s != nil do
    {s, out} = Stream.flush(s)
    reply(Enum.map(out, &frame/1), %{st | stream: s})
  end

  def handle_info(:ket_cmp_heartbeat, %{stream: s} = st) when s != nil do
    Stream.heartbeat()

    case Stream.recheck(s) do
      {:close, err} ->
        close(Map.put(err, :op, "error"), st)

      {s, out} ->
        reply([{:ping, ""} | Enum.map(out, &frame/1)], %{st | stream: s})
    end
  end

  def handle_info(_msg, st), do: {:ok, st}

  @impl true
  def terminate(_reason, %{stream: %{auth: auth}} = st),
    do: Stream.release(auth, :ws, st.started)

  def terminate(_reason, _st), do: :ok

  # --- frames --------------------------------------------------------------------------------------------------

  defp op("auth", %{"key" => key} = f, st) when is_binary(key) do
    token = if is_binary(f["token"]), do: f["token"]

    with {:ok, k} <- Keys.authenticate_public(key, st.ip),
         auth = Map.merge(k, %{token: key, ip: st.ip, user_token: token}),
         {:ok, s, out} <- authenticate(st, auth) do
      reply(Enum.map(out, &frame/1), %{st | stream: s})
    else
      {:error, %Ket.Error{} = e} -> close(error(e.code, e.message), st)
      _ -> close(error(:unauthenticated, "a ket_pk_ or ket_sk_ key is required"), st)
    end
  end

  defp op(_op, _f, %{stream: nil} = st),
    do: close(error(:unauthenticated, "auth must be the first frame"), st)

  defp op("sub", f, st) do
    with {:ok, pairs} <- pairs(f),
         {:ok, s, payloads} <- Stream.subscribe(st.stream, pairs) do
      reply(Enum.map(payloads, &frame({:value, &1})), %{st | stream: s})
    else
      {:error, e} -> reply([error(e.code, e.message)], st)
    end
  end

  defp op("unsub", f, st) do
    case pairs(f) do
      {:ok, pairs} -> {:ok, %{st | stream: Stream.unsubscribe(st.stream, pairs)}}
      {:error, e} -> reply([error(e.code, e.message)], st)
    end
  end

  defp op(_op, _f, st), do: reply([error(:invalid_input, "unknown op")], st)

  # the first auth admits the connection; a later one must stay in the same env and is admitted again for its key
  defp authenticate(%{stream: nil} = st, auth) do
    with :ok <- Stream.admit(auth, st.ip, :ws) do
      Stream.heartbeat()
      {:ok, Stream.new(auth), []}
    end
  end

  defp authenticate(%{stream: s} = st, auth) do
    if auth.env_id == s.auth.env_id,
      do: Stream.reauth(s, auth, st.ip),
      else: {:error, Ket.Error.new(:forbidden, "a socket stays in one environment")}
  end

  defp pairs(%{"keys" => keys} = f) when is_list(keys) and length(keys) <= 100 do
    user = f["user"]

    if is_nil(user) or (is_binary(user) and byte_size(user) in 1..512),
      do: {:ok, Enum.map(keys, &{&1, user})},
      else: {:error, Ket.Error.new(:invalid_input, "user must be an app user id (1..512 bytes)")}
  end

  defp pairs(_f),
    do: {:error, Ket.Error.new(:invalid_input, "keys must be a list of at most 100 keys")}

  defp frame({:value, p}), do: {:text, Jason.encode!(Map.put(p, :op, "value"))}
  defp frame({:error, err}), do: {:text, Jason.encode!(Map.put(err, :op, "error"))}

  defp error(code, message), do: frame({:error, %{code: code, message: message}})

  defp reply([], st), do: {:ok, st}
  defp reply(frames, st), do: {:push, frames, st}

  defp close({:text, _} = frame, st), do: {:stop, :normal, {1008, "closed"}, [frame], st}
  defp close(err, st), do: close(frame({:error, err}), st)
end
