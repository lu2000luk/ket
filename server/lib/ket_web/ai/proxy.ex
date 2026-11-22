defmodule KetWeb.AI.Proxy do
  @moduledoc """
  The request lifecycle of 04 §3.2 / §3.3 for passthrough (the ingress format is one the target serves natively):
  read the body (capped), parse (`Ket.AI.Formats`), resolve the model in the env snapshot (`Ket.AI.Snapshot`, one ETS
  read), build the upstream request (`Ket.AI.Adapter`), relay it (`Ket.AI.Relay`) and answer with Ket's headers.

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

  Prompt caching (#77, 04 §8): the sticky key (`Ket.AI.Router.Sticky.key/3`) orders the targets (sticky pick first)
  and gives OA-format targets an auto `prompt_cache_key`; a response with cache reads warms a derived key. OA-format
  responses get OpenRouter-shaped usage (`Ket.AI.CacheReport`; the final usage chunk of a stream), and non-streamed
  responses the `ket-cost-micros` / `ket-cache-read-tokens` / `ket-cache-write-tokens` headers.

  Every request ends with the telemetry event `[:ket, :ai, :request]` (measurements `duration_us`, `overhead_us`
  (Ket's own time, §3.2), `ttft_us`; metadata ids, formats, `status`, `abort_action`, `usage`, `usage_estimated`,
  `finish_reason`, `cost_micros`, `uncached_cost_micros`, `cache_savings_micros`, `sticky`, `cache_reset_reason`),
  which the `ai_requests` writer (#79) consumes.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  shortcut: these are node settings; per-alias and per-env values (04 §3.6, §7.7) plug in with #75/#80.
  """
  import Plug.Conn

  alias Ket.AI.{Adapter, Attempt, CacheReport, Cost, Formats, Relay, Snapshot, Usage}
  alias Ket.AI.Router.Sticky
  alias Ket.AI.SSE.Scan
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
         {:ok, targets} <- Snapshot.resolve(snap, req.model, auth.kind),
         sticky_key = Sticky.key(format, req.body, conn.req_headers),
         {[t | _], sticky} <-
           Sticky.order(targets, auth.env_id, sticky_key, route_pinned: pinned?(conn, req.body)),
         {:ok, adapter} <- adapter(t.provider) do
      native = format in adapter.formats(t.provider, :chat, t.upstream_model)
      conversation_id = AI.header(conn, "ket-conversation-id")

      {:ok,
       %{
         req: req,
         target: t,
         adapter: adapter,
         native: native,
         abort: abort_action(conn, auth, t),
         sticky_key: sticky_key,
         sticky: sticky,
         prices: Cost.prices(t.provider, t.upstream_model),
         attempt: %Attempt{
           format: format,
           upstream_model: t.upstream_model,
           body: req.body,
           op: req.op,
           stream: req.stream,
           client_headers: conn.req_headers,
           conversation_id: conversation_id,
           prompt_cache_key: auto_cache_key(auth, req, t, sticky_key, conversation_id)
         }
       }}
    end
  end

  # 04 §8.4: an explicit route disables stickiness
  defp pinned?(conn, body) do
    AI.header(conn, "ket-route") != nil or
      (is_map(body) and is_map(body["provider"]) and body["provider"]["order"] not in [nil, :null])
  end

  # 04 §8.3: OA-format targets get a stable per-group key unless the client set one
  # shortcut: the per-alias opt-out arrives with the alias settings (#75)
  defp auto_cache_key(auth, req, t, key, conversation_id) do
    if req.op == :chat and req.format in [:oa_chat, :oa_resp] and
         t.provider.api_type in [:openai, :openrouter] and Sticky.auto_key?(t.provider) and
         is_map(req.body) and not is_binary(req.body["prompt_cache_key"]),
       do: Sticky.prompt_cache_key(auth.env_id, key, conversation_id)
  end

  defp adapter(p) do
    case Adapter.module(p) do
      {:ok, m} ->
        {:ok, m}

      :error ->
        {:error,
         Error.new(
           :no_healthy_target,
           "custom provider #{p.slug} needs its conversion script (#139)"
         )}
    end
  end

  defp abort_action(conn, auth, t) do
    case {auth.kind, AI.header(conn, "ket-on-client-abort")} do
      {:sk, "drain"} -> :drain
      {:sk, "cancel"} -> :cancel
      _ -> t.on_client_abort || :cancel
    end
  end

  # count_tokens to a target without the endpoint: an estimate (04 §2.1)
  defp dispatch(conn, %{req: %{op: :count_tokens}} = ctx) do
    if ctx.native and ctx.target.provider.api_type in [:anthropic, :google],
      do: attempt(conn, ctx, 1),
      else: estimate(conn, ctx)
  end

  defp dispatch(conn, %{native: true} = ctx), do: attempt(conn, ctx, 1)

  # shortcut: translation between formats arrives with #74; until then only passthrough
  defp dispatch(conn, ctx) do
    e =
      Error.new(
        :unsupported_feature,
        "#{ctx.target.provider.slug} (#{ctx.target.provider.api_type}) does not serve #{ctx.req.format} natively"
      )

    fail(conn, ctx, e, 1)
  end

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
        conn =
          conn
          |> ket_headers(ctx, r, n)
          |> put_resp_header("content-type", content_type(r.headers, "application/json"))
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
        {u, finish} = Usage.extract(ctx.req.format, body)
        usage = Usage.normalize(ctx.req.format, u)
        cost = Cost.compute(usage, ctx.prices, ctx.req.format)
        body = CacheReport.body(ctx.req.format, body, ctx.prices)

        conn =
          conn
          |> ket_headers(ctx, r, n)
          |> put_headers(CacheReport.headers(usage, cost))
          |> server_timing(t_sent - ctx.t0 + (now_us() - t_done))
          |> put_resp_header("content-type", content_type(r.headers, "application/json"))
          |> send_resp(r.status, body)

        warm(ctx, usage)

        emit(
          ctx,
          n,
          %{
            status: :ok,
            http_status: r.status,
            usage: usage || estimated(nil, ctx, 0),
            usage_estimated: usage == nil,
            finish_reason: finish
          }
          |> Map.merge(cost),
          now_us(),
          t_sent - ctx.t0 + (now_us() - t_done)
        )

        conn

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

    acc = %{
      conn: conn,
      scan: Scan.new(ctx.req.format),
      report: CacheReport.Stream.new(ctx.req.format, ctx.prices),
      gone_at: nil,
      action: nil
    }

    result =
      Relay.stream(r, acc, &relay(&1, &2, ctx),
        keepalive_ms: ctx.cfg.keepalive_ms,
        idle_ms: ctx.cfg.idle_timeout_ms
      )

    {status, acc} =
      case result do
        {:ok, acc} -> {if(acc.action, do: :client_aborted, else: :ok), flush_report(acc, ctx)}
        {:halted, acc} -> {:client_aborted, acc}
        {:error, reason, acc} -> {:upstream_error, mid_stream_error(acc, ctx, reason)}
      end

    scan = Scan.finish(acc.scan)
    exact = status == :ok or acc.action == :drain
    seen = Scan.usage(scan)
    status = if status == :ok and scan.error, do: :upstream_error, else: status
    usage = if exact and seen, do: seen, else: estimated(seen, ctx, scan.out_bytes)
    if exact, do: warm(ctx, usage)

    emit(
      ctx,
      n,
      %{
        status: status,
        http_status: r.status,
        abort_action: acc.action,
        usage: usage,
        usage_estimated: not (exact and seen != nil),
        finish_reason: scan.finish,
        first_token_at: scan.first_token_at
      }
      |> Map.merge(Cost.compute(usage, ctx.prices, ctx.req.format)),
      now_us(),
      overhead
    )

    acc.conn
  end

  defp relay({:data, bin}, acc, ctx) do
    {out, report} = CacheReport.Stream.feed(acc.report, bin)
    write(%{acc | scan: Scan.feed(acc.scan, bin, now_us()), report: report}, out, ctx)
  end

  defp relay(:ping, acc, ctx), do: write(acc, ": ping\n\n", ctx)

  defp write(%{gone_at: nil} = acc, data, ctx) do
    case chunk(acc.conn, data) do
      {:ok, conn} -> {:cont, %{acc | conn: conn}}
      {:error, _} -> gone(acc, ctx)
    end
  end

  defp write(acc, _data, ctx) do
    if now_ms() - acc.gone_at > ctx.cfg.drain_max_ms,
      do: {:halt, %{acc | action: :drain_cut}},
      else: {:cont, acc}
  end

  # the held partial line of the usage rewriter, at upstream end of stream
  defp flush_report(acc, ctx) do
    case CacheReport.Stream.flush(acc.report) do
      tail when tail in ["", []] -> acc
      tail -> acc |> write(tail, ctx) |> elem(1)
    end
  end

  # 04 §8.4: a cache hit activates a derived sticky key
  defp warm(ctx, %{cache_read: n}) when n > 0, do: Sticky.warm(ctx.auth.env_id, ctx.sticky_key)
  defp warm(_ctx, _usage), do: :ok

  defp put_headers(conn, headers),
    do: Enum.reduce(headers, conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)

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
    u = usage || Usage.normalize(ctx.req.format, %{})
    input = if u.input + u.cache_read > 0, do: u.input, else: ctx.req.est_input_tokens
    %{u | input: input, output: max(u.output, div(out_bytes, 4))}
  end

  # --- headers and telemetry --------------------------------------------------------------------------------------

  defp ket_headers(conn, ctx, r, n) do
    conn =
      conn
      |> put_resp_header("ket-model", ctx.req.model || "")
      |> put_resp_header("ket-provider", ctx.target.provider.id)
      |> put_resp_header("ket-upstream-model", ctx.target.upstream_model)
      |> put_resp_header("ket-attempts", Integer.to_string(n))
      |> put_resp_header("ket-route-reason", "direct")

    Enum.reduce(r.headers, conn, fn {k, v}, conn ->
      case upstream_header(k) do
        nil -> conn
        name -> put_resp_header(conn, name, v)
      end
    end)
  end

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
          egress_format: ctx.req.format,
          translated: false,
          stream: ctx.req.stream,
          attempts: n,
          abort_action: nil,
          usage: nil,
          usage_estimated: false,
          finish_reason: nil,
          error: nil,
          cost_micros: nil,
          uncached_cost_micros: nil,
          cache_savings_micros: nil,
          sticky: ctx.sticky.sticky,
          cache_reset_reason: ctx.sticky.cache_reset_reason
        },
        Map.delete(fields, :first_token_at)
      )
    )
  end

  defp now_us, do: System.monotonic_time(:microsecond)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
