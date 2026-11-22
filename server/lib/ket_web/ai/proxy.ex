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

  Every request ends with the telemetry event `[:ket, :ai, :request]` (measurements `duration_us`, `overhead_us`
  (Ket's own time, §3.2), `ttft_us`; metadata ids, formats, `status`, `abort_action`, `usage`, `usage_estimated`,
  `finish_reason`) and `Ket.AI.Observe.record/1` (#79): spend counters, the `ai_requests` row at the effective log
  level and, at `full`, the bodies. The response is captured for that (`Ket.AI.Capture`, §3.3) at every level.
  Request extensions read here (§2.2, headers win over body fields): `ket-user-id` (OA `user` /
  `safety_identifier`, AN `metadata.user_id`), `ket-conversation-id` (body `session_id`, `x-session-id`),
  `ket-message-id` (else a new `msg_`, answered as `ket-message-id`), `ket-client`, `ket-trace-id`,
  `ket-properties` (JSON object ≤ 4 KB, else OA `metadata`), `ket-log` and `ket-consent` / `x-ket-consent`.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  shortcut: these are node settings; per-alias and per-env values (04 §3.6, §7.7) plug in with #75/#80.
  """
  import Plug.Conn

  require Logger

  alias Ket.AI.{
    Adapter,
    Attempt,
    Budgets,
    Capture,
    Cost,
    Formats,
    LogLevel,
    Observe,
    Relay,
    Snapshot,
    Usage
  }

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
    ts_ms = System.os_time(:millisecond)
    cfg = config(conn)

    case read_all(conn, cfg.max_body_bytes, [], 0) do
      {:ok, raw, conn} ->
        case prepare(conn, auth, format, raw, opts) do
          {:ok, ctx} ->
            ctx = Map.merge(ctx, %{cfg: cfg, rid: rid, t0: t0, ts_ms: ts_ms, auth: auth})
            admit(put_resp_header(conn, "ket-message-id", ctx.obs.message_id), ctx)

          {:error, e} ->
            AI.error(conn, format, e, rid)
        end

      {:error, e, conn} ->
        AI.error(conn, format, e, rid)
    end
  end

  # budgets and rate limits (04 §10.2, §10.3); slots and reservations are given back however the request ends
  defp admit(conn, %{req: %{op: :count_tokens}} = ctx), do: dispatch(conn, ctx)

  defp admit(conn, ctx) do
    case Budgets.admit(ctx.snap, admission_facts(ctx)) do
      {:ok, adm} ->
        case downgrade(conn, ctx, adm) do
          {:ok, ctx} ->
            try do
              conn
              |> put_headers(adm.headers)
              |> dispatch(%{ctx | adm: adm})
            after
              Budgets.release(adm)
            end

          {:error, e} ->
            Budgets.release(adm)
            fail(conn, ctx, e, 0)
        end

      {:error, e, headers} ->
        fail(put_headers(conn, headers), ctx, e, 0)
    end
  end

  defp admission_facts(ctx) do
    req = ctx.req
    t = ctx.target
    est = Budgets.estimate(req.body, req.est_input_tokens, ctx.auth.kind)

    %{
      env_id: ctx.auth.env_id,
      project_id: ctx.snap.env.project_id,
      tz: ctx.snap.env.tz,
      key_id: ctx.auth.key_id,
      kind: ctx.auth.kind,
      user_id: user_id(ctx.auth.env_id, ctx.obs.app_user_id),
      alias_id: nil,
      model: req.model,
      est_tokens: est,
      est_cost:
        Cost.compute(
          %{input: req.est_input_tokens, output: est - req.est_input_tokens},
          Cost.prices(t.provider.id, t.upstream_model)
        )
    }
  end

  defp user_id(env_id, u) when is_binary(u), do: Ket.ID.derive_user(env_id, :app_user, u)
  defp user_id(_env_id, _u), do: nil

  defp downgrade(_conn, ctx, %{downgrade: nil}), do: {:ok, ctx}

  defp downgrade(conn, ctx, %{downgrade: model}) do
    with {:ok, ctx} <- target(%{ctx | route: "budget"}, conn, ctx.auth, model),
         do: {:ok, %{ctx | req: %{ctx.req | model: model}}}
  end

  defp put_headers(conn, headers),
    do: Enum.reduce(headers, conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)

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
         {:ok, obs} <- identity(conn, auth, observe_fields(conn, req)),
         :ok <- vk_model(auth, req.model) do
      target(
        %{req: req, snap: snap, obs: obs, route: "direct", adm: Budgets.none()},
        conn,
        auth,
        req.model
      )
    end
  end

  defp target(ctx, conn, auth, model) do
    req = ctx.req

    with {:ok, [t | _]} <- Snapshot.resolve(ctx.snap, model, auth.kind),
         {:ok, adapter} <- adapter(t.provider) do
      {:ok,
       Map.merge(ctx, %{
         target: t,
         adapter: adapter,
         native: req.format in adapter.formats(t.provider, :chat, t.upstream_model),
         abort: abort_action(conn, auth, t),
         attempt: %Attempt{
           format: req.format,
           upstream_model: t.upstream_model,
           body: req.body,
           op: req.op,
           stream: req.stream,
           client_headers: conn.req_headers,
           conversation_id: AI.header(conn, "ket-conversation-id")
         }
       })}
    end
  end

  # 04 §10.4: what a virtual key may name, and who its caller is
  defp vk_model(%{kind: :vk, vk: vk}, model) do
    if Budgets.model_allowed?(vk, model || "default"),
      do: :ok,
      else:
        {:error,
         Error.new(:model_not_allowed, "this key may not use #{inspect(model || "default")}")}
  end

  defp vk_model(_auth, _model), do: :ok

  defp identity(conn, %{kind: :vk, vk: vk, env_id: env_id}, obs) do
    sub =
      case AI.header(conn, "ket-user-token") do
        nil ->
          nil

        token ->
          case Ket.Keys.verify_user_token(env_id, token) do
            {:ok, sub} -> sub
            {:error, _} -> nil
          end
      end

    # only the ket-user-id header is a claim to check; body ids (OpenAI `user` and kin) lose to the token or binding
    claimed = limit(AI.header(conn, "ket-user-id"), 200)

    cond do
      vk.require_user_token and sub == nil ->
        {:error, Error.new(:unauthenticated, "this key needs a valid ket-user-token")}

      sub != nil and claimed not in [nil, sub] ->
        {:error, Error.new(:forbidden, "ket-user-id does not match the ket-user-token")}

      vk.bound_user_id != nil and (sub || claimed) not in [nil, vk.bound_user_id] ->
        {:error, Error.new(:forbidden, "this key is bound to another user")}

      true ->
        {:ok, %{obs | app_user_id: vk.bound_user_id || sub || obs.app_user_id}}
    end
  end

  defp identity(_conn, _auth, obs), do: {:ok, obs}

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
  defp limit(v, max) when is_binary(v) and byte_size(v) <= max and v != "", do: v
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
        {u, finish} = Usage.extract(ctx.req.format, body)

        conn =
          conn
          |> ket_headers(ctx, r, n)
          |> server_timing(t_sent - ctx.t0 + (now_us() - t_done))
          |> put_resp_header("content-type", content_type(r.headers, "application/json"))
          |> send_resp(r.status, body)

        usage = Usage.normalize(ctx.req.format, u)

        emit(
          ctx,
          n,
          %{
            status: :ok,
            http_status: r.status,
            usage: usage || estimated(nil, ctx, 0),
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
      action: nil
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

  defp relay({:data, bin}, acc, ctx),
    do:
      write(
        %{acc | scan: Scan.feed(acc.scan, bin, now_us()), cap: Capture.add(acc.cap, bin)},
        bin,
        ctx
      )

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
      |> put_resp_header("ket-route-reason", ctx.route)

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
    Budgets.settle(ctx.adm, Observe.tokens(fields[:usage]))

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
          error: nil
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
        model: ctx.req.model,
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
