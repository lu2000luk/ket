defmodule KetWeb.AI.Realtime do
  @moduledoc """
  Realtime sessions (04 §25.7, #169): a WebSocket passthrough between the client and an OpenAI Realtime-compatible
  target (`oa_realtime`, apiType `openai`) or Gemini Live (`gm_live`, apiType `google`), one process per session
  (Bandit's connection process, through `WebSockAdapter`).

    * **Connect.** `KetWeb.AI` authenticates the key (headers, `?key=`, or the `openai-insecure-api-key.<key>`
      subprotocol) before the upgrade. `GET /ai/v1/realtime?model=<model>` resolves the model then (errors are
      HTTP answers in the ingress format's envelope) and the target decides the protocol. On
      `/ai/ws/google.ai.generativelanguage.<version>.GenerativeService.BidiGenerateContent` the model comes from the
      first frame, Gemini's `setup` message (`models/<model>`), unless `?model=` names it. A subprotocol offer is
      answered with `realtime` (or the first offered name without a dot, never the key).
    * **Upstream.** The adapter's `realtime/2` builds the upgrade (provider auth, `openai-beta` forwarded) and
      `Ket.AI.Realtime.Upstream` opens it within `realtime_connect_ms`. Frames pass both ways unchanged (same opcode,
      same bytes) except the Gemini `setup` model, which becomes `models/<upstream model>`. Upstream pings are
      answered here; close codes are passed on (1005/1006/1015 become 1011). A failed connect sends the format's
      error (OpenAI: an `error` event; Gemini: the close reason) and closes with 1011.
    * **Budgets.** `realtime_reserve_micros_per_minute` is reserved in `Ket.AI.Spend` at connect and every minute
      after; at close the reservations are released and `Ket.AI.Observe.record/1` counts the real usage.
    * **Usage and logs.** `Ket.AI.Realtime` sums the provider's token usage and measures audio seconds in and out.
      One `ai_requests` row per session (`model_kind: realtime`, `stream: true`, `http_status: 101`, latency = the
      session length, `finish_reason` `client_closed | upstream_closed | idle_timeout | max_duration`). At log level
      `full` the bodies are the client frames (a JSON array) and the server frames (SSE-framed), with every audio
      and media payload replaced by a `$media` placeholder before capture, so no audio byte is stored or logged.
    * **Limits.** `realtime_idle_ms` (300 s) without a data frame either way and `realtime_max_ms` (60 min) close the
      session (1000, OpenAI clients first get an `error` event with code `idle_timeout` / `max_duration`);
      `realtime_max_frame_bytes` (16 MB) caps one client frame.
    * **Re-check.** Every `realtime_recheck_ms` (60 s) the key must still be live (not revoked or expired) and the
      model must still resolve for it (provider enabled, direct-model toggle on); otherwise the session closes with
      1008 (`unauthenticated`, or the resolve error).

  Request extensions (§2.2) come from the upgrade request's headers, as for HTTP. Telemetry `[:ket, :ai, :request]`
  has `model_kind: :realtime`.
  shortcut: no budget check rejects a session yet (budgets, §10.2, are not built); when they are, `reserve/1` is
  where the check runs at connect and every minute, closing the session with `budget_exceeded`.
  shortcut: the per-minute reservation is a node setting; the catalog's per-model price (#75) replaces it.
  shortcut: a session process killed without `terminate/2` keeps its reservation in this node's counters until the
  window rolls over; the in-flight rows of §20 (`ai_requests_inflight`) cover that when they exist.
  """
  @behaviour WebSock

  import Plug.Conn

  require Logger

  alias Ket.AI.{Adapter, Attempt, Capture, Cost, LogLevel, Observe, Realtime, Snapshot, Spend}
  alias Ket.AI.Formats
  alias Ket.AI.Realtime.Upstream
  alias Ket.Error
  alias KetWeb.AI
  alias KetWeb.AI.Proxy

  @defaults %{
    realtime_idle_ms: 300_000,
    realtime_max_ms: 3_600_000,
    realtime_connect_ms: 10_000,
    realtime_recheck_ms: 60_000,
    realtime_reserve_micros_per_minute: 300_000,
    realtime_max_frame_bytes: 16 * 1024 * 1024,
    max_body_bytes: 32 * 1024 * 1024
  }
  @minute_ms 60_000

  @doc "Authenticated upgrade of `GET /ai/v1/realtime` (`format` nil) or the Gemini Live path (`:gm_live`)."
  @spec upgrade(Plug.Conn.t(), map(), atom() | nil, String.t() | nil, String.t()) :: Plug.Conn.t()
  def upgrade(conn, auth, format, version, rid) do
    cfg = Map.merge(@defaults, Map.new(Application.get_env(:ket, Ket.AI, [])))
    model = conn.query_params["model"]

    st = %{
      rid: rid,
      auth: auth,
      cfg: cfg,
      t0: now_us(),
      ts_ms: System.os_time(:millisecond),
      obs: Proxy.observe_fields(conn, auth, %{body: nil}),
      client_headers: client_headers(conn),
      path_format: format,
      version: version,
      model: nil,
      target: nil,
      adapter: nil,
      format: format
    }

    resolved = if model || format != :gm_live, do: resolve(st, model), else: {:ok, st}

    case resolved do
      {:ok, st} ->
        conn
        |> subprotocol()
        |> WebSockAdapter.upgrade(__MODULE__, st,
          timeout: cfg.realtime_max_ms + @minute_ms,
          max_frame_size: cfg.realtime_max_frame_bytes,
          compress: false
        )

      {:error, e} ->
        AI.error(conn, err_format(format), e, rid)
    end
  rescue
    e in WebSockAdapter.UpgradeError ->
      AI.error(conn, err_format(format), Error.new(:invalid_input, Exception.message(e)), rid)
  end

  defp err_format(:gm_live), do: :gm_gen
  defp err_format(_), do: :oa_chat

  # `openai-beta.realtime-v1` in the subprotocol list is the browser form of the `openai-beta` header
  defp client_headers(conn) do
    beta =
      if Enum.any?(offered(conn), &(&1 == "openai-beta.realtime-v1")) and
           AI.header(conn, "openai-beta") == nil,
         do: [{"openai-beta", "realtime=v1"}],
         else: []

    conn.req_headers ++ beta
  end

  defp offered(conn) do
    conn
    |> get_req_header("sec-websocket-protocol")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
  end

  defp subprotocol(conn) do
    offered = offered(conn)

    pick =
      if "realtime" in offered,
        do: "realtime",
        else: Enum.find(offered, &(not String.contains?(&1, ".")))

    if pick, do: put_resp_header(conn, "sec-websocket-protocol", pick), else: conn
  end

  defp resolve(st, model) do
    snap = Snapshot.get(st.auth.env_id)

    with {:ok, [t | _]} <- Snapshot.resolve(snap, model, st.auth.kind),
         {:ok, adapter} <- adapter(t.provider),
         {:ok, format} <- served(adapter, t, st.path_format) do
      {:ok, %{st | model: model, target: t, adapter: adapter, format: format}}
    end
  end

  defp adapter(p) do
    case Adapter.module(p) do
      {:ok, m} ->
        if Code.ensure_loaded?(m) and function_exported?(m, :realtime, 2),
          do: {:ok, m},
          else: no_realtime(p)

      :error ->
        no_realtime(p)
    end
  end

  defp no_realtime(p),
    do:
      {:error,
       Error.new(
         :unsupported_feature,
         "#{p.slug} (#{p.api_type}) does not serve realtime sessions"
       )}

  defp served(adapter, t, want) do
    case {adapter.formats(t.provider, :realtime, t.upstream_model), want} do
      {[f | _], nil} ->
        {:ok, f}

      {formats, f} when f != nil ->
        if f in formats,
          do: {:ok, f},
          else:
            {:error,
             Error.new(
               :unsupported_feature,
               "#{t.provider.slug} (#{t.provider.api_type}) does not serve Gemini Live; use /ai/v1/realtime"
             )}

      _ ->
        no_realtime(t.provider)
    end
  end

  # --- session --------------------------------------------------------------------------------------------------

  @impl true
  def init(st) do
    Process.send_after(self(), :ket_rt_max, st.cfg.realtime_max_ms)
    Process.send_after(self(), :ket_rt_idle, st.cfg.realtime_idle_ms)

    st =
      Map.merge(st, %{
        up: nil,
        meter: nil,
        level: nil,
        cap_in: nil,
        cap_out: nil,
        reserved: [],
        last: now_ms(),
        first_at: nil,
        end: nil,
        error: nil,
        http_status: nil
      })

    if st.target, do: start(st, []), else: {:ok, st}
  end

  # connects upstream and forwards `first` (the Gemini setup frame that named the model)
  defp start(st, first) do
    p = st.target.provider

    st =
      %{st | meter: Realtime.new(st.format)}
      |> log_level()
      |> reserve()

    Process.send_after(self(), :ket_rt_minute, @minute_ms)
    Process.send_after(self(), :ket_rt_check, st.cfg.realtime_recheck_ms)

    attempt = %Attempt{
      format: st.format,
      upstream_model: st.target.upstream_model,
      client_headers: st.client_headers,
      api_version: st.version,
      stream: true
    }

    with {:ok, req} <- st.adapter.realtime(p, attempt),
         {:ok, up, frames} <- Upstream.connect(req, timeout_ms: st.cfg.realtime_connect_ms) do
      forward_first(%{st | up: up, http_status: 101}, first, frames)
    else
      {:error, %Error{} = e} -> fail(st, e)
      {:error, reason} -> fail(st, connect_error(p, reason))
    end
  end

  # the client frames buffered while connecting go up first, then the provider frames come down
  defp forward_first(st, first, frames) do
    case Enum.reduce_while(first, {:ok, st}, fn f, {:ok, st} -> forward(st, f) end) do
      {:ok, st} -> server(frames, st)
      other -> other
    end
  end

  defp connect_error(p, {:status, s}) when s in [401, 403],
    do: Error.new(:provider_auth_failed, "provider #{p.slug} rejected its key (#{s})")

  defp connect_error(p, {:status, s}),
    do: Error.new(:upstream_error, "provider #{p.slug} refused the realtime session (#{s})")

  defp connect_error(p, :timeout),
    do:
      Error.new(:upstream_timeout, "provider #{p.slug} did not open the realtime session in time")

  defp connect_error(p, {:blocked, why}),
    do: Error.new(:no_healthy_target, "provider #{p.slug}'s address is blocked (#{why})")

  defp connect_error(p, why) when why in [:nxdomain, :invalid_url],
    do: Error.new(:no_healthy_target, "provider #{p.slug}'s base URL does not resolve (#{why})")

  defp connect_error(p, _why),
    do: Error.new(:upstream_error, "could not reach provider #{p.slug}")

  defp log_level(st) do
    snap = Snapshot.get(st.auth.env_id)

    {level, _} =
      LogLevel.resolve(
        snap.settings.log_level,
        st.obs.log_header,
        st.auth.kind,
        nil,
        st.obs.consent_denied
      )

    if level == :full,
      do: %{
        st
        | level: level,
          cap_in: Capture.new(st.cfg.max_body_bytes),
          cap_out: Capture.new(st.cfg.max_body_bytes)
      },
      else: %{st | level: level}
  end

  defp reserve(st) do
    cost = st.cfg.realtime_reserve_micros_per_minute
    ts = System.os_time(:millisecond)
    Spend.reserve(st.auth.env_id, spend_ids(st), ts, cost)
    %{st | reserved: [{ts, cost} | st.reserved]}
  end

  defp spend_ids(st) do
    user =
      case st.obs.app_user_id do
        u when is_binary(u) -> Ket.ID.derive_user(st.auth.env_id, :app_user, u)
        _ -> nil
      end

    %{key: st.auth.key_id, user: user, alias: nil}
  end

  @impl true
  def handle_in({data, opcode: op}, %{up: nil, target: nil} = st) do
    st = touch(st)

    case Realtime.setup_model(Realtime.decode(data)) do
      nil ->
        fail(
          st,
          Error.new(:invalid_input, "the first frame must be a setup message naming the model")
        )

      model ->
        case resolve(st, model) do
          {:ok, st} -> start(st, [{op, data}])
          {:error, e} -> fail(st, e)
        end
    end
  end

  def handle_in({data, opcode: op}, %{up: up} = st) when up != nil do
    case forward(touch(st), {op, data}) do
      {:cont, {:ok, st}} -> {:ok, st}
      {:halt, result} -> result
    end
  end

  def handle_in(_frame, st), do: {:ok, st}

  # one client frame to the provider: `{:cont, {:ok, st}}` or `{:halt, stop}`
  defp forward(st, {op, data}) do
    {meter, term} = Realtime.client(st.meter, data)
    st = %{st | meter: meter}

    data =
      if st.format == :gm_live and is_map(term) and is_map_key(term, "setup"),
        do: IO.iodata_to_binary(:json.encode(Realtime.put_model(term, st.target.upstream_model))),
        else: data

    st = capture_in(st, term, data)

    case Upstream.send_frame(st.up, {op, data}) do
      {:ok, up} -> {:cont, {:ok, %{st | up: up}}}
      {:error, up, _reason} -> {:halt, upstream_failed(%{st | up: up})}
    end
  end

  @impl true
  def handle_control(_frame, st), do: {:ok, st}

  @impl true
  def handle_info(:ket_rt_minute, %{up: up} = st) when up != nil do
    Process.send_after(self(), :ket_rt_minute, @minute_ms)
    {:ok, reserve(st)}
  end

  def handle_info(:ket_rt_check, %{up: up} = st) when up != nil do
    with true <- st.auth[:digest] == nil or Ket.Keys.live?(st.auth.digest),
         {:ok, _} <- resolve(st, st.model) do
      Process.send_after(self(), :ket_rt_check, st.cfg.realtime_recheck_ms)
      {:ok, st}
    else
      false -> fail(st, Error.new(:unauthenticated, "the key was revoked or expired"))
      {:error, e} -> fail(st, e)
    end
  end

  def handle_info(:ket_rt_idle, st) do
    idle = now_ms() - st.last

    if idle >= st.cfg.realtime_idle_ms do
      finish(st, :idle_timeout, "the session was idle too long")
    else
      Process.send_after(self(), :ket_rt_idle, st.cfg.realtime_idle_ms - idle)
      {:ok, st}
    end
  end

  def handle_info(:ket_rt_max, st),
    do: finish(st, :max_duration, "the session reached its maximum duration")

  def handle_info(msg, %{up: up} = st) when up != nil do
    case Upstream.stream(up, msg) do
      :unknown -> {:ok, st}
      {:ok, up, frames} -> server(frames, %{st | up: up})
      {:error, up, _reason} -> upstream_failed(%{st | up: up})
    end
  end

  def handle_info(_msg, st), do: {:ok, st}

  # provider frames to the client, in order
  defp server(frames, st) do
    {out, result} =
      Enum.reduce_while(frames, {[], {:ok, st}}, fn frame, {out, {:ok, st}} ->
        server_frame(frame, out, st)
      end)

    out = Enum.reverse(out)

    case result do
      {:ok, st} when out == [] -> {:ok, st}
      {:ok, st} -> {:push, out, st}
      {:failed, st} -> stop_with(upstream_failed(st), out)
      {:closed, code, reason, st} -> upstream_closed(st, code, reason, out)
    end
  end

  defp server_frame({op, data}, out, st) when op in [:text, :binary] do
    {meter, term} = Realtime.server(st.meter, data)
    st = %{touch(st) | meter: meter, first_at: st.first_at || now_us()}
    {:cont, {[{op, data} | out], {:ok, capture_out(st, term, data)}}}
  end

  defp server_frame({:ping, data}, out, st) do
    case Upstream.send_frame(st.up, {:pong, data}) do
      {:ok, up} -> {:cont, {out, {:ok, %{st | up: up}}}}
      {:error, up, _} -> {:halt, {out, {:failed, %{st | up: up}}}}
    end
  end

  defp server_frame({:pong, _}, out, st), do: {:cont, {out, {:ok, st}}}

  defp server_frame({:close, code, reason}, out, st),
    do: {:halt, {out, {:closed, code, reason, st}}}

  defp stop_with({:stop, r, detail, msgs, st}, out), do: {:stop, r, detail, out ++ msgs, st}

  defp upstream_closed(st, code, reason, out) do
    code = if code in [1005, 1006, 1015] or code < 1000, do: 1011, else: code
    reason = if byte_size(reason) <= 123, do: reason, else: ""
    st = %{st | end: :upstream_closed}
    st = if code in [1000, 1001], do: st, else: %{st | error: :upstream_closed}
    {:stop, :normal, {code, reason}, out, st}
  end

  defp upstream_failed(st) do
    e = Error.new(:upstream_error, "the provider closed the realtime session")
    %{frames: frames} = error_frames(st, e)

    {:stop, :normal, {1011, "upstream error"}, frames,
     %{st | end: :upstream_closed, error: e.code}}
  end

  # a Ket-side failure: the format's error, then close (1011 when it happened upstream, 1008 otherwise)
  defp fail(st, %Error{} = e) do
    code = if e.status >= 500, do: 1011, else: 1008
    %{frames: frames, reason: reason} = error_frames(st, e)

    {:stop, :normal, {code, reason}, frames,
     %{st | error: e.code, http_status: st.http_status || e.status}}
  end

  defp finish(st, why, message) do
    %{frames: frames} = error_frames(st, Error.new(:invalid_input, message), why)
    if st.up, do: Upstream.close(st.up, 1000, "")
    {:stop, :normal, {1000, Atom.to_string(why)}, frames, %{st | end: why, up: nil}}
  end

  # OpenAI clients read errors from an `error` event; Gemini ones from the close reason (≤ 123 bytes)
  defp error_frames(st, e, code \\ nil) do
    reason = cut(e.message, 123)

    frames =
      if st.format == :gm_live,
        do: [],
        else: [
          {:text,
           IO.iodata_to_binary(
             :json.encode(%{
               "type" => "error",
               "event_id" =>
                 "event_ket_" <> Integer.to_string(System.unique_integer([:positive])),
               "error" => %{
                 "type" => if(e.status >= 500, do: "server_error", else: "invalid_request_error"),
                 "code" => Atom.to_string(code || e.code),
                 "message" => Formats.message(e),
                 "param" => nil,
                 "event_id" => nil
               }
             })
           )}
        ]

    %{frames: frames, reason: reason}
  end

  defp touch(st), do: %{st | last: now_ms()}

  # a close reason is at most 123 bytes of valid UTF-8: cut on a codepoint boundary
  @doc false
  def cut(s, n) when byte_size(s) <= n, do: s
  def cut(s, n), do: s |> binary_part(0, n) |> trim_utf8()

  defp trim_utf8(""), do: ""

  defp trim_utf8(b),
    do: if(String.valid?(b), do: b, else: trim_utf8(binary_part(b, 0, byte_size(b) - 1)))

  # --- capture (`full` only, media stripped first) --------------------------------------------------------------

  defp capture_in(%{cap_in: nil} = st, _term, _data), do: st

  defp capture_in(st, term, data) do
    sep = if st.cap_in.size == 0, do: "[", else: ","
    %{st | cap_in: Capture.add(st.cap_in, [sep, log_copy(st, term, data)])}
  end

  defp capture_out(%{cap_out: nil} = st, _term, _data), do: st

  defp capture_out(st, term, data),
    do: %{st | cap_out: Capture.add(st.cap_out, ["data: ", log_copy(st, term, data), "\n\n"])}

  # a frame that is not JSON is logged as its size only
  defp log_copy(st, term, _data) when is_map(term),
    do: :json.encode(Realtime.strip(term, st.format))

  defp log_copy(_st, _term, data),
    do:
      :json.encode(%{
        "$media" => %{"mime" => "application/octet-stream", "bytes" => byte_size(data)}
      })

  # --- close ----------------------------------------------------------------------------------------------------

  @impl true
  def terminate(reason, st) do
    if st[:up], do: Upstream.close(st.up)
    settle(st, reason)
  end

  defp settle(%{target: nil}, _reason), do: :ok

  defp settle(st, reason) do
    ids = spend_ids(st)
    for {ts, cost} <- st.reserved, do: Spend.release(st.auth.env_id, ids, ts, cost)
    fields = settle_fields(st, reason)
    emit(st, fields)
    observe(st, fields)
  end

  defp settle_fields(st, reason) do
    {usage, reported} =
      if st.meter, do: Realtime.usage(st.meter), else: {nil, false}

    finish = st.end || client_end(reason)
    status = settle_status(st)
    t_end = now_us()

    %{
      status: status,
      error: if(status == :ok, do: nil, else: st.error),
      http_status: st.http_status || 502,
      usage: usage,
      usage_estimated: usage != nil and not reported,
      finish_reason: if(status == :error, do: nil, else: Atom.to_string(finish)),
      ttft_us: if(st.first_at, do: st.first_at - st.t0),
      duration_us: t_end - st.t0
    }
  end

  defp settle_status(%{http_status: s}) when s != 101, do: :error
  defp settle_status(%{error: e}) when e != nil, do: :upstream_error
  defp settle_status(_st), do: :ok

  defp client_end(:timeout), do: :idle_timeout
  defp client_end(:shutdown), do: :shutdown
  defp client_end(_remote_or_error), do: :client_closed

  defp emit(st, f) do
    p = st.target.provider

    :telemetry.execute(
      [:ket, :ai, :request],
      %{duration_us: f.duration_us, overhead_us: 0, ttft_us: f.ttft_us},
      %{
        request_id: st.rid,
        org_id: st.auth.org_id,
        env_id: st.auth.env_id,
        key_id: st.auth.key_id,
        key_kind: st.auth.kind,
        model: st.model,
        provider_id: p.id,
        api_type: p.api_type,
        upstream_model: st.target.upstream_model,
        ingress_format: st.format,
        egress_format: st.format,
        model_kind: :realtime,
        translated: false,
        stream: true,
        attempts: 1,
        abort_action: nil,
        status: f.status,
        http_status: f.http_status,
        usage: f.usage,
        usage_estimated: f.usage_estimated,
        finish_reason: f.finish_reason,
        error: f.error
      }
    )
  end

  # after the session: a failure here must not crash the connection process's exit
  defp observe(st, f) do
    p = st.target.provider

    Observe.record(
      Map.merge(st.obs, %{
        request_id: st.rid,
        ts_ms: st.ts_ms,
        org_id: st.auth.org_id,
        env_id: st.auth.env_id,
        key_id: st.auth.key_id,
        key_kind: st.auth.kind,
        model: st.model,
        model_kind: :realtime,
        provider_id: p.id,
        provider_slug: p.slug,
        api_type: p.api_type,
        upstream_model: st.target.upstream_model,
        ingress_format: st.format,
        egress_format: st.format,
        translated: false,
        stream: true,
        attempts: 1,
        status: f.status,
        error: f.error,
        http_status: f.http_status,
        usage: f.usage,
        usage_estimated: f.usage_estimated,
        finish_reason: f.finish_reason,
        prices: Cost.prices(p, st.target.upstream_model),
        duration_us: f.duration_us,
        ttft_us: f.ttft_us,
        overhead_us: 0,
        upstream_us: f.duration_us,
        request_body: request_body(st),
        response: st.cap_out,
        response_kind: :sse
      })
    )

    :ok
  rescue
    e ->
      Logger.warning("AI realtime session #{st.rid} not recorded: #{Exception.message(e)}")
      with %Capture{} = c <- st.cap_out, do: Capture.discard(c)
      :ok
  end

  defp request_body(%{cap_in: nil}), do: nil

  defp request_body(%{cap_in: c}) do
    {bin, _truncated} = Capture.take(c)
    if bin == "", do: "[]", else: bin <> "]"
  end

  defp now_us, do: System.monotonic_time(:microsecond)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
