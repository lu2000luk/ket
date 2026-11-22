defmodule KetWeb.AI.Proxy do
  @moduledoc """
  The request lifecycle of 04 §3.2 / §3.3 for passthrough (the ingress format is one the target serves natively):
  read the body (capped), parse (`Ket.AI.Formats`), resolve the model in the env snapshot (`Ket.AI.Snapshot`, one ETS
  read), build the upstream request (`Ket.AI.Adapter`), relay it (`Ket.AI.Relay`) and answer with Ket's headers.

  When the target does not serve the ingress format, the request is translated (#74, 04 §5): `Ket.AI.Translate`
  picks the target's preferred format, maps the body through the IR with the parameter matrix (mode from
  `ket-translation`), and the response comes back through the IR (`Ket.AI.Translate.Stream` for SSE). Usage is read
  from the upstream bytes in the egress format; `x-ket-dropped-params`, `x-ket-clamped-params` and `ket-warning`
  report what translation changed. `count_tokens` to an Anthropic or Gemini target is translated to its endpoint.

    * Non-streamed: the body is buffered (`max_body_bytes`, 32 MB) and sent unchanged; usage comes from
      `Ket.AI.Usage.extract/2`.
    * Streamed: client headers go out on the upstream's first 2xx, then every upstream chunk is written as is and fed
      to `Ket.AI.SSE.Scan`. A silent upstream gets `: ping` comments every `keepalive_ms` (15 s). A mid-stream
      failure ends the stream with the format's error event (§3.5).
    * Client abort (§3.6): `cancel` closes the upstream connection (usage estimated); `drain` keeps reading to EOF
      or `drain_max_ms` (300 s; `drain_cut`) with exact usage. The action comes from `ket-on-client-abort` (`sk`
      only), else the direct-model row, else `cancel`.
    * Errors before the first byte (§7.7): `401/403` from the provider → `502 provider_auth_failed`; `429` with
      `retry-after` ≤ 2 s is retried on the same target up to `max_attempts` (3); any other upstream error is passed
      through with its status and body; transport failures → `upstream_error` (502) / `upstream_timeout` (504).

  Every request ends with the telemetry event `[:ket, :ai, :request]` (measurements `duration_us`, `overhead_us`
  (Ket's own time, §3.2), `ttft_us`; metadata ids, formats, `status`, `abort_action`, `usage`, `usage_estimated`,
  `finish_reason`), which the `ai_requests` writer (#79) consumes.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  shortcut: these are node settings; per-alias and per-env values (04 §3.6, §7.7) plug in with #75/#80.
  """
  import Plug.Conn

  alias Ket.AI.{Adapter, Attempt, Formats, Relay, Snapshot, Translate, Usage}
  alias Ket.AI.Adapter.Custom
  alias Ket.AI.SSE.Scan
  alias Ket.AI.Translate.Stream, as: TStream
  alias Ket.Error
  alias KetWeb.AI

  @defaults %{
    keepalive_ms: 15_000,
    ttfb_timeout_ms: 300_000,
    idle_timeout_ms: 300_000,
    drain_max_ms: 300_000,
    max_body_bytes: 32 * 1024 * 1024,
    max_attempts: 3
  }
  @error_body_max 1_048_576

  @doc "Proxies one chat request of ingress `format` for the authenticated key `auth`."
  @spec call(Plug.Conn.t(), map(), atom(), keyword(), String.t()) :: Plug.Conn.t()
  def call(conn, auth, format, opts, rid) do
    t0 = now_us()
    cfg = config(conn)

    case read_all(conn, cfg.max_body_bytes, [], 0) do
      {:ok, raw, conn} ->
        case prepare(conn, auth, format, raw, opts) do
          {:ok, ctx} -> dispatch(conn, Map.merge(ctx, %{cfg: cfg, rid: rid, t0: t0, auth: auth}))
          {:error, e} -> AI.error(conn, format, e, rid)
        end

      {:error, e, conn} ->
        AI.error(conn, format, e, rid)
    end
  end

  defp config(conn) do
    cfg = Map.merge(@defaults, Map.new(Application.get_env(:ket, Ket.AI, [])))

    case Integer.parse(AI.header(conn, "ket-timeout-ms") || "") do
      {ms, ""} when ms > 0 ->
        %{
          cfg
          | ttfb_timeout_ms: min(ms, cfg.ttfb_timeout_ms),
            idle_timeout_ms: min(ms, cfg.idle_timeout_ms)
        }

      _ ->
        cfg
    end
  end

  defp read_all(conn, max, acc, size) do
    case read_body(conn, length: 1_048_576, read_length: 65_536, read_timeout: 15_000) do
      {:ok, data, conn} when size + byte_size(data) <= max ->
        {:ok, IO.iodata_to_binary([acc | data]), conn}

      {:more, data, conn} when size + byte_size(data) <= max ->
        read_all(conn, max, [acc | data], size + byte_size(data))

      {_, _, conn} ->
        {:error, Error.new(:payload_too_large, "the request body is over #{max} bytes"), conn}

      {:error, _} ->
        {:error, Error.new(:request_timeout, "the request body did not arrive in time"), conn}
    end
  end

  defp prepare(conn, auth, format, raw, opts) do
    with {:ok, req} <- Formats.parse(format, raw, opts),
         snap = Snapshot.get(auth.env_id),
         {:ok, [t | _]} <- Snapshot.resolve(snap, req.model, auth.kind),
         {:ok, adapter} <- adapter(t.provider) do
      # a custom provider's script takes every client format (04 §4.4)
      formats =
        if adapter == Custom, do: [], else: adapter.formats(t.provider, :chat, t.upstream_model)

      native = adapter == Custom or format in formats

      {:ok,
       %{
         req: req,
         target: t,
         adapter: adapter,
         native: native,
         egress: Translate.pick_format(format, formats),
         translated: false,
         notes: nil,
         mode: Translate.mode(AI.header(conn, "ket-translation"), req.model),
         abort: abort_action(conn, auth, t),
         attempt: %Attempt{
           format: format,
           upstream_model: t.upstream_model,
           body: req.body,
           op: req.op,
           stream: req.stream,
           client_headers: conn.req_headers,
           conversation_id: AI.header(conn, "ket-conversation-id")
         }
       }}
    end
  end

  defp adapter(%{api_type: :custom}), do: {:ok, Custom}
  defp adapter(p), do: Adapter.module(p)

  defp abort_action(conn, auth, t) do
    case {auth.kind, AI.header(conn, "ket-on-client-abort")} do
      {:sk, "drain"} -> :drain
      {:sk, "cancel"} -> :cancel
      _ -> t.on_client_abort || :cancel
    end
  end

  # count_tokens: native, or translated to the target's own count endpoint, else an estimate (04 §2.1)
  defp dispatch(conn, %{req: %{op: :count_tokens}} = ctx) do
    api = ctx.target.provider.api_type

    cond do
      ctx.native and api in [:anthropic, :google] ->
        attempt(conn, ctx, 1)

      api in [:anthropic, :google] ->
        egress = if api == :anthropic, do: :an_msg, else: :gm_gen

        case Translate.count_request(ctx.req, egress, translate_target(ctx)) do
          {:ok, body} -> attempt(conn, translated(ctx, egress, body, nil), 1)
          {:error, e} -> fail(conn, ctx, e, 1)
        end

      true ->
        estimate(conn, ctx)
    end
  end

  defp dispatch(conn, %{native: true} = ctx), do: attempt(conn, ctx, 1)

  # 04 §5: ingress -> IR -> the target's preferred format
  defp dispatch(conn, %{egress: nil} = ctx) do
    e =
      Error.new(
        :unsupported_feature,
        "#{ctx.target.provider.slug} (#{ctx.target.provider.api_type}) serves no chat format Ket translates to"
      )

    fail(conn, ctx, e, 1)
  end

  defp dispatch(conn, ctx) do
    case Translate.request(ctx.req, ctx.egress, translate_target(ctx), ctx.mode) do
      {:ok, %{body: body, notes: notes}} ->
        attempt(conn, translated(ctx, ctx.egress, body, notes), 1)

      {:error, e} ->
        fail(conn, ctx, e, 1)
    end
  end

  defp translate_target(ctx) do
    p = ctx.target.provider
    %{api_type: p.api_type, upstream_model: ctx.target.upstream_model, slug: p.slug}
  end

  defp translated(ctx, egress, body, notes),
    do: %{
      ctx
      | egress: egress,
        translated: true,
        notes: notes,
        attempt: %{ctx.attempt | format: egress, body: body}
    }

  defp estimate(conn, ctx) do
    n = ctx.req.est_input_tokens

    body =
      if ctx.req.format == :gm_gen,
        do: %{"totalTokens" => n},
        else: %{"input_tokens" => n}

    conn
    |> put_resp_header("ket-estimated", "1")
    |> put_resp_content_type("application/json")
    |> send_resp(200, :json.encode(body))
  end

  defp attempt(conn, %{adapter: Custom} = ctx, n), do: custom_attempt(conn, ctx, n)

  defp attempt(conn, ctx, n) do
    p = ctx.target.provider

    case ctx.adapter.build(p, %{ctx.attempt | n: n}, ctx.req.raw) do
      {:ok, upstream} ->
        t_sent = now_us()

        case Relay.open(upstream, ttfb_ms: ctx.cfg.ttfb_timeout_ms) do
          {:ok, %{status: s} = r} when s in 200..299 ->
            if ctx.req.stream,
              do: stream(conn, ctx, r, n, t_sent),
              else: whole(conn, ctx, r, n, t_sent)

          {:ok, r} ->
            upstream_error(conn, ctx, r, n)

          {:error, reason} ->
            fail(conn, ctx, transport_error(p, reason), n)
        end

      {:error, e} ->
        fail(conn, ctx, e, n)
    end
  end

  defp transport_error(_p, :timeout),
    do: Error.new(:upstream_timeout, "the provider did not answer in time")

  defp transport_error(p, {:blocked, why}),
    do: Error.new(:no_healthy_target, "provider #{p.slug}'s address is blocked (#{why})")

  defp transport_error(p, why) when why in [:nxdomain, :invalid_url],
    do: Error.new(:no_healthy_target, "provider #{p.slug}'s base URL does not resolve (#{why})")

  defp transport_error(p, _why),
    do: Error.new(:upstream_error, "could not reach provider #{p.slug}")

  defp upstream_error(conn, ctx, r, n) do
    body =
      case Relay.read_body(r, @error_body_max, 10_000) do
        {:ok, b} -> b
        {:error, _} -> ""
      end

    case ctx.adapter.classify_error(r.status, r.headers, body) do
      {:retry, _, ms} when n < ctx.cfg.max_attempts ->
        if ms > 0, do: Process.sleep(ms)
        attempt(conn, ctx, n + 1)

      {:fatal, :provider_auth_failed, _} ->
        fail(
          conn,
          ctx,
          Error.new(
            :provider_auth_failed,
            "provider #{ctx.target.provider.slug} rejected its key (#{r.status})"
          ),
          n
        )

      {_, code, _} ->
        {ctype, body} =
          if ctx.translated,
            do:
              {"application/json",
               Translate.error(ctx.egress, ctx.req.format, r.status, body, ctx.rid)},
            else: {content_type(r.headers, "application/json"), body}

        conn =
          conn
          |> ket_headers(ctx, r, n)
          |> put_resp_header("content-type", ctype)
          |> send_resp(r.status, body)

        emit(ctx, n, %{status: :upstream_error, error: code, http_status: r.status}, now_us(), 0)
        conn
    end
  end

  defp fail(conn, ctx, %Error{} = e, n) do
    conn = AI.error(conn, ctx.req.format, e, ctx.rid)
    emit(ctx, n, %{status: :error, error: e.code, http_status: e.status}, now_us(), 0)
    conn
  end

  # --- non-streamed -----------------------------------------------------------------------------------------------

  defp whole(conn, ctx, r, n, t_sent) do
    case Relay.read_body(r, ctx.cfg.max_body_bytes, ctx.cfg.ttfb_timeout_ms) do
      {:ok, body} ->
        t_done = now_us()
        {u, finish} = Usage.extract(ctx.egress, body)

        case client_body(ctx, r, body) do
          {:ok, ctype, out} ->
            conn =
              conn
              |> ket_headers(ctx, r, n)
              |> server_timing(t_sent - ctx.t0 + (now_us() - t_done))
              |> put_resp_header("content-type", ctype)
              |> send_resp(r.status, out)

            usage = Usage.normalize(ctx.egress, u)

            emit(
              ctx,
              n,
              %{
                status: :ok,
                http_status: r.status,
                usage: usage || estimated(nil, ctx, 0),
                usage_estimated: usage == nil,
                finish_reason: finish
              },
              now_us(),
              t_sent - ctx.t0 + (now_us() - t_done)
            )

            conn

          {:error, e} ->
            fail(conn, ctx, e, n)
        end

      {:error, :too_large} ->
        fail(
          conn,
          ctx,
          Error.new(:upstream_error, "the provider's response is over the size cap"),
          n
        )

      {:error, :timeout} ->
        fail(conn, ctx, Error.new(:upstream_timeout, "the provider did not finish in time"), n)

      {:error, _} ->
        fail(conn, ctx, Error.new(:upstream_error, "the provider closed the connection"), n)
    end
  end

  defp client_body(%{translated: false}, r, body),
    do: {:ok, content_type(r.headers, "application/json"), body}

  defp client_body(%{req: %{op: :count_tokens}} = ctx, _r, body) do
    with {:ok, out} <- Translate.count_response(ctx.egress, ctx.req.format, body),
         do: {:ok, "application/json", out}
  end

  defp client_body(ctx, _r, body) do
    with {:ok, out} <- Translate.response(ctx.egress, ctx.req.format, body),
         do: {:ok, "application/json", out}
  end

  # --- streamed ---------------------------------------------------------------------------------------------------

  defp stream(conn, ctx, r, n, t_sent) do
    t_head = now_us()

    conn =
      conn
      |> ket_headers(ctx, r, n)
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("x-accel-buffering", "no")
      |> server_timing(t_sent - ctx.t0 + (now_us() - t_head))
      |> send_chunked(r.status)

    overhead = t_sent - ctx.t0 + (now_us() - t_head)
    tr = if ctx.translated, do: TStream.new(ctx.egress, ctx.req.format, ctx.rid)
    acc = %{conn: conn, scan: Scan.new(ctx.egress), tr: tr, gone_at: nil, action: nil}

    result =
      Relay.stream(r, acc, &relay(&1, &2, ctx),
        keepalive_ms: ctx.cfg.keepalive_ms,
        idle_ms: ctx.cfg.idle_timeout_ms
      )

    {status, acc} = stream_result(result, ctx)
    scan = Scan.finish(acc.scan)
    exact = status == :ok or acc.action == :drain
    usage = Scan.usage(scan)
    status = if status == :ok and scan.error, do: :upstream_error, else: status

    emit(
      ctx,
      n,
      %{
        status: status,
        http_status: r.status,
        abort_action: acc.action,
        usage: if(exact and usage, do: usage, else: estimated(usage, ctx, scan.out_bytes)),
        usage_estimated: not (exact and usage != nil),
        finish_reason: scan.finish,
        first_token_at: scan.first_token_at
      },
      now_us(),
      overhead
    )

    acc.conn
  end

  defp stream_result({:ok, acc}, _ctx),
    do: {if(acc.action, do: :client_aborted, else: :ok), flush(acc)}

  defp stream_result({:halted, acc}, _ctx), do: {:client_aborted, acc}

  defp stream_result({:error, reason, acc}, ctx),
    do: {:upstream_error, mid_stream_error(acc, ctx, reason)}

  defp relay({:data, bin}, %{tr: nil} = acc, ctx),
    do: write(%{acc | scan: Scan.feed(acc.scan, bin, now_us())}, bin, ctx)

  defp relay({:data, bin}, acc, ctx) do
    {out, tr} = TStream.feed(acc.tr, bin)
    write(%{acc | scan: Scan.feed(acc.scan, bin, now_us()), tr: tr}, out, ctx)
  end

  defp relay(:ping, acc, ctx), do: write(acc, ": ping\n\n", ctx)

  # the translator's closing events at upstream EOF
  defp flush(%{tr: nil} = acc), do: acc

  defp flush(acc) do
    {out, tr} = TStream.finish(acc.tr)
    acc = %{acc | tr: tr}

    with nil <- acc.gone_at,
         true <- IO.iodata_length(out) > 0,
         {:ok, conn} <- chunk(acc.conn, out) do
      %{acc | conn: conn}
    else
      _ -> acc
    end
  end

  # a translated chunk may hold no complete event yet
  defp write(%{gone_at: nil} = acc, data, ctx) do
    if IO.iodata_length(data) == 0 do
      {:cont, acc}
    else
      case chunk(acc.conn, data) do
        {:ok, conn} -> {:cont, %{acc | conn: conn}}
        {:error, _} -> gone(acc, ctx)
      end
    end
  end

  defp write(acc, _data, ctx) do
    if now_ms() - acc.gone_at > ctx.cfg.drain_max_ms,
      do: {:halt, %{acc | action: :drain_cut}},
      else: {:cont, acc}
  end

  defp gone(acc, %{abort: :drain}), do: {:cont, %{acc | gone_at: now_ms(), action: :drain}}
  defp gone(acc, _ctx), do: {:halt, %{acc | gone_at: now_ms(), action: :cancel}}

  defp mid_stream_error(%{gone_at: nil} = acc, ctx, reason) do
    e =
      if reason == :timeout,
        do: Error.new(:upstream_timeout, "the provider went silent mid-stream"),
        else: Error.new(:upstream_error, "the provider ended the stream early")

    case chunk(acc.conn, Formats.stream_error(ctx.req.format, e, ctx.rid)) do
      {:ok, conn} -> %{acc | conn: conn}
      {:error, _} -> acc
    end
  end

  defp mid_stream_error(acc, _ctx, _reason), do: acc

  # 04 §3.5: input from the stream's own usage (Anthropic message_start) or the request estimate; output from the
  # content bytes seen
  defp estimated(usage, ctx, out_bytes) do
    u = usage || Usage.normalize(ctx.egress || ctx.req.format, %{})
    input = if u.input + u.cache_read > 0, do: u.input, else: ctx.req.est_input_tokens
    %{u | input: input, output: max(u.output, div(out_bytes, 4))}
  end

  # --- custom apiType (04 §4.4): the provider's script converts both directions ------------------------------------

  defp custom_attempt(conn, ctx, n) do
    p = ctx.target.provider
    env = ctx.auth.env_id
    streams = ctx.req.stream and Custom.streams?(env, p)
    # without convertStream the upstream call is non-streamed and the client stream is synthesized
    base = Custom.ctx(p, %{ctx.attempt | n: n, stream: streams}, ctx.req.raw, env)
    ctx = Map.put(ctx, :custom, %{base: base, streams: streams})

    with :ok <- inline(ctx.req.raw),
         {:ok, upstream} <- Custom.request(env, p, base, ctx.rid) do
      custom_open(conn, ctx, upstream, n)
    else
      {:error, e} -> fail(conn, ctx, e, n)
    end
  end

  defp custom_open(conn, ctx, upstream, n) do
    t_sent = now_us()

    case Relay.open(upstream, ttfb_ms: ctx.cfg.ttfb_timeout_ms) do
      {:ok, %{status: s} = r} when s in 200..299 ->
        if ctx.custom.streams,
          do: custom_stream(conn, ctx, r, n, t_sent),
          else: custom_whole(conn, ctx, r, n, t_sent)

      {:ok, r} ->
        custom_error(conn, ctx, r, n)

      {:error, reason} ->
        fail(conn, ctx, transport_error(ctx.target.provider, reason), n)
    end
  end

  defp inline(raw) do
    if byte_size(raw) <= Custom.max_inline(),
      do: :ok,
      else:
        {:error,
         Error.new(:unsupported_feature, "custom providers convert bodies of at most 1 MB inline")}
  end

  defp custom_whole(conn, ctx, r, n, t_sent) do
    case Relay.read_body(r, Custom.max_inline(), ctx.cfg.ttfb_timeout_ms) do
      {:ok, body} ->
        t_done = now_us()
        up = %{status: r.status, headers: r.headers, body: body}
        p = ctx.target.provider

        case Custom.response(ctx.auth.env_id, p, ctx.custom.base, up, ctx.rid) do
          {:ok, out} -> custom_send(conn, ctx, r, n, out, {t_sent, t_done})
          {:error, e} -> fail(conn, ctx, e, n)
        end

      {:error, :too_large} ->
        e =
          Error.new(
            :unsupported_feature,
            "the provider's response is over the 1 MB inline conversion cap of custom providers"
          )

        fail(conn, ctx, e, n)

      {:error, :timeout} ->
        fail(conn, ctx, Error.new(:upstream_timeout, "the provider did not finish in time"), n)

      {:error, _} ->
        fail(conn, ctx, Error.new(:upstream_error, "the provider closed the connection"), n)
    end
  end

  defp custom_send(conn, ctx, r, n, out, {t_sent, t_done}) do
    synth = ctx.req.stream and out.status in 200..299
    conn = ket_headers(conn, ctx, r, n)
    conn = Enum.reduce(out.headers, conn, fn {k, v}, c -> put_resp_header(c, k, v) end)

    {conn, payload} =
      if synth,
        do:
          {conn
           |> put_resp_header("content-type", "text/event-stream")
           |> put_resp_header("cache-control", "no-cache")
           |> put_resp_header("ket-warning", "stream_synthesized"),
           Custom.synthesize(ctx.req.format, out.body)},
        else: {conn, out.body}

    overhead = t_sent - ctx.t0 + (now_us() - t_done)
    conn = conn |> server_timing(overhead) |> send_resp(out.status, payload)

    # no usage from the script: the converted client-format body's own usage, else an estimate
    {u, finish} = Usage.extract(ctx.req.format, out.body)
    usage = out.usage || Usage.normalize(ctx.req.format, u)

    emit(
      ctx,
      n,
      %{
        status: if(out.status < 400, do: :ok, else: :upstream_error),
        http_status: out.status,
        usage: usage || estimated(nil, ctx, byte_size(out.body)),
        usage_estimated: usage == nil,
        finish_reason: finish
      },
      now_us(),
      overhead
    )

    conn
  end

  defp custom_error(conn, ctx, r, n) do
    body =
      case Relay.read_body(r, Custom.max_inline(), 10_000) do
        {:ok, b} -> b
        {:error, _} -> ""
      end

    up = %{status: r.status, headers: r.headers, body: body}

    case Custom.classify(ctx.auth.env_id, ctx.target.provider, ctx.custom.base, up, ctx.rid) do
      {:retry, _, ms} when n < ctx.cfg.max_attempts ->
        if ms && ms > 0, do: Process.sleep(min(ms, 2_000))
        custom_attempt(conn, ctx, n + 1)

      {_, e, _} ->
        conn = AI.error(conn, ctx.req.format, e, ctx.rid)

        emit(
          ctx,
          n,
          %{status: :upstream_error, error: e.code, http_status: r.status},
          now_us(),
          0
        )

        conn
    end
  end

  defp custom_stream(conn, ctx, r, n, t_sent) do
    t_head = now_us()

    conn =
      conn
      |> ket_headers(ctx, r, n)
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("x-accel-buffering", "no")
      |> server_timing(t_sent - ctx.t0 + (now_us() - t_head))
      |> send_chunked(200)

    overhead = t_sent - ctx.t0 + (now_us() - t_head)
    batch = Custom.batch_ms(ctx.target.provider)

    # the relay wakes the loop after `batch` ms of upstream silence, so a pending batch never waits longer
    {status, acc} =
      r
      |> Relay.stream(stream_acc(conn, r), &custom_relay(&1, &2, ctx, batch),
        keepalive_ms: batch,
        idle_ms: ctx.cfg.idle_timeout_ms
      )
      |> stream_end(ctx)

    emit(ctx, n, stream_fields(status, acc, ctx, r), now_us(), overhead)
    acc.conn
  end

  # upstream `text/event-stream` is parsed into events, anything else goes to the script as raw chunks
  defp stream_acc(conn, r) do
    sse = String.contains?(content_type(r.headers, ""), "text/event-stream")

    %{
      conn: conn,
      gone_at: nil,
      action: nil,
      sse: if(sse, do: "", else: nil),
      pending: [],
      n: 0,
      bytes: 0,
      flushed_at: nil,
      state: nil,
      usage: nil,
      first_token_at: nil,
      out_bytes: 0,
      wrote_at: now_ms(),
      error: nil
    }
  end

  defp stream_end({:ok, acc}, ctx) do
    {_, acc} = flush(acc, ctx, true)
    {stream_status(acc), acc}
  end

  defp stream_end({:halted, acc}, _ctx), do: {stream_status(acc), acc}

  defp stream_end({:error, reason, acc}, ctx),
    do: {:upstream_error, mid_stream_error(acc, ctx, reason)}

  defp stream_fields(status, acc, ctx, r) do
    exact =
      acc.usage != nil and (status == :ok or (status == :client_aborted and acc.action == :drain))

    %{
      status: status,
      error: acc.error && acc.error.code,
      http_status: r.status,
      abort_action: acc.action,
      usage: if(exact, do: acc.usage, else: estimated(acc.usage, ctx, acc.out_bytes)),
      usage_estimated: not exact,
      first_token_at: acc.first_token_at
    }
  end

  defp stream_status(%{error: %Error{code: :provider_script_failed}}), do: :error
  defp stream_status(%{error: %Error{}}), do: :upstream_error
  defp stream_status(%{action: a}) when a != nil, do: :client_aborted
  defp stream_status(_), do: :ok

  defp custom_relay({:data, bin}, acc, ctx, batch) do
    case buffer(acc, bin) do
      {:ok, acc} ->
        due =
          acc.flushed_at == nil or Custom.batch_full?(acc.n, acc.bytes) or
            now_ms() - acc.flushed_at >= batch

        if acc.n > 0 and due, do: flush(acc, ctx, false), else: {:cont, acc}

      {:error, e} ->
        {:halt, script_fail(acc, ctx, e)}
    end
  end

  defp custom_relay(:ping, acc, ctx, _batch) do
    case if(acc.n > 0, do: flush(acc, ctx, false), else: {:cont, acc}) do
      {:cont, acc} ->
        if now_ms() - acc.wrote_at >= ctx.cfg.keepalive_ms,
          do: write(%{acc | wrote_at: now_ms()}, ": ping\n\n", ctx),
          else: {:cont, acc}

      halt ->
        halt
    end
  end

  defp buffer(%{sse: nil} = acc, bin), do: {:ok, add(acc, [Custom.raw_event(bin)], bin)}

  defp buffer(acc, bin) do
    {events, tail} = Custom.sse(acc.sse, bin)

    if byte_size(tail) > Custom.max_inline(),
      do: {:error, Error.new(:upstream_error, "an upstream stream event is over 1 MB")},
      else: {:ok, add(%{acc | sse: tail}, events, bin)}
  end

  defp add(acc, events, bin),
    do: %{
      acc
      | pending: Enum.reverse(events, acc.pending),
        n: acc.n + length(events),
        bytes: acc.bytes + byte_size(bin)
    }

  defp flush(acc, ctx, final) do
    p = ctx.target.provider
    events = Enum.reverse(acc.pending)

    case Custom.stream_batch(
           ctx.auth.env_id,
           p,
           ctx.custom.base,
           events,
           acc.state,
           final,
           ctx.rid
         ) do
      {:ok, out} ->
        acc = %{
          acc
          | pending: [],
            n: 0,
            bytes: 0,
            flushed_at: now_ms(),
            state: out.state,
            usage: out.usage || acc.usage
        }

        acc |> write_frames(out.frames, ctx) |> stream_failed(out.error)

      {:error, e} ->
        {:halt, script_fail(acc, ctx, e)}
    end
  end

  # the script reported an upstream failure mid-stream: its error event is written, end the stream as failed
  defp stream_failed(res, nil), do: res
  defp stream_failed({_, acc}, e), do: {:halt, %{acc | error: e}}

  defp write_frames(acc, [], _ctx), do: {:cont, acc}

  defp write_frames(acc, frames, ctx) do
    acc = %{
      acc
      | first_token_at: acc.first_token_at || now_us(),
        out_bytes: acc.out_bytes + IO.iodata_length(frames),
        wrote_at: now_ms()
    }

    write(acc, frames, ctx)
  end

  defp script_fail(%{gone_at: nil} = acc, ctx, e) do
    case chunk(acc.conn, Formats.stream_error(ctx.req.format, e, ctx.rid)) do
      {:ok, conn} -> %{acc | conn: conn, error: e}
      {:error, _} -> %{acc | error: e}
    end
  end

  defp script_fail(acc, _ctx, e), do: %{acc | error: e}

  # --- headers and telemetry --------------------------------------------------------------------------------------

  defp ket_headers(conn, ctx, r, n) do
    conn =
      conn
      |> put_resp_header("ket-model", ctx.req.model || "")
      |> put_resp_header("ket-provider", ctx.target.provider.id)
      |> put_resp_header("ket-upstream-model", ctx.target.upstream_model)
      |> put_resp_header("ket-attempts", Integer.to_string(n))
      |> put_resp_header("ket-route-reason", "direct")
      |> notes(ctx.notes)

    Enum.reduce(r.headers, conn, fn {k, v}, conn ->
      case upstream_header(k) do
        nil -> conn
        name -> put_resp_header(conn, name, v)
      end
    end)
  end

  # what translation dropped, clamped or warned about (04 §2.3, §5.3)
  defp notes(conn, nil), do: conn

  defp notes(conn, n) do
    conn =
      conn
      |> list_header("x-ket-dropped-params", n.dropped)
      |> list_header("x-ket-clamped-params", n.clamped)

    Enum.reduce(Enum.reverse(n.warnings), conn, &prepend_resp_headers(&2, [{"ket-warning", &1}]))
  end

  defp list_header(conn, _name, []), do: conn
  defp list_header(conn, name, list), do: put_resp_header(conn, name, Enum.join(list, ","))

  # upstream rate-limit headers renamed (04 §2.3); retry hints kept for SDK backoff
  defp upstream_header("x-ratelimit-" <> rest), do: "ket-upstream-ratelimit-" <> rest
  defp upstream_header("anthropic-ratelimit-" <> rest), do: "ket-upstream-ratelimit-" <> rest
  defp upstream_header(h) when h in ["retry-after", "retry-after-ms"], do: h
  defp upstream_header(_), do: nil

  # Ket's own time before the response bytes (P9/P10 harnesses read it, 01 §11.1)
  defp server_timing(conn, us),
    do:
      put_resp_header(
        conn,
        "server-timing",
        "ket;dur=#{:erlang.float_to_binary(us / 1000, decimals: 3)}"
      )

  defp content_type(headers, default) do
    case List.keyfind(headers, "content-type", 0) do
      {_, v} -> v
      nil -> default
    end
  end

  defp emit(ctx, n, fields, t_end, overhead_us) do
    p = ctx.target.provider
    custom = p.api_type == :custom

    ttft =
      case fields[:first_token_at] do
        nil -> nil
        at -> at - ctx.t0
      end

    :telemetry.execute(
      [:ket, :ai, :request],
      %{duration_us: t_end - ctx.t0, overhead_us: overhead_us, ttft_us: ttft},
      Map.merge(
        %{
          request_id: ctx.rid,
          org_id: ctx.auth.org_id,
          env_id: ctx.auth.env_id,
          key_id: ctx.auth.key_id,
          key_kind: ctx.auth.kind,
          model: ctx.req.model,
          provider_id: p.id,
          api_type: p.api_type,
          upstream_model: ctx.target.upstream_model,
          ingress_format: ctx.req.format,
          egress_format: if(custom, do: :custom, else: ctx.egress || ctx.req.format),
          translated: custom or ctx.translated,
          dropped_params: if(ctx.notes, do: ctx.notes.dropped, else: []),
          clamped_params: if(ctx.notes, do: ctx.notes.clamped, else: []),
          warnings: if(ctx.notes, do: ctx.notes.warnings, else: []),
          stream: ctx.req.stream,
          attempts: n,
          abort_action: nil,
          usage: nil,
          usage_estimated: false,
          finish_reason: nil,
          error: nil
        },
        Map.delete(fields, :first_token_at)
      )
    )
  end

  defp now_us, do: System.monotonic_time(:microsecond)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
