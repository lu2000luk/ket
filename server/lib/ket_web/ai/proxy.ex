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
      `hook`, `debug`, `prompt`, `guardrail` or `fallback`. `models` (OpenRouter fallbacks) and `provider{}` never
      reach a provider that is not OpenRouter.
    * Managed prompts (§15.1): `model: "ket/prompt:<slug>[@label]"` renders the labelled version
      (`Ket.AI.Prompts.render/4`) with the body's `ket_prompt_variables` and extra turns, then routes the version's
      model through the router.
    * Guardrails (§14, `Ket.AI.Guardrails`): pre checks run on the routed request (block, redact, flag, route); post
      checks on the response (non-streamed: block, redact, flag, and the pre-redaction placeholders are put back;
      streamed: after the stream, or before it is sent in `buffered` mode).
    * Response cache (§8.7, `Ket.AI.Cache`): with `ket-cache: on`, the key is computed after routing (first planned
      target) and a hit replays the stored bytes (streams: the SSE chunks at full speed) with `ket-cache: hit`, no
      upstream call and zero usage (`saved_usage` = the original's). `n > 1` (or Gemini `candidateCount > 1`)
      bypasses it.
    * Non-streamed: the body is buffered (`max_body_bytes`, 32 MB) and sent unchanged unless a post guardrail or
      rehydration changed it; usage comes from `Ket.AI.Usage.extract/2`.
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
  `cache_reset_reason`, `conversation_id`, `message_id`, `parent_message_id`, `conv_state`,
  `conversation_hook_status`, `cache_status` (`none | hit | miss | bypass`), `saved_usage`, `guardrail_flags`,
  `prompt_version_id`, `origin`, `purpose`), which the `ai_requests` writer (#79) consumes.

  Conversations (04 §9): a request with a conversation answers `ket-conversation-id: cnv_…` and `ket-message-id:
  msg_…` (the client's `ket-message-id` when it is a `msg_` id, else a new one; its parent is the conversation's last
  message). After a served response the conversation's counters are cast to its owner (`Ket.AI.Conversations.record/2`,
  usage, cost at the target's catalog prices, last target) and the `.background` conversation hooks run with this
  request's usage counted.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  shortcut: these are node settings with the alias mapping's retry values on top; per-env values (04 §3.6) plug in
  with #80.
  """
  import Plug.Conn

  alias Ket.AI.{
    Adapter,
    Attempt,
    Cache,
    Catalog,
    Conversations,
    Evals,
    Formats,
    Guardrails,
    Prompts,
    Relay,
    Router,
    Snapshot,
    Text,
    Usage
  }

  alias Ket.AI.Router.Health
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
  @collect_max 1_048_576
  @cache_entry_max 256 * 1024

  @doc "Proxies one chat request of ingress `format` for the authenticated key `auth`."
  @spec call(Plug.Conn.t(), map(), atom(), keyword(), String.t()) :: Plug.Conn.t()
  def call(conn, auth, format, opts, rid) do
    t0 = now_us()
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
                auth: auth,
                deadline: now_ms() + total_timeout(ctx.target)
              })

            dispatch(conn, ctx)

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
         requested = req.model,
         snap = Snapshot.get(auth.env_id),
         {:ok, req, prompt} <- prompt(snap, req, auth),
         {:ok, plan} <-
           Router.plan(snap, %{
             env_id: auth.env_id,
             rid: rid,
             req: req,
             headers: conn.req_headers,
             auth: auth
           }),
         {:ok, req, plan, guard} <- pre_guard(snap, req, plan, auth, requested),
         [t | _] = plan.targets,
         :ok <- chat_kind(t) do
      {cache, req} = cache_opts(conn, req, t, auth.env_id, plan.params)

      {:ok,
       %{
         req: req,
         requested: requested,
         plan: plan,
         queue: plan.targets,
         target: t,
         first: t,
         adapter: nil,
         native: false,
         skipped: [],
         attempt_log: [],
         abort: abort_action(conn, auth, t, plan.abort),
         guard: guard,
         cache: cache,
         online: online(snap, req, plan, t, requested),
         prompt_version_id: prompt && prompt.id,
         prompt_ref: prompt && requested,
         reason: guard.reason || if(prompt, do: "prompt", else: plan.reason),
         conversation_id: AI.header(conn, "ket-conversation-id"),
         message_id: plan.conversation && message_id(AI.header(conn, "ket-message-id")),
         client_headers: conn.req_headers
       }}
    end
  end

  defp message_id(id) when is_binary(id) do
    case Ket.ID.decode(id, "msg") do
      {:ok, _} -> id
      :error -> Ket.ID.generate("msg")
    end
  end

  defp message_id(_), do: Ket.ID.generate("msg")

  # the attempt of target `t`: the client body with alias defaults (client wins), rule/hook params and the target's
  # overrides (target wins); Ket-only fields removed for non-OpenRouter providers. Gemini bodies are forwarded as
  # bytes unless Ket rewrote them (a prompt, a redaction)
  defp attempt_for(ctx, t) do
    %Attempt{
      format: ctx.req.format,
      upstream_model: t.upstream_model,
      body: body_for(attempt_body(ctx.req), t, ctx.plan.params),
      op: ctx.req.op,
      forward_provider_prefs: Map.get(t, :forward_provider_prefs, false),
      stream: ctx.req.stream,
      client_headers: ctx.client_headers,
      conversation_id: ctx.conversation_id
    }
  end

  defp attempt_body(%{format: :gm_gen} = req), do: if(req[:dirty], do: req.body)
  defp attempt_body(req), do: req.body

  # the body decoded (Gemini's is only decoded when a feature needs it)
  defp decoded(%{body: nil, raw: raw} = req), do: %{req | body: Usage.decode(raw)}
  defp decoded(req), do: req

  # a Gemini body carries no model (it is in the path): `model` is kept on the request only
  defp rebody(req, %{} = body) do
    {model, body} =
      if req.format == :gm_gen, do: Map.pop(body, "model"), else: {body["model"], body}

    raw = Text.encode(body)

    req
    |> Map.merge(%{
      body: body,
      raw: raw,
      model: if(is_binary(model), do: model, else: req.model),
      stream:
        if(req.format == :gm_gen,
          do: req.stream,
          else: req.op == :chat and body["stream"] == true
        ),
      est_input_tokens: div(byte_size(raw), 4)
    })
    |> Map.put(:dirty, true)
  end

  # `ket/prompt:<slug>[@label]` (04 §15.1): the rendered version with its model, which the router then routes
  defp prompt(snap, req, auth) do
    case Prompts.parse_ref(req.model) do
      {:ok, slug, label} ->
        req = decoded(req)

        with {:ok, v} <- prompt_version(snap, slug, label),
             {:ok, [t | _]} <- Snapshot.resolve(snap, v.model, auth.kind),
             {:ok, body} <- json_object(req.body),
             {:ok, body} <- Prompts.render(v, req.format, body, t.provider.api_type) do
          req = rebody(req, body)
          {:ok, %{req | model: v.model}, v}
        end

      :no ->
        {:ok, req, nil}
    end
  end

  defp json_object(%{} = body), do: {:ok, body}
  defp json_object(_), do: {:error, Error.new(:invalid_input, "the body is not a JSON object")}

  defp prompt_version(snap, slug, label) do
    case Map.fetch(snap.prompts, {slug, label}) do
      {:ok, v} ->
        {:ok, v}

      :error ->
        {:error,
         Error.new(:unknown_model, "no prompt #{slug} with label #{label} in this environment")}
    end
  end

  # pre guardrails on the routed request; `route:<model>` replaces the planned targets with that model's
  defp pre_guard(snap, req, plan, auth, requested) do
    models =
      Enum.uniq(Enum.reject([requested, req.model, plan.model, plan_alias(plan)], &is_nil/1))

    pre = Guardrails.applicable(snap.guardrails, :pre, models, auth.key_id)
    post = Guardrails.applicable(snap.guardrails, :post, models, auth.key_id)
    guard = %{post: post, back: %{}, flags: [], reason: nil}

    if pre == [] do
      {:ok, req, plan, guard}
    else
      req = decoded(req)

      with {:ok, r} <-
             Guardrails.pre(pre, %{
               format: req.format,
               body: req.body,
               est_input_tokens: req.est_input_tokens
             }) do
        req = if r.changed, do: rebody(req, r.body), else: req
        guard = %{guard | back: r.back, flags: r.flags}

        case r.route do
          nil ->
            {:ok, req, plan, guard}

          model ->
            with {:ok, targets} <- Snapshot.resolve(snap, model, auth.kind),
                 do: {:ok, req, %{plan | targets: targets}, %{guard | reason: "guardrail"}}
        end
      end
    end
  end

  # online evals (04 §15.3) sampling this request; never with a hook's log mode none / metadata
  defp online(snap, req, plan, t, requested) do
    if req.op == :chat and plan.log_mode not in ["none", "metadata"],
      do:
        Evals.sample(Map.get(snap, :online_evals, []), [
          requested,
          plan.model,
          t[:alias],
          req.model
        ]),
      else: []
  end

  defp online_after(%{online: []}, _n, _text), do: :ok
  defp online_after(_ctx, 0, _text), do: :ok

  defp online_after(ctx, _n, text) do
    req = decoded(ctx.req)

    input =
      if is_map(req.body),
        do: req.format |> Text.request_strings(req.body) |> Enum.join("
"),
        else: ""

    Evals.enqueue_online(ctx.online, %{
      env_id: ctx.auth.env_id,
      request_id: ctx.rid,
      model: model_name(ctx),
      input: input,
      output: text
    })
  end

  defp plan_alias(%{targets: [t | _]}), do: t[:alias]
  defp plan_alias(_plan), do: nil

  defp cache_opts(conn, req, t, env_id, params) do
    case Cache.options(AI.header(conn, "ket-cache")) do
      nil ->
        {nil, req}

      _o when req.op != :chat ->
        {nil, req}

      o ->
        req = decoded(req)

        cond do
          not is_map(req.body) ->
            {nil, req}

          multi?(req.body) ->
            {Map.merge(o, %{
               read: false,
               write: false,
               status: :bypass,
               warning: "n > 1 is not cached"
             }), req}

          true ->
            key =
              Cache.key(
                env_id,
                t.provider.id,
                t.upstream_model,
                req.format,
                req.op,
                req.stream,
                body_for(req.body, t, params)
              )

            {Map.merge(o, %{key: key, status: if(o.read, do: :miss, else: :bypass), warning: nil}),
             req}
        end
    end
  end

  defp multi?(body) do
    n = body["n"] || get_in(body, ["generationConfig", "candidateCount"])
    is_integer(n) and n > 1
  end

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
    if t.provider.api_type == :openrouter, do: body, else: Map.delete(body, "provider")
  end

  defp body_for(body, _t, _params), do: body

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

  defp dispatch(conn, ctx), do: cached(conn, ctx)

  defp cached(conn, %{cache: %{read: true, key: key}} = ctx) do
    case Cache.get(key, ctx.auth.env_id, ctx.requested) do
      nil ->
        Cache.count(ctx.auth.env_id, :miss)
        next(conn, ctx, 0, nil)

      value ->
        Cache.count(ctx.auth.env_id, :hit)
        hit(conn, put_in(ctx.cache.status, :hit), value)
    end
  end

  defp cached(conn, %{cache: %{status: :bypass}} = ctx) do
    Cache.count(ctx.auth.env_id, :bypass)
    next(conn, ctx, 0, nil)
  end

  defp cached(conn, ctx), do: next(conn, ctx, 0, nil)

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
      |> ket_headers(ctx, r.headers, n)
      |> put_resp_header("content-type", content_type(r.headers, "application/json"))
      |> send_resp(r.status, body)

    emit(ctx, n, %{status: :upstream_error, error: code, http_status: r.status}, now_us(), 0)
    conn
  end

  defp fail(conn, ctx, %Error{} = e, n, extra \\ %{}) do
    conn = AI.error(conn, ctx.req.format, e, ctx.rid)

    fields =
      %{status: :error} |> Map.merge(extra) |> Map.merge(%{error: e.code, http_status: e.status})

    emit(ctx, n, fields, now_us(), 0)
    conn
  end

  # --- non-streamed -----------------------------------------------------------------------------------------------

  defp whole(conn, ctx, r, n, t_sent) do
    case Relay.read_body(r, ctx.cfg.max_body_bytes, ctx.cfg.ttfb_timeout_ms) do
      {:ok, body} ->
        t_done = now_us()
        {u, finish} = Usage.extract(ctx.req.format, body)
        usage = Usage.normalize(ctx.req.format, u)
        Health.usage(Health.key(ctx.auth.env_id, ctx.target), usage)
        ctype = content_type(r.headers, "application/json")

        store(ctx, fn ->
          %{status: r.status, content_type: ctype, body: body, usage: usage}
        end)

        fields = %{
          http_status: r.status,
          usage: usage || estimated(nil, ctx, 0),
          usage_estimated: usage == nil,
          finish_reason: finish
        }

        respond(conn, ctx, r.headers, n, r.status, ctype, body, fields, fn ->
          t_sent - ctx.t0 + (now_us() - t_done)
        end)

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

  # post guardrails and rehydration, then the response (shared by upstream bodies and cache hits)
  defp respond(conn, ctx, up_headers, n, status, ctype, body, fields, overhead) do
    case Guardrails.post(ctx.guard.post, ctx.req.format, body, ctx.guard.back) do
      {:ok, out, flags} ->
        ov = overhead.()

        conn =
          conn
          |> ket_headers(ctx, up_headers, n)
          |> server_timing(ov)
          |> put_resp_header("content-type", ctype)
          |> send_resp(status, out)

        emit(
          ctx,
          n,
          Map.merge(fields, %{status: :ok, guardrail_flags: ctx.guard.flags ++ flags}),
          now_us(),
          ov
        )

        if ctx.online != [] and n > 0,
          do: online_after(ctx, n, Text.output(ctx.req.format, Usage.decode(out) || %{}))

        conn

      {:error, e, flags} ->
        fail(
          conn,
          ctx,
          e,
          n,
          Map.merge(fields, %{
            status: :guardrail_blocked,
            guardrail_flags: ctx.guard.flags ++ flags
          })
        )
    end
  end

  # --- cache ------------------------------------------------------------------------------------------------------

  defp store(%{cache: %{write: true, key: key, ttl_ms: ttl}} = ctx, value) do
    Cache.put(key, ctx.auth.env_id, ctx.requested, value.(), ttl)
  end

  defp store(_ctx, _value), do: :ok

  defp hit(conn, ctx, %{body: body} = v) do
    {_, finish} = Usage.extract(ctx.req.format, body)

    fields = %{
      http_status: v.status,
      usage: zero(ctx),
      saved_usage: v.usage,
      finish_reason: finish
    }

    respond(conn, ctx, [], 0, v.status, v.content_type, body, fields, fn -> now_us() - ctx.t0 end)
  end

  defp hit(conn, ctx, %{chunks: chunks} = v) do
    source = fn acc, fun ->
      Enum.reduce_while(chunks, {:ok, acc}, fn bin, {:ok, acc} ->
        case fun.({:data, bin}, acc) do
          {:cont, acc} -> {:cont, {:ok, acc}}
          {:halt, acc} -> {:halt, {:halted, acc}}
        end
      end)
    end

    run_stream(conn, ctx, %{status: v.status, headers: []}, 0, now_us(), source, v.usage)
  end

  defp zero(ctx), do: Usage.normalize(ctx.req.format, %{})

  # --- streamed ---------------------------------------------------------------------------------------------------

  defp stream(conn, ctx, r, n, t_sent) do
    source = fn acc, fun ->
      Relay.stream(r, acc, fun,
        keepalive_ms: ctx.cfg.keepalive_ms,
        idle_ms: ctx.cfg.idle_timeout_ms
      )
    end

    run_stream(conn, ctx, r, n, t_sent, source, nil)
  end

  # n = 0 is a cache replay (`saved` the cached usage), else an upstream stream
  defp run_stream(conn, ctx, r, n, t_sent, source, saved) do
    t_head = now_us()
    post = ctx.guard.post
    hold = Enum.any?(post, &(&1.stream_mode == :buffered))
    write_cache = n > 0 and match?(%{write: true}, ctx.cache)
    collect = hold or post != [] or write_cache or (n > 0 and ctx.online != [])

    conn = if hold, do: conn, else: open_stream(conn, ctx, r, n, t_sent, t_head)
    overhead = t_sent - ctx.t0 + (now_us() - t_head)

    acc = %{
      conn: conn,
      scan: Scan.new(ctx.req.format),
      gone_at: nil,
      action: nil,
      buf: if(collect, do: [], else: nil),
      size: 0,
      hold: hold,
      cap: if(hold, do: ctx.cfg.max_body_bytes, else: @collect_max)
    }

    {status, acc} =
      case source.(acc, &relay(&1, &2, ctx)) do
        {:ok, acc} -> {if(acc.action, do: :client_aborted, else: :ok), acc}
        {:halted, %{hold: true, buf: :overflow} = acc} -> {:upstream_error, acc}
        {:halted, acc} -> {:client_aborted, acc}
        {:error, reason, acc} -> {:upstream_error, mid_stream_error(acc, ctx, reason)}
      end

    scan = Scan.finish(acc.scan)
    exact = status == :ok or acc.action == :drain
    usage = Scan.usage(scan)
    if exact and n > 0, do: Health.usage(Health.key(ctx.auth.env_id, ctx.target), usage)
    status = if status == :ok and scan.error, do: :upstream_error, else: status
    {conn, status, flags} = finish_stream(acc, ctx, r, n, t_sent, t_head, status)

    if write_cache and status == :ok and is_list(acc.buf) and acc.size <= @cache_entry_max,
      do: store(ctx, fn -> %{status: r.status, chunks: Enum.reverse(acc.buf), usage: usage} end)

    usage_fields =
      if n == 0,
        do: %{usage: zero(ctx), saved_usage: saved, usage_estimated: false},
        else: %{
          usage: if(exact and usage, do: usage, else: estimated(usage, ctx, scan.out_bytes)),
          usage_estimated: not (exact and usage != nil)
        }

    emit(
      ctx,
      n,
      Map.merge(usage_fields, %{
        status: status,
        http_status: r.status,
        abort_action: acc.action,
        finish_reason: scan.finish,
        first_token_at: scan.first_token_at,
        guardrail_flags: ctx.guard.flags ++ flags
      }),
      now_us(),
      overhead
    )

    if status == :ok and is_list(acc.buf),
      do: online_after(ctx, n, Text.sse_output(ctx.req.format, Enum.reverse(acc.buf)))

    conn
  end

  defp open_stream(conn, ctx, r, n, t_sent, t_head) do
    conn
    |> ket_headers(ctx, r.headers, n)
    |> put_resp_header("content-type", "text/event-stream")
    |> put_resp_header("cache-control", "no-cache")
    |> put_resp_header("x-accel-buffering", "no")
    |> server_timing(t_sent - ctx.t0 + (now_us() - t_head))
    |> send_chunked(r.status)
  end

  # post guardrails on the streamed text; a held (`buffered`) stream is sent, or refused, only now
  defp finish_stream(%{hold: false} = acc, ctx, _r, _n, _t_sent, _t_head, status) do
    flags =
      case {ctx.guard.post, acc.buf} do
        {[_ | _] = post, buf} when is_list(buf) ->
          {:ok, flags} =
            Guardrails.post_text(post, Text.sse_output(ctx.req.format, Enum.reverse(buf)))

          flags

        _ ->
          []
      end

    {acc.conn, status, flags}
  end

  defp finish_stream(acc, ctx, r, n, t_sent, t_head, status) do
    if status == :upstream_error or not is_list(acc.buf) do
      e = Error.new(:upstream_error, "the provider's stream failed or is too large to check")
      {AI.error(acc.conn, ctx.req.format, e, ctx.rid), :upstream_error, []}
    else
      bytes = acc.buf |> Enum.reverse() |> IO.iodata_to_binary()

      case Guardrails.post_text(ctx.guard.post, Text.sse_output(ctx.req.format, bytes)) do
        {:ok, flags} ->
          conn = open_stream(acc.conn, ctx, r, n, t_sent, t_head)

          case chunk(conn, bytes) do
            {:ok, conn} -> {conn, status, flags}
            {:error, _} -> {conn, :client_aborted, flags}
          end

        {:error, e, flags} ->
          {AI.error(acc.conn, ctx.req.format, e, ctx.rid), :guardrail_blocked, flags}
      end
    end
  end

  defp relay({:data, bin}, acc, ctx) do
    acc = collect(%{acc | scan: Scan.feed(acc.scan, bin, now_us())}, bin)

    cond do
      not acc.hold -> write(acc, bin, ctx)
      acc.buf == :overflow -> {:halt, acc}
      true -> {:cont, acc}
    end
  end

  defp relay(:ping, %{hold: true} = acc, _ctx), do: {:cont, acc}
  defp relay(:ping, acc, ctx), do: write(acc, ": ping\n\n", ctx)

  defp collect(%{buf: buf, size: size, cap: cap} = acc, bin) when is_list(buf) do
    size = size + byte_size(bin)

    if size <= cap,
      do: %{acc | buf: [bin | buf], size: size},
      else: %{acc | buf: :overflow, size: size}
  end

  defp collect(acc, _bin), do: acc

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

  defp mid_stream_error(%{gone_at: nil, hold: false} = acc, ctx, reason) do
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

  # the name the client sees: the prompt ref, else the serving alias, else the planned model
  defp model_name(ctx),
    do: ctx.prompt_ref || ctx.target[:alias] || ctx.plan.model || ctx.req.model

  defp ket_headers(conn, ctx, up_headers, n) do
    conn =
      conn
      |> put_resp_header("ket-model", model_name(ctx) || "")
      |> put_resp_header("ket-provider", ctx.target.provider.id)
      |> put_resp_header("ket-upstream-model", ctx.target.upstream_model)
      |> put_resp_header("ket-attempts", Integer.to_string(n))
      |> put_resp_header("ket-route-reason", route_reason(ctx))
      |> conversation_headers(ctx)
      |> cache_headers(ctx.cache)

    Enum.reduce(up_headers, conn, fn {k, v}, conn ->
      case upstream_header(k) do
        nil -> conn
        name -> put_resp_header(conn, name, v)
      end
    end)
  end

  defp conversation_headers(conn, %{plan: %{conversation: %{id: id}}, message_id: msg}),
    do:
      conn
      |> put_resp_header("ket-conversation-id", id)
      |> put_resp_header("ket-message-id", msg)

  defp conversation_headers(conn, _ctx), do: conn

  defp cache_headers(conn, nil), do: conn

  defp cache_headers(conn, c) do
    conn = put_resp_header(conn, "ket-cache", Atom.to_string(c.status))

    if c.warning,
      do: put_resp_header(conn, "ket-warning", "response cache: " <> c.warning),
      else: conn
  end

  # the plan's reason, `fallback` once another target than the planned first one serves
  defp route_reason(ctx) do
    if fallback?(ctx), do: "fallback", else: ctx.reason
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
    conv = ctx.plan[:conversation]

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
          model: model_name(ctx),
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
          cache_reset_reason: if(fallback?(ctx), do: "fallback", else: ctx.plan[:cache_reset]),
          conversation_id: conv && conv.id,
          message_id: ctx[:message_id],
          parent_message_id: conv && conv.entry.last_message_id,
          conv_state: conv && conv.state,
          conversation_hook_status: ctx.plan[:conversation_hook_status] || "none",
          cache_status: if(ctx.cache, do: ctx.cache.status, else: :none),
          saved_usage: nil,
          guardrail_flags: ctx.guard.flags,
          prompt_version_id: ctx.prompt_version_id,
          origin: :app,
          purpose: nil
        },
        Map.delete(fields, :first_token_at)
      )
    )

    if conv && fields[:status] in [:ok, :client_aborted],
      do: conversation_after(ctx, conv, fields)

    :ok
  end

  # 04 §9.2 update path: counters to the owner, then the .background conversation hooks (§9.3)
  defp conversation_after(ctx, conv, fields) do
    t = ctx.target
    usage = fields[:usage] || %{}
    snap = Snapshot.get(ctx.auth.env_id)
    data = with %{data: d} <- Catalog.entry(t.provider, t.upstream_model, snap.overrides), do: d
    {cost, _missing} = Catalog.cost(data, usage)

    Conversations.record(conv, %{
      usage: usage,
      cost_micros: cost,
      messages: Map.get(conv, :length, 0),
      target: {t.provider.id, t.upstream_model},
      message_id: ctx[:message_id]
    })

    if ctx.plan[:bg_ctx] && fields[:status] == :ok,
      do:
        Conversations.background(conv, ctx.plan.bg_ctx, Map.put(usage, :cost_micros, cost),
          rid: ctx.rid,
          aliases: Map.get(snap, :aliases, %{})
        )
  end

  defp now_us, do: System.monotonic_time(:microsecond)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
