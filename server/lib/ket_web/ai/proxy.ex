defmodule KetWeb.AI.Proxy do
  @moduledoc """
  The request lifecycle of 04 §3.2 / §3.3 for passthrough (the ingress format is one the target serves natively):
  read the body (capped), parse (`Ket.AI.Formats`), resolve the model in the env snapshot (`Ket.AI.Snapshot`, one ETS
  read: an alias's first target, or a direct name), build the upstream request (`Ket.AI.Adapter`), relay it
  (`Ket.AI.Relay`) and answer with Ket's headers.

    * Aliases (04 §6.2): the resolved kind must be `chat` on these endpoints (`invalid_input`, `details.reason =
      "wrong_kind"`); the alias's `default_params` fill fields the client body lacks and the target's
      `params_override` replaces fields, by name in the ingress format (shortcut: Gemini bodies are forwarded
      unchanged, and names are not translated between formats until #74); the mapping's `retry.max_attempts` and
      `retry.ttfb_timeout_ms` replace the node settings for the request. `ket-model` is the alias slug and
      `ket-route-reason` `alias` (else `direct`).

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
    * Client abort (§3.6, `Ket.AI.AbortPolicy`): `cancel` closes the upstream connection (usage estimated);
      `drain` keeps reading to EOF or `drain_max_ms` (300 s, env setting `settings.ai.drain_max_ms`; `drain_cut`)
      with exact usage. The action comes from `ket-on-client-abort` (`sk` only), else the model's policy
      (`cancel`, `drain` or a KEX `when` evaluated at abort time), else `cancel`.
    * Errors before the first byte (§7.7): `401/403` from the provider → `502 provider_auth_failed`; `429` with
      `retry-after` ≤ 2 s is retried on the same target up to `max_attempts` (3); any other upstream error is passed
      through with its status and body; transport failures → `upstream_error` (502) / `upstream_timeout` (504).

  Prompt caching (#77, 04 §8): the sticky key (`Ket.AI.Router.Sticky.key/3`) orders the targets (sticky pick first)
  and gives OA-format targets an auto `prompt_cache_key`; a response with cache reads warms a derived key. OA-format
  responses get OpenRouter-shaped usage (`Ket.AI.CacheReport`; the final usage chunk of a stream), and non-streamed
  responses the `ket-cost-micros` / `ket-cache-read-tokens` / `ket-cache-write-tokens` headers.

  Every request ends with the telemetry event `[:ket, :ai, :request]` (measurements `duration_us`, `overhead_us`
  (Ket's own time, §3.2), `ttft_us`; metadata ids, formats, `status`, `abort_action`, `usage`, `usage_estimated`,
  `finish_reason`, `cost_micros`, `uncached_cost_micros`, `cache_savings_micros`, `sticky`, `cache_reset_reason`)
  and `Ket.AI.Observe.record/1` (#79): spend counters, the `ai_requests` row at the effective log
  level and, at `full`, the bodies. The upstream response is captured for that (`Ket.AI.Capture`, §3.3) at every level.
  Request extensions read here (§2.2, headers win over body fields): `ket-user-id` (OA `user` /
  `safety_identifier`, AN `metadata.user_id`), `ket-conversation-id` (body `session_id`, `x-session-id`),
  `ket-message-id` (else a new `msg_`, answered as `ket-message-id`), `ket-client`, `ket-trace-id`,
  `ket-properties` (JSON object ≤ 4 KB, else OA `metadata`), `ket-log` and `ket-consent` / `x-ket-consent`.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  `drain_max_ms` is also an env setting (`settings.ai.drain_max_ms`, 04 §3.6).
  shortcut: these are node settings with the alias mapping's retry values on top; per-env timeouts (04 §3.6) and the
  alias `total_timeout_ms` deadline across attempts plug in with #76.
  """
  import Plug.Conn

  require Logger

  alias Ket.AI.{AbortPolicy, Adapter, Attempt, CacheReport, Capture, Cost, Formats, LogLevel, Observe, Relay}
  alias Ket.AI.{Snapshot, Translate, Usage}
  alias Ket.AI.Router.Sticky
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
    ts_ms = System.os_time(:millisecond)
    cfg = config(conn)

    case read_all(conn, cfg.max_body_bytes, [], 0) do
      {:ok, raw, conn} ->
        case prepare(conn, auth, format, raw, opts, cfg) do
          {:ok, ctx} ->
            cfg = alias_config(ctx.cfg, ctx.target)
            ctx = Map.merge(ctx, %{cfg: cfg, rid: rid, t0: t0, ts_ms: ts_ms, auth: auth})
            dispatch(put_resp_header(conn, "ket-message-id", ctx.obs.message_id), ctx)

          {:error, e} ->
            AI.error(conn, format, e, rid)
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

  defp prepare(conn, auth, format, raw, opts, cfg) do
    with {:ok, req} <- Formats.parse(format, raw, opts),
         snap = Snapshot.get(auth.env_id),
         {:ok, targets} <- Snapshot.resolve(snap, req.model, auth.kind),
         sticky_key = Sticky.key(format, req.body, conn.req_headers),
         {[t | _], sticky} <-
           Sticky.order(targets, auth.env_id, sticky_key, route_pinned: pinned?(conn, req.body)),
         :ok <- chat_kind(t),
         {:ok, adapter} <- adapter(t.provider) do
      formats = adapter.formats(t.provider, :chat, t.upstream_model)
      native = format in formats
      conversation_id = AI.header(conn, "ket-conversation-id")

      # count_tokens endpoints reject generation params (Anthropic: "Extra inputs are not permitted")
      body = if req.op == :chat, do: with_params(req.body, t), else: req.body

      {:ok,
       %{
         # alias params apply before translation too, so the translated path sees them
         req: %{req | body: body},
         target: t,
         adapter: adapter,
         native: native,
         egress: Translate.pick_format(format, formats),
         translated: false,
         notes: nil,
         mode: Translate.mode(AI.header(conn, "ket-translation"), req.model),
         cfg: %{cfg | drain_max_ms: snap.drain_max_ms || cfg.drain_max_ms},
         abort: request_abort(conn, auth),
         sticky_key: sticky_key,
         sticky: sticky,
         prices: Cost.prices(t.provider, t.upstream_model),
         obs: observe_fields(conn, auth, req),
         attempt: %Attempt{
           format: format,
           upstream_model: t.upstream_model,
           body: body,
           op: req.op,
           forward_provider_prefs: Map.get(t, :forward_provider_prefs, false),
           stream: req.stream,
           client_headers: conn.req_headers,
           conversation_id: conversation_id,
           prompt_cache_key: auto_cache_key(auth, req, t, sticky_key, conversation_id)
         }
       }}
    end
  end

  defp chat_kind(t) do
    case Map.get(t, :kind, :chat) do
      :chat ->
        :ok

      k ->
        {:error,
         Error.new(
           :invalid_input,
           "#{t[:alias] || "#{t.provider.slug}/#{t.upstream_model}"} is a #{k} model; this endpoint serves chat",
           %{reason: "wrong_kind"}
         )}
    end
  end

  defp with_params(body, t) when is_map(body) do
    # stored params come back through Jason (nil for null), the body encoder is :json (null is :null)
    defaults = t |> Map.get(:default_params, %{}) |> Map.reject(fn {_, v} -> v == nil end)
    override = t |> Map.get(:params_override, %{}) |> Map.reject(fn {_, v} -> v == nil end)

    if defaults == %{} and override == %{},
      do: body,
      else: defaults |> Map.merge(body) |> Map.merge(override)
  end

  defp with_params(body, _t), do: body

  defp alias_config(cfg, %{mapping: %{retry: r}}) do
    cfg
    |> then(
      &if(is_integer(r["max_attempts"]), do: %{&1 | max_attempts: r["max_attempts"]}, else: &1)
    )
    |> then(
      &if(is_integer(r["ttfb_timeout_ms"]),
        do: %{&1 | ttfb_timeout_ms: min(&1.ttfb_timeout_ms, r["ttfb_timeout_ms"])},
        else: &1
      )
    )
  end

  defp alias_config(cfg, _target), do: cfg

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

  # 04 §2.2 request extensions for the row; headers win over body fields
  defp observe_fields(conn, auth, req) do
    body = if is_map(req.body), do: req.body, else: %{}
    meta = if is_map(body["metadata"]), do: body["metadata"], else: %{}

    %{
      app_user_id: app_user_id(conn, auth, body),
      conversation_id:
        limit(
          AI.header(conn, "ket-conversation-id") || str(body["session_id"]) ||
            AI.header(conn, "x-session-id"),
          256
        ),
      message_id: message_id(AI.header(conn, "ket-message-id")),
      client: limit(AI.header(conn, "ket-client"), 64),
      trace_id: limit(AI.header(conn, "ket-trace-id"), 128),
      properties: properties(AI.header(conn, "ket-properties"), meta),
      log_header: AI.header(conn, "ket-log"),
      consent_denied:
        LogLevel.consent_denied?(
          AI.header(conn, "ket-consent") || AI.header(conn, "x-ket-consent")
        )
    }
  end

  @doc false
  # 04 §2.2: a vk caller (client side) names its user only with a verified ket-user-token, so ids cannot be
  # spoofed (and cannot grow the per-user counters without bound); sk callers are trusted
  @spec app_user_id(Plug.Conn.t(), %{kind: atom(), env_id: String.t()}, map()) :: String.t() | nil
  def app_user_id(conn, %{kind: :sk}, body) do
    meta = if is_map(body["metadata"]), do: body["metadata"], else: %{}

    limit(
      AI.header(conn, "ket-user-id") || str(body["user"]) || str(body["safety_identifier"]) ||
        str(meta["user_id"]),
      200
    )
  end

  def app_user_id(conn, %{env_id: env_id}, _body) do
    case AI.header(conn, "ket-user-token") do
      nil ->
        nil

      token ->
        case Ket.Keys.verify_user_token(env_id, token) do
          {:ok, sub} -> limit(sub, 200)
          _ -> nil
        end
    end
  end

  defp str(v) when is_binary(v) and v != "", do: v
  defp str(_), do: nil

  # over the limit is dropped, not cut: a cut id would join someone else's
  defp limit(v, max) when is_binary(v) and byte_size(v) <= max and v != "", do: v
  defp limit(_, _), do: nil

  defp message_id(h) do
    case h && Ket.ID.decode(h, "msg") do
      {:ok, _} -> h
      _ -> Ket.ID.generate("msg")
    end
  end

  @doc false
  @spec properties(String.t() | nil, map()) :: map()
  def properties(h, meta) when is_binary(h) and byte_size(h) <= 4096 do
    case Usage.decode(h) do
      %{} = m -> string_map(m)
      _ -> string_map(meta)
    end
  end

  def properties(_h, meta), do: string_map(meta)

  # the body `metadata` fallback gets the header's bounds: keys <= 64 B, strings <= 256 B, 4 KB of JSON in all
  defp string_map(m) do
    m
    |> Enum.filter(fn {k, v} -> is_binary(k) and byte_size(k) <= 64 and scalar?(v) end)
    |> Enum.take(64)
    |> Enum.reduce_while({%{}, 2}, fn {k, v}, {acc, size} ->
      size = size + byte_size(JSON.encode!(k)) + byte_size(JSON.encode!(v)) + 2
      if size > 4096, do: {:halt, {acc, size}}, else: {:cont, {Map.put(acc, k, v), size}}
    end)
    |> elem(0)
  end

  defp scalar?(v) when is_binary(v), do: byte_size(v) <= 256

  defp scalar?(v) when is_integer(v),
    do: v in -9_223_372_036_854_775_808..9_223_372_036_854_775_807

  defp scalar?(v), do: is_float(v) or is_boolean(v)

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

  # the per-request abort behaviour (04 §3.6); the model's policy is decided at abort time (`gone/2`).
  # shortcut: the script effect `ai.set_abort_behavior` lands here via `AbortPolicy.effect/1` once the AI hooks
  # (initialPickModel/newMessage/beforeSend, #76/#78) run in the proxy.
  defp request_abort(conn, %{kind: :sk}),
    do: AbortPolicy.effect(AI.header(conn, "ket-on-client-abort"))

  defp request_abort(_conn, _auth), do: nil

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

        emit(
          ctx,
          n,
          %{
            status: :upstream_error,
            error: code,
            http_status: r.status,
            response: body,
            response_kind: :json
          },
          now_us(),
          0
        )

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
            billed = billed(ctx, u)
            out = CacheReport.body(ctx.req.format, out, ctx.prices)

            conn =
              conn
              |> ket_headers(ctx, r, n)
              |> put_headers(CacheReport.headers(billed[:raw_usage], billed))
              |> server_timing(t_sent - ctx.t0 + (now_us() - t_done))
              |> put_resp_header("content-type", ctype)
              |> send_resp(r.status, out)

            warm(ctx, billed[:raw_usage])

            emit(
              ctx,
              n,
              Map.merge(
                %{
                  status: :ok,
                  http_status: r.status,
                  finish_reason: finish,
                  response: body,
                  response_kind: :json,
                  upstream_us: t_done - t_sent
                },
                Map.delete(billed, :raw_usage)
              ),
              now_us(),
              t_sent - ctx.t0 + (now_us() - t_done)
            )

            conn

          # the provider answered (and billed) but Ket cannot render it: a 502 that keeps the usage
          {:error, e} ->
            conn = AI.error(conn, ctx.req.format, e, ctx.rid)
            fields = %{
              status: :upstream_error,
              error: e.code,
              http_status: e.status,
              response: body,
              response_kind: :json,
              upstream_us: t_done - t_sent
            }
            emit(ctx, n, Map.merge(fields, Map.delete(billed(ctx, u), :raw_usage)), now_us(), 0)
            conn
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

  # count_tokens calls are free: no usage, so they are never costed or budgeted
  defp billed(%{req: %{op: :count_tokens}}, _u), do: %{}

  # `raw_usage` (nil when the provider sent none) feeds the cache headers and sticky warm-up; not emitted
  defp billed(ctx, u) do
    usage = Usage.normalize(ctx.egress, u)

    %{usage: usage || estimated(nil, ctx, 0), usage_estimated: usage == nil, raw_usage: usage}
    |> Map.merge(Cost.compute(usage, ctx.prices, ctx.egress))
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

    acc = %{
      conn: conn,
      scan: Scan.new(ctx.egress),
      tr: tr,
      report: CacheReport.Stream.new(ctx.req.format, ctx.prices),
      cap: Capture.new(ctx.cfg.max_body_bytes),
      gone_at: nil,
      action: nil
    }

    result =
      Relay.stream(r, acc, &relay(&1, &2, ctx),
        keepalive_ms: ctx.cfg.keepalive_ms,
        idle_ms: ctx.cfg.idle_timeout_ms
      )

    {status, acc} = stream_result(result, ctx)
    scan = Scan.finish(acc.scan)
    exact = status == :ok or acc.action == :drain
    seen = Scan.usage(scan)
    failed = scan.error || (acc.tr != nil and acc.tr.failed)
    status = if status == :ok and failed, do: :upstream_error, else: status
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
        first_token_at: scan.first_token_at,
        response: acc.cap,
        response_kind: :sse,
        upstream_us: now_us() - t_sent
      }
      |> Map.merge(Cost.compute(usage, ctx.prices, ctx.egress)),
      now_us(),
      overhead
    )

    acc.conn
  end

  defp stream_result({:ok, acc}, ctx),
    do: {if(acc.action, do: :client_aborted, else: :ok), acc |> flush() |> flush_report(ctx)}

  defp stream_result({:halted, acc}, _ctx), do: {:client_aborted, acc}

  defp stream_result({:error, reason, acc}, ctx),
    do: {:upstream_error, mid_stream_error(acc, ctx, reason)}

  # the capture keeps the upstream bytes (the egress format the row names)
  defp relay({:data, bin}, %{tr: nil} = acc, ctx) do
    {out, report} = CacheReport.Stream.feed(acc.report, bin)
    scan = Scan.feed(acc.scan, bin, now_us())
    write(%{acc | scan: scan, report: report, cap: Capture.add(acc.cap, bin)}, out, ctx)
  end

  defp relay({:data, bin}, acc, ctx) do
    {out, tr} = TStream.feed(acc.tr, bin)
    {out, report} = CacheReport.Stream.feed(acc.report, IO.iodata_to_binary(out))
    scan = Scan.feed(acc.scan, bin, now_us())
    write(%{acc | scan: scan, tr: tr, report: report, cap: Capture.add(acc.cap, bin)}, out, ctx)
  end

  defp relay(:ping, acc, ctx), do: write(acc, ": ping\n\n", ctx)

  # the translator's closing events at upstream EOF
  defp flush(%{tr: nil} = acc), do: acc

  defp flush(acc) do
    {out, tr} = TStream.finish(acc.tr)
    {out, report} = CacheReport.Stream.feed(acc.report, IO.iodata_to_binary(out))
    acc = %{acc | tr: tr, report: report}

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


  defp gone(acc, ctx) do
    case AbortPolicy.decide(ctx.abort, ctx.target.on_client_abort, fn -> abort_vars(acc, ctx) end) do
      :drain -> {:cont, %{acc | gone_at: now_ms(), action: :drain}}
      :cancel -> {:halt, %{acc | gone_at: now_ms(), action: :cancel}}
    end
  end

  # the variables of `on_client_abort.when` (`AbortPolicy.vars/0`), built only when a `when` policy is decided
  @doc false
  def abort_vars(acc, ctx) do
    req = ctx.req
    body = if is_map(req.body), do: req.body, else: %{}
    headers = ctx.attempt.client_headers
    p = ctx.target.provider

    %{
      "request" => %{
        "model" => req.model,
        "format" => Atom.to_string(req.format),
        "stream" => req.stream,
        "est_input_tokens" => req.est_input_tokens,
        "messages_length" => messages_length(body),
        "has_tools" => match?([_ | _], body["tools"]),
        # vk callers are end users: their properties must not steer a drain the owner pays for
        "properties" =>
          if(ctx.auth.kind == :vk,
            do: %{},
            else:
              properties(
                client_header(headers, "ket-properties"),
                if(is_map(body["metadata"]), do: body["metadata"], else: %{})
              )
          )
      },
      "client" => client_header(headers, "ket-client"),
      "key" => %{"id" => ctx.auth.key_id, "kind" => Atom.to_string(ctx.auth.kind)},
      "provider" => %{"slug" => p.slug, "api_type" => Atom.to_string(p.api_type)},
      "upstream_model" => ctx.target.upstream_model,
      "stream" => %{
        "elapsed_ms" => div(now_us() - ctx.t0, 1000),
        "output_tokens_est" => div(acc.scan.out_bytes, 4)
      }
    }
  end

  defp messages_length(body) do
    case body["messages"] || body["contents"] || body["input"] do
      l when is_list(l) -> length(l)
      _ -> 0
    end
  end

  defp client_header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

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

  # --- headers and telemetry --------------------------------------------------------------------------------------

  defp ket_headers(conn, ctx, r, n) do
    conn =
      conn
      |> put_resp_header("ket-model", ctx.target[:alias] || ctx.req.model || "")
      |> put_resp_header("ket-provider", ctx.target.provider.id)
      |> put_resp_header("ket-upstream-model", ctx.target.upstream_model)
      |> put_resp_header("ket-attempts", Integer.to_string(n))
      |> put_resp_header("ket-route-reason", to_string(ctx.target[:route_reason] || :direct))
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
          model: ctx.target[:alias] || ctx.req.model,
          alias_id: ctx.target[:alias_id],
          provider_id: p.id,
          api_type: p.api_type,
          upstream_model: ctx.target.upstream_model,
          ingress_format: ctx.req.format,
          egress_format: ctx.egress || ctx.req.format,
          translated: ctx.translated,
          dropped_params: if(ctx.notes, do: ctx.notes.dropped, else: []),
          clamped_params: if(ctx.notes, do: ctx.notes.clamped, else: []),
          warnings: if(ctx.notes, do: ctx.notes.warnings, else: []),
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
        Map.drop(fields, [:first_token_at, :response, :response_kind, :upstream_us])
      )
    )

    observe(ctx, n, fields, t_end, overhead_us, ttft)
  end

  # after the response: a failure here must not touch the client's request
  defp observe(ctx, n, fields, t_end, overhead_us, ttft) do
    p = ctx.target.provider

    Observe.record(
      Map.merge(ctx.obs, %{
        request_id: ctx.rid,
        ts_ms: ctx.ts_ms,
        org_id: ctx.auth.org_id,
        env_id: ctx.auth.env_id,
        key_id: ctx.auth.key_id,
        key_kind: ctx.auth.kind,
        model: ctx.target[:alias] || ctx.req.model,
        alias_id: ctx.target[:alias_id],
        provider_id: p.id,
        provider_slug: p.slug,
        api_type: p.api_type,
        upstream_model: ctx.target.upstream_model,
        ingress_format: ctx.req.format,
        egress_format: ctx.egress || ctx.req.format,
        translated: ctx.translated,
        stream: ctx.req.stream,
        attempts: n,
        status: fields[:status],
        abort_action: fields[:abort_action],
        error: fields[:error],
        http_status: fields[:http_status],
        usage: fields[:usage],
        prices: ctx[:prices],
        usage_estimated: fields[:usage_estimated] == true,
        finish_reason: fields[:finish_reason],
        duration_us: t_end - ctx.t0,
        ttft_us: ttft,
        overhead_us: overhead_us,
        upstream_us: fields[:upstream_us],
        request_body: ctx.req.raw,
        response: fields[:response],
        response_kind: fields[:response_kind]
      })
    )
  rescue
    e ->
      Logger.warning("AI request #{ctx.rid} not recorded: #{Exception.message(e)}")
      with %Capture{} = c <- fields[:response], do: Capture.discard(c)
  end

  defp now_us, do: System.monotonic_time(:microsecond)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
