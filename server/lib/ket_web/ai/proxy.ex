defmodule KetWeb.AI.Proxy do
  @moduledoc """
  The request lifecycle of 04 §3.2 / §3.3 for passthrough (the ingress format is one the target serves natively):
  read the body (capped), parse (`Ket.AI.Formats`), plan the route in the env snapshot (`Ket.AI.Router`: alias,
  routing rules, the `initialPickModel` hook, target filter and order, fallback chain), build the upstream request
  (`Ket.AI.Adapter`), relay it (`Ket.AI.Relay`) and answer with Ket's headers.

    * Aliases (04 §6.2): the resolved kind must be `chat` on these endpoints (`invalid_input`, `details.reason =
      "wrong_kind"`); the alias's `default_params` fill fields the client body lacks and the target's
      `params_override` replaces fields, by name in the ingress format (shortcut: Gemini bodies are forwarded
      unchanged, and names are not translated between formats until #74); routing-rule and hook params sit between
      the two. The primary alias's `retry.max_attempts`, `retry.ttfb_timeout_ms` and `total_timeout_ms` bound the
      attempt loop. `ket-model` is the serving alias and `ket-route-reason` `alias`, `direct`, `rule:<rtr_id>`,
      `hook`, `debug` or `fallback`. `models` (OpenRouter fallbacks) and `provider{}` never reach a provider that
      is not OpenRouter.

    * Non-streamed: the body is buffered (`max_body_bytes`, 32 MB) and sent unchanged; usage comes from
      `Ket.AI.Usage.extract/2`.
    * Streamed: client headers go out on the upstream's first 2xx, then every upstream chunk is written as is and fed
      to `Ket.AI.SSE.Scan`. A silent upstream gets `: ping` comments every `keepalive_ms` (15 s). A mid-stream
      failure ends the stream with the format's error event (§3.5).
    * Client abort (§3.6): `cancel` closes the upstream connection (usage estimated); `drain` keeps reading to EOF
      or `drain_max_ms` (300 s; `drain_cut`) with exact usage. The action comes from `ket-on-client-abort` (`sk`
      only), else the direct-model row, else `cancel`.
    * Attempts (§7.7), only before the first byte: the plan's targets in order, skipping open breakers and targets
      that cannot serve the ingress format natively. `401/403` from the provider → `502 provider_auth_failed`
      (fatal, the breaker opens for 5 min); `429` with `retry-after` ≤ 2 s is retried on the same target when it is
      the only one left, else the target is throttled and the next one tried; `408/5xx/529`, transport failures and
      timeouts fall back to the next target (context-length `400`s to a target with a larger window); other `4xx`
      are passed through. When every attempt failed, the last upstream error is passed through (or
      `upstream_error` (502) / `upstream_timeout` (504) / `no_healthy_target` (503)). Every attempt feeds
      `Ket.AI.Router.Health`.

  Every request ends with the telemetry event `[:ket, :ai, :request]` (measurements `duration_us`, `overhead_us`
  (Ket's own time, §3.2), `ttft_us`; metadata ids, formats, `status`, `abort_action`, `usage`, `usage_estimated`,
  `finish_reason`, `route_reason`, `route_trace`, `hook_status`, `tags`, `log_mode`, `attempt_log`,
  `cache_reset_reason`) and `Ket.AI.Observe.record/1` (#79): spend counters, the `ai_requests` row at the
  effective log level and, at `full`, the bodies. The response is captured for that (`Ket.AI.Capture`, §3.3)
  at every level.
  Request extensions read here (§2.2, headers win over body fields): `ket-user-id` (OA `user` /
  `safety_identifier`, AN `metadata.user_id`), `ket-conversation-id` (body `session_id`, `x-session-id`),
  `ket-message-id` (else a new `msg_`, answered as `ket-message-id`), `ket-client`, `ket-trace-id`,
  `ket-properties` (JSON object ≤ 4 KB, else OA `metadata`), `ket-log` and `ket-consent` / `x-ket-consent`.

  Accounting (04 §25.4): every finished request is priced at its target's catalog prices with zero-completion
  insurance (`Ket.AI.Cost.charge/3`). With OpenRouter's `usage: {include: true}` (always for `sk` callers) the
  response carries `cost`, `cost_details` and `cache_discount` (`KetWeb.AI.AccountingFields`): spliced into the
  usage object of a non-streamed body, or as a final usage event of a stream (OpenAI chat: before `data: [DONE]`).
  The `usage` field is not forwarded to non-OpenRouter providers. `ket-app`, `X-Title` or the `HTTP-Referer`
  (`Referer`) host name the request's `app`.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  shortcut: these are node settings with the alias mapping's retry values on top; per-env values (04 §3.6) plug in
  with #80.
  """
  import Plug.Conn

  require Logger

  alias Ket.AI.{
    Adapter,
    Attempt,
    Capture,
    Catalog,
    Cost,
    Formats,
    LogLevel,
    Observe,
    Relay,
    Router,
    Snapshot,
    Usage
  }

  alias Ket.AI.Router.Health
  alias Ket.AI.SSE.Scan
  alias Ket.Error
  alias KetWeb.AI
  alias KetWeb.AI.AccountingFields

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
        case prepare(conn, auth, format, raw, opts, rid) do
          {:ok, ctx} ->
            cfg = alias_config(cfg, ctx.target)

            ctx =
              Map.merge(ctx, %{
                cfg: cfg,
                rid: rid,
                t0: t0,
                ts_ms: ts_ms,
                auth: auth,
                deadline: now_ms() + total_timeout(ctx.target)
              })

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

  defp prepare(conn, auth, format, raw, opts, rid) do
    with {:ok, req} <- Formats.parse(format, raw, opts),
         snap = Snapshot.get(auth.env_id),
         {:ok, plan} <-
           Router.plan(snap, %{
             env_id: auth.env_id,
             rid: rid,
             req: req,
             headers: conn.req_headers,
             auth: auth
           }),
         [t | _] = plan.targets,
         :ok <- chat_kind(t) do
      {:ok,
       %{
         req: req,
         plan: plan,
         queue: plan.targets,
         target: t,
         first: t,
         adapter: nil,
         native: false,
         skipped: [],
         attempt_log: [],
         abort: abort_action(conn, auth, t, plan.abort),
         obs: observe_fields(conn, req),
         usage_include: usage_include?(auth, req),
         conversation_id: AI.header(conn, "ket-conversation-id"),
         client_headers: conn.req_headers
       }}
    end
  end

  # the attempt of target `t`: the client body with alias defaults (client wins), rule/hook params and the target's
  # overrides (target wins); Ket-only fields removed for non-OpenRouter providers
  defp attempt_for(ctx, t) do
    %Attempt{
      format: ctx.req.format,
      upstream_model: t.upstream_model,
      body: body_for(ctx.req.body, t, ctx.plan.params),
      op: ctx.req.op,
      forward_provider_prefs: Map.get(t, :forward_provider_prefs, false),
      stream: ctx.req.stream,
      client_headers: ctx.client_headers,
      conversation_id: ctx.conversation_id
    }
  end

  # 04 §25.4: OpenRouter's `usage: {include: true}`; always on for sk callers
  defp usage_include?(%{kind: :sk}, _req), do: true
  defp usage_include?(_auth, %{body: %{"usage" => %{"include" => true}}}), do: true
  defp usage_include?(_auth, _req), do: false

  # 04 §25.4 app attribution: ket-app, else OpenRouter's X-Title, else the HTTP-Referer (or browser Referer) host
  defp app(conn) do
    limit(AI.header(conn, "ket-app"), 128) || limit(AI.header(conn, "x-title"), 128) ||
      referer_host(AI.header(conn, "http-referer") || AI.header(conn, "referer"))
  end

  defp referer_host(nil), do: nil

  defp referer_host(url) when byte_size(url) <= 2048 do
    case URI.parse(url) do
      %URI{host: h} when is_binary(h) and h != "" -> limit(String.downcase(h), 128)
      _ -> nil
    end
  end

  defp referer_host(_), do: nil

  # 04 §2.2 request extensions for the row; headers win over body fields
  defp observe_fields(conn, req) do
    body = if is_map(req.body), do: req.body, else: %{}
    meta = if is_map(body["metadata"]), do: body["metadata"], else: %{}

    %{
      app_user_id:
        limit(
          AI.header(conn, "ket-user-id") || str(body["user"]) || str(body["safety_identifier"]) ||
            str(meta["user_id"]),
          200
        ),
      conversation_id:
        limit(
          AI.header(conn, "ket-conversation-id") || str(body["session_id"]) ||
            AI.header(conn, "x-session-id"),
          256
        ),
      message_id: message_id(AI.header(conn, "ket-message-id")),
      client: limit(AI.header(conn, "ket-client"), 64),
      app: app(conn),
      trace_id: limit(AI.header(conn, "ket-trace-id"), 128),
      properties: properties(AI.header(conn, "ket-properties"), meta),
      log_header: AI.header(conn, "ket-log"),
      consent_denied:
        LogLevel.consent_denied?(
          AI.header(conn, "ket-consent") || AI.header(conn, "x-ket-consent")
        )
    }
  end

  defp str(v) when is_binary(v) and v != "", do: v
  defp str(_), do: nil

  # over the limit is dropped, not cut: a cut id would join someone else's
  # header values are bytes: invalid UTF-8 would make every later JSON encode of the row raise
  defp limit(v, max) when is_binary(v) and byte_size(v) <= max and v != "",
    do: if(String.valid?(v), do: v)

  defp limit(_, _), do: nil

  defp message_id(h) do
    case h && Ket.ID.decode(h, "msg") do
      {:ok, _} -> h
      _ -> Ket.ID.generate("msg")
    end
  end

  defp properties(h, meta) when is_binary(h) and byte_size(h) <= 4096 do
    case Usage.decode(h) do
      %{} = m -> string_map(m)
      _ -> string_map(meta)
    end
  end

  defp properties(_h, meta), do: string_map(meta)

  defp string_map(m),
    do:
      m
      |> Enum.filter(fn {k, v} ->
        is_binary(k) and (is_binary(v) or is_number(v) or is_boolean(v))
      end)
      |> Enum.take(64)
      |> Map.new()

  defp total_timeout(%{mapping: %{total_timeout_ms: ms}}) when is_integer(ms) and ms > 0, do: ms
  defp total_timeout(_), do: 600_000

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

  defp body_for(body, t, params) when is_map(body) do
    # stored params come back through Jason (nil for null), the body encoder is :json (null is :null)
    defaults = t |> Map.get(:default_params, %{}) |> Map.reject(fn {_, v} -> v == nil end)
    override = t |> Map.get(:params_override, %{}) |> Map.reject(fn {_, v} -> v == nil end)
    params = Map.reject(params, fn {_, v} -> v == nil end)

    body =
      if defaults == %{} and override == %{} and params == %{},
        do: body,
        else: defaults |> Map.merge(body) |> Map.merge(params) |> Map.merge(override)

    # Ket routes `models[]` itself; `provider{}` is OpenRouter's (its adapter decides whether to forward it)
    body = Map.delete(body, "models")

    if t.provider.api_type == :openrouter,
      do: body,
      else: body |> Map.delete("provider") |> drop_usage_include()
  end

  defp body_for(body, _t, _params), do: body

  # `usage: {include: …}` is OpenRouter's (Ket answers it itself, 04 §25.4); other providers reject unknown fields
  defp drop_usage_include(%{"usage" => %{"include" => _}} = body), do: Map.delete(body, "usage")
  defp drop_usage_include(body), do: body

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

  # the sk header, else a hook's setAbortBehavior, else the target's setting
  defp abort_action(conn, auth, t, from_hook) do
    case {auth.kind, AI.header(conn, "ket-on-client-abort")} do
      {:sk, "drain"} -> :drain
      {:sk, "cancel"} -> :cancel
      _ -> from_hook || t.on_client_abort || :cancel
    end
  end

  # count_tokens to a target without the endpoint: an estimate (04 §2.1)
  defp dispatch(conn, %{req: %{op: :count_tokens}} = ctx) do
    t = ctx.target

    with {:ok, adapter} <- Adapter.module(t.provider),
         true <- t.provider.api_type in [:anthropic, :google],
         true <- ctx.req.format in adapter.formats(t.provider, :chat, t.upstream_model) do
      attempt(conn, %{ctx | adapter: adapter, native: true, queue: tl(ctx.queue)}, 1)
    else
      _ -> estimate(conn, ctx)
    end
  end

  defp dispatch(conn, ctx), do: next(conn, ctx, 0, nil)

  # the next attempt (§7.7): the first remaining target that is admitted and serves the format natively
  defp next(conn, %{queue: []} = ctx, n, last), do: exhausted(conn, ctx, n, last)

  defp next(conn, ctx, n, last) do
    if n >= ctx.cfg.max_attempts or now_ms() >= ctx.deadline do
      exhausted(conn, ctx, n, last)
    else
      [t | rest] = ctx.queue
      ctx = %{ctx | queue: rest}

      case usable(ctx, t) do
        {:ok, adapter} ->
          attempt(conn, %{ctx | target: t, adapter: adapter, native: true}, n + 1)

        {:skip, why} ->
          next(conn, %{ctx | skipped: ctx.skipped ++ [why]}, n, last)
      end
    end
  end

  defp usable(ctx, t) do
    p = t.provider

    if Health.admit?(Health.key(ctx.auth.env_id, t)) do
      case Adapter.module(p) do
        {:ok, m} ->
          if ctx.req.format in m.formats(p, :chat, t.upstream_model),
            do: {:ok, m},
            else: {:skip, {:format, p}}

        :error ->
          {:skip, {:custom, p}}
      end
    else
      {:skip, :breaker_open}
    end
  end

  # nothing left: the last failure, or why no target could be tried
  defp exhausted(conn, ctx, n, {:upstream, r, body}), do: pass_upstream(conn, ctx, r, body, n)
  defp exhausted(conn, ctx, n, {:error, %Error{} = e}), do: fail(conn, ctx, e, max(n, 1))

  defp exhausted(conn, ctx, n, nil) do
    e =
      case ctx.skipped do
        # shortcut: translation between formats arrives with #74; until then only passthrough
        [{:format, p} | _] ->
          Error.new(
            :unsupported_feature,
            "#{p.slug} (#{p.api_type}) does not serve #{ctx.req.format} natively"
          )

        [{:custom, p} | _] ->
          Error.new(
            :no_healthy_target,
            "custom provider #{p.slug} needs its conversion script (#139)"
          )

        [:breaker_open | _] ->
          Error.new(:no_healthy_target, "every target's circuit breaker is open")

        _ ->
          Error.new(:upstream_timeout, "the alias's total timeout passed before an attempt")
      end

    fail(conn, ctx, e, max(n, 1))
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
    t = ctx.target
    p = t.provider
    hkey = Health.key(ctx.auth.env_id, t)

    case ctx.adapter.build(p, %{attempt_for(ctx, t) | n: n}, ctx.req.raw) do
      {:ok, upstream} ->
        t_sent = now_us()
        ttfb = max(min(ctx.cfg.ttfb_timeout_ms, ctx.deadline - now_ms()), 1)

        case Relay.open(upstream, ttfb_ms: ttfb) do
          {:ok, %{status: s} = r} when s in 200..299 ->
            Health.record(hkey, :ok, ttft_ms: div(now_us() - t_sent, 1000))
            ctx = log_attempt(ctx, %{status: s})

            if ctx.req.stream,
              do: stream(conn, ctx, r, n, t_sent),
              else: whole(conn, ctx, r, n, t_sent)

          {:ok, r} ->
            upstream_error(conn, ctx, r, n)

          {:error, reason} ->
            Health.record(hkey, :error)
            e = transport_error(p, reason)
            next(conn, log_attempt(ctx, %{error: e.code}), n, {:error, e})
        end

      {:error, e} ->
        next(conn, log_attempt(ctx, %{error: e.code}), n, {:error, e})
    end
  end

  defp log_attempt(ctx, fields) do
    t = ctx.target

    entry =
      Map.merge(
        %{provider_id: t.provider.id, upstream_model: t.upstream_model, status: nil, error: nil},
        fields
      )

    %{ctx | attempt_log: ctx.attempt_log ++ [entry]}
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

    t = ctx.target
    hkey = Health.key(ctx.auth.env_id, t)
    ctx = log_attempt(ctx, %{status: r.status})

    case ctx.adapter.classify_error(r.status, r.headers, body) do
      # the only target left: retry it after a short retry-after (§7.7)
      {:retry, _, ms} when n < ctx.cfg.max_attempts and ctx.queue == [] ->
        if ms > 0, do: Process.sleep(ms)
        attempt(conn, ctx, n + 1)

      {verdict, :rate_limited, ms} when verdict in [:retry, :fallback] ->
        Health.record(hkey, :rate_limited, retry_ms: ms)
        next(conn, ctx, n, {:upstream, r, body})

      {:fallback, :context_length_exceeded, _} ->
        next(conn, %{ctx | queue: larger(ctx, t)}, n, {:upstream, r, body})

      {:fallback, _, _} ->
        Health.record(hkey, :error)
        next(conn, ctx, n, {:upstream, r, body})

      {:fatal, :provider_auth_failed, _} ->
        Health.record(hkey, :auth)

        fail(
          conn,
          ctx,
          Error.new(
            :provider_auth_failed,
            "provider #{t.provider.slug} rejected its key (#{r.status})"
          ),
          n
        )

      {_, _code, _} ->
        pass_upstream(conn, ctx, r, body, n)
    end
  end

  # a context-length failure only falls back to targets with a larger (or unknown) window
  defp larger(ctx, t) do
    case window(ctx, t) do
      nil -> ctx.queue
      cw -> Enum.filter(ctx.queue, &((window(ctx, &1) || cw + 1) > cw))
    end
  end

  defp window(ctx, t) do
    case Catalog.entry(t.provider, t.upstream_model, Snapshot.get(ctx.auth.env_id).overrides) do
      %{data: %{"context_window" => cw}} when is_integer(cw) -> cw
      _ -> nil
    end
  end

  defp pass_upstream(conn, ctx, r, body, n) do
    code =
      case ctx.adapter && ctx.adapter.classify_error(r.status, r.headers, body) do
        {_, code, _} -> code
        _ -> :upstream_error
      end

    conn =
      conn
      |> ket_headers(ctx, r, n)
      |> put_resp_header("content-type", content_type(r.headers, "application/json"))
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

        # no usage in the body: estimate output from its size, else it would count as an insured empty completion
        recorded = usage || estimated(nil, ctx, byte_size(body))
        charge = charge(ctx, recorded, :ok)

        out =
          if ctx.usage_include,
            do: AccountingFields.splice(ctx.req.format, body, usage, charge),
            else: body

        conn =
          conn
          |> ket_headers(ctx, r, n)
          |> server_timing(t_sent - ctx.t0 + (now_us() - t_done))
          |> put_resp_header("content-type", content_type(r.headers, "application/json"))
          |> send_resp(r.status, out)

        Health.usage(Health.key(ctx.auth.env_id, ctx.target), usage)

        emit(
          ctx,
          n,
          %{
            status: :ok,
            http_status: r.status,
            usage: recorded,
            charge: charge,
            usage_estimated: usage == nil,
            finish_reason: finish,
            response: body,
            response_kind: :json,
            upstream_us: t_done - t_sent
          },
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
      cap: Capture.new(ctx.cfg.max_body_bytes),
      gone_at: nil,
      action: nil,
      held_done: false
    }

    result =
      Relay.stream(r, acc, &relay(&1, &2, ctx),
        keepalive_ms: ctx.cfg.keepalive_ms,
        idle_ms: ctx.cfg.idle_timeout_ms
      )

    {status, acc} =
      case result do
        {:ok, acc} -> {if(acc.action, do: :client_aborted, else: :ok), acc}
        {:halted, acc} -> {:client_aborted, acc}
        {:error, reason, acc} -> {:upstream_error, mid_stream_error(acc, ctx, reason)}
      end

    scan = Scan.finish(acc.scan)
    exact = status == :ok or acc.action == :drain
    usage = Scan.usage(scan)
    if exact, do: Health.usage(Health.key(ctx.auth.env_id, ctx.target), usage)
    status = if status == :ok and scan.error, do: :upstream_error, else: status
    recorded = if(exact and usage, do: usage, else: estimated(usage, ctx, scan.out_bytes))
    charge = charge(ctx, recorded, status)
    acc = usage_tail(acc, ctx, status, usage || recorded, charge)

    emit(
      ctx,
      n,
      %{
        status: status,
        http_status: r.status,
        abort_action: acc.action,
        usage: recorded,
        charge: charge,
        usage_estimated: not (exact and usage != nil),
        finish_reason: scan.finish,
        first_token_at: scan.first_token_at,
        response: acc.cap,
        response_kind: :sse,
        upstream_us: now_us() - t_sent
      },
      now_us(),
      overhead
    )

    acc.conn
  end

  defp relay({:data, bin}, acc, ctx) do
    acc = %{acc | scan: Scan.feed(acc.scan, bin, now_us()), cap: Capture.add(acc.cap, bin)}

    case hold_done(bin, ctx) do
      {:held, rest} -> write(%{acc | held_done: true}, rest, ctx)
      :pass -> write(acc, bin, ctx)
    end
  end

  defp relay(:ping, acc, ctx), do: write(acc, ": ping\n\n", ctx)

  # 04 §25.4: with usage included, OpenAI chat's `data: [DONE]` waits until the usage chunk is out.
  # shortcut: a [DONE] split across two upstream chunks passes through (the usage chunk then follows it)
  defp hold_done(bin, %{usage_include: true, req: %{format: :oa_chat}}) do
    case :binary.split(bin, "data: [DONE]") do
      [before, tail] -> if String.trim(tail) == "", do: {:held, before}, else: :pass
      _ -> :pass
    end
  end

  defp hold_done(_bin, _ctx), do: :pass

  # the final usage event of a stream with usage included (a complete stream only: a failed one already ended with
  # the format's error event, a gone client gets nothing)
  defp usage_tail(%{gone_at: nil} = acc, %{usage_include: true} = ctx, :ok, usage, charge) do
    tail = AccountingFields.stream_event(ctx.req.format, ctx.rid, ctx.req.model, usage, charge)
    tail = if acc.held_done, do: [tail, "data: [DONE]" <> <<10, 10>>], else: tail

    case chunk(acc.conn, tail) do
      {:ok, conn} -> %{acc | conn: conn}
      {:error, _} -> acc
    end
  end

  defp usage_tail(%{held_done: true, gone_at: nil} = acc, _ctx, _status, _usage, _charge) do
    case chunk(acc.conn, "data: [DONE]" <> <<10, 10>>) do
      {:ok, conn} -> %{acc | conn: conn}
      {:error, _} -> acc
    end
  end

  defp usage_tail(acc, _ctx, _status, _usage, _charge), do: acc

  # what the request costs at the target's catalog prices, with zero-completion insurance (04 §25.4)
  defp charge(ctx, usage, status) do
    snap = Snapshot.get(ctx.auth.env_id)
    p = ctx.target.provider
    prices = Cost.prices(snap, p.id, ctx.target.upstream_model)
    Map.put(Cost.charge(usage, prices, status), :breakdown, Cost.breakdown(usage, prices))
  end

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
      |> put_resp_header("ket-model", ctx.target[:alias] || ctx.plan.model || ctx.req.model || "")
      |> put_resp_header("ket-provider", ctx.target.provider.id)
      |> put_resp_header("ket-upstream-model", ctx.target.upstream_model)
      |> put_resp_header("ket-attempts", Integer.to_string(n))
      |> put_resp_header("ket-route-reason", route_reason(ctx))

    Enum.reduce(r.headers, conn, fn {k, v}, conn ->
      case upstream_header(k) do
        nil -> conn
        name -> put_resp_header(conn, name, v)
      end
    end)
  end

  # the plan's reason, `fallback` once another target than the planned first one serves
  defp route_reason(ctx) do
    if fallback?(ctx), do: "fallback", else: ctx.plan.reason
  end

  defp fallback?(ctx),
    do:
      {ctx.target.provider.id, ctx.target.upstream_model} !=
        {ctx.first.provider.id, ctx.first.upstream_model}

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
          model: ctx.target[:alias] || ctx.plan.model || ctx.req.model,
          alias_id: ctx.target[:alias_id],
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
          route_reason: route_reason(ctx),
          route_trace: ctx.plan.trace,
          hook_status: ctx.plan.hook_status,
          tags: ctx.plan.tags,
          log_mode: ctx.plan.log_mode,
          attempt_log: ctx.attempt_log,
          # the owner's rule (04 A8): a provider or model change resets the prompt cache
          cache_reset_reason: if(fallback?(ctx), do: "fallback")
        },
        Map.drop(fields, [:first_token_at, :response, :response_kind, :upstream_us, :charge])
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
        model: ctx.req.model,
        alias: ctx.target[:alias],
        alias_id: ctx.target[:alias_id],
        route_reason: route_reason(ctx),
        script_log_mode: ctx.plan.log_mode,
        provider_id: p.id,
        provider_slug: p.slug,
        api_type: p.api_type,
        upstream_model: ctx.target.upstream_model,
        ingress_format: ctx.req.format,
        egress_format: ctx.req.format,
        translated: false,
        stream: ctx.req.stream,
        attempts: n,
        status: fields[:status],
        abort_action: fields[:abort_action],
        error: fields[:error],
        http_status: fields[:http_status],
        usage: fields[:usage],
        usage_estimated: fields[:usage_estimated] == true,
        finish_reason: fields[:finish_reason],
        duration_us: t_end - ctx.t0,
        ttft_us: ttft,
        overhead_us: overhead_us,
        upstream_us: fields[:upstream_us],
        request_body: ctx.req.raw,
        response: fields[:response],
        response_kind: fields[:response_kind],
        charge: fields[:charge]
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
