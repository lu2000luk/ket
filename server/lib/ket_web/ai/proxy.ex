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

  * Other kinds (04 §24.1, #140): `/ai/v1/embeddings` (`:oa_embed`) and `/ai/v1/rerank` (`:rerank`). The resolved
    alias's kind, or the catalog row's for a direct name, must be the endpoint's (`wrong_kind`; a name the catalog
    does not list is unchecked). Targets whose adapter does not serve the kind are skipped
    (`Ket.AI.Adapter.formats/4`; none → `unsupported_feature`): passthrough to `openai` / `openrouter` (and
    `openai`-type rerank servers), Google embeddings translated to `batchEmbedContents` and back (upstream errors
    then come in the OpenAI envelope). Rerank honours the catalog's `max_documents`. Usage a provider does not
    report is estimated and flagged (`usage_estimated`): embedding tokens as input bytes / 4, rerank
    `ceil(documents / 100)` search units. No conversation id is forwarded for these kinds.
  * Decisions (04 §24.7, #144): `/ai/v1/decisions` (`:or_decision`) passes through to OpenRouter's
    `/api/alpha/decisions` for a decision-kind model; a decision alias's chat target (catalog kind `chat`) gets the
    questions as structured output in its native format and the answer back in the decisions shape
    (`Ket.AI.Decisions`).

  Every request ends with the telemetry event `[:ket, :ai, :request]` (measurements `duration_us`, `overhead_us`
  (Ket's own time, §3.2), `ttft_us`; metadata ids, `model_kind`, formats, `translated`, `status`, `abort_action`,
  `usage` (with the §24.1 unit fields), `usage_estimated`, `finish_reason`, `route_reason`, `route_trace`,
  `hook_status`, `tags`, `log_mode`, `attempt_log`, `cache_reset_reason`), which the `ai_requests` writer (#79)
  consumes.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  shortcut: these are node settings with the alias mapping's retry values on top; per-env values (04 §3.6) plug in
  with #80.
  """
  import Plug.Conn

  alias Ket.AI.{Adapter, Attempt, Catalog, Decisions, Formats, Relay, Router, Snapshot, Usage}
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

  @doc "Proxies one request of ingress `format` (any kind) for the authenticated key `auth`."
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
         :ok <- kind_ok(t, req.kind) do
      {:ok,
       %{
         req: req,
         plan: plan,
         queue: plan.targets,
         target: t,
         first: t,
         adapter: nil,
         native: false,
         egress: format,
         translated: false,
         skipped: [],
         attempt_log: [],
         abort: abort_action(conn, auth, t, plan.abort),
         # conversations are chat-only (04 §24.1)
         conversation_id: if(req.kind == :chat, do: AI.header(conn, "ket-conversation-id")),
         client_headers: conn.req_headers,
         overrides: Map.get(snap, :overrides, %{})
       }}
    end
  end

  # the attempt of target `t`: the client body with alias defaults (client wins), rule/hook params and the target's
  # overrides (target wins); Ket-only fields removed for non-OpenRouter providers
  defp attempt_for(ctx, t) do
    with {:ok, body} <- egress_body(ctx, t) do
      {:ok,
       %Attempt{
         format: ctx.egress,
         upstream_model: t.upstream_model,
         body: body_for(body, t, ctx.plan.params),
         op: ctx.req.op,
         forward_provider_prefs: Map.get(t, :forward_provider_prefs, false),
         stream: ctx.req.stream,
         client_headers: ctx.client_headers,
         conversation_id: ctx.conversation_id
       }}
    end
  end

  defp total_timeout(%{mapping: %{total_timeout_ms: ms}}) when is_integer(ms) and ms > 0, do: ms
  defp total_timeout(_), do: 600_000

  # a decision request translated for a chat target: the questions as structured output (04 §24.7)
  defp egress_body(%{req: %{kind: :decision}, translated: true} = ctx, t),
    do: Decisions.chat_body(ctx.egress, ctx.req.body, reasoning?(ctx, t))

  defp egress_body(ctx, _t), do: {:ok, ctx.req.body}

  defp reasoning?(ctx, t) do
    case Catalog.entry(t.provider, t.upstream_model, ctx.overrides) do
      %{data: d} -> "reasoning" in (d["capabilities"] || [])
      _ -> false
    end
  end

  # the resolved alias or catalog row must have the endpoint's kind; a model missing from the catalog is unchecked
  defp kind_ok(t, kind) do
    case Map.get(t, :kind, :chat) do
      k when k == kind or k == nil ->
        :ok

      k ->
        {:error,
         Error.new(
           :invalid_input,
           "#{t[:alias] || "#{t.provider.slug}/#{t.upstream_model}"} is a #{k} model; this endpoint serves #{kind}",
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
        {:ok, adapter, egress} ->
          attempt(
            conn,
            %{
              ctx
              | target: t,
                adapter: adapter,
                native: true,
                egress: egress,
                translated: egress != ctx.req.format
            },
            n + 1
          )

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
          entry = Catalog.entry(p, t.upstream_model, ctx.overrides)

          with e when e != nil <- egress(t, ctx.req, entry),
               :ok <- documents_ok(ctx.req, t, entry) do
            {:ok, m, e}
          else
            nil -> {:skip, {:format, p}}
            {:error, err} -> {:skip, {:error, err}}
          end

        :error ->
          {:skip, {:custom, p}}
      end
    else
      {:skip, :breaker_open}
    end
  end

  # Kind-aware target filtering (04 §24.1): the egress format of target `t`, nil when it cannot serve the request.
  # The ingress format natively; Google embeddings translated; a decision request to a chat model (catalog kind
  # `chat`, a decision alias's chat target) as structured output in the model's first native chat format; a model
  # the catalog does not know is asked natively when its provider serves decisions, else as a chat model.
  defp egress(t, %{kind: :decision} = req, entry) do
    chat = fn -> Enum.find(Decisions.chat_formats(), &(&1 in kind_formats(t, :chat, entry))) end

    case entry && Catalog.kind(entry.data) do
      :chat -> chat.()
      nil -> native(t, req, entry) || chat.()
      _ -> native(t, req, entry)
    end
  end

  defp egress(t, %{kind: :embedding} = req, entry) do
    case native(t, req, entry) do
      nil -> if :gm_embed in kind_formats(t, :embedding, entry), do: :gm_embed
      f -> f
    end
  end

  defp egress(t, req, entry), do: native(t, req, entry)

  defp native(t, req, entry),
    do: if(req.format in kind_formats(t, req.kind, entry), do: req.format)

  defp kind_formats(t, kind, entry),
    do: Adapter.formats(t.provider, kind, t.upstream_model, entry && entry.data)

  # rerank: the catalog's `max_documents` (04 §24.2)
  defp documents_ok(%{kind: :rerank, items: n}, t, %{data: %{"max_documents" => max}})
       when is_integer(max) and n > max,
       do:
         {:error,
          Error.new(
            :invalid_input,
            "#{t.provider.slug}/#{t.upstream_model} takes at most #{max} documents (got #{n})"
          )}

  defp documents_ok(_req, _t, _entry), do: :ok

  # nothing left: the last failure, or why no target could be tried
  defp exhausted(conn, ctx, n, {:upstream, r, body}), do: pass_upstream(conn, ctx, r, body, n)
  defp exhausted(conn, ctx, n, {:error, %Error{} = e}), do: fail(conn, ctx, e, max(n, 1))

  defp exhausted(conn, ctx, n, nil) do
    e =
      case Enum.find(ctx.skipped, &match?({:error, _}, &1)) || List.first(ctx.skipped) do
        {:error, %Error{} = e} ->
          e

        {:format, p} when ctx.req.kind != :chat ->
          t = ctx.first

          Error.new(
            :unsupported_feature,
            "#{t[:alias] || "#{p.slug}/#{t.upstream_model}"}: #{p.slug} (#{p.api_type}) does not serve #{ctx.req.kind} models"
          )

        # shortcut: translation between chat formats arrives with #74; until then only passthrough
        {:format, p} ->
          Error.new(
            :unsupported_feature,
            "#{p.slug} (#{p.api_type}) does not serve #{ctx.req.format} natively"
          )

        {:custom, p} ->
          Error.new(
            :no_healthy_target,
            "custom provider #{p.slug} needs its conversion script (#139)"
          )

        :breaker_open ->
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

    with {:ok, a} <- attempt_for(ctx, t),
         {:ok, upstream} <- ctx.adapter.build(p, %{a | n: n}, ctx.req.raw) do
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
    else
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

    {ctype, body} = error_body(ctx, r, body)

    conn =
      conn
      |> ket_headers(ctx, r, n)
      |> put_resp_header("content-type", ctype)
      |> send_resp(r.status, body)

    emit(
      ctx,
      n,
      %{status: :upstream_error, error: code, http_status: r.status, usage: ctx[:spent]},
      now_us(),
      0
    )

    conn
  end

  # a translated request gets the upstream error in the client's envelope, with the upstream status and message
  defp error_body(%{translated: true} = ctx, r, body) do
    msg =
      case Usage.decode(body) do
        %{"error" => %{"message" => m}} when is_binary(m) -> String.slice(m, 0, 2000)
        _ -> "the provider answered #{r.status}"
      end

    e = %{Error.new(:upstream_error, msg) | status: r.status}
    {"application/json", Formats.error(ctx.req.format, e, ctx.rid)}
  end

  defp error_body(_ctx, r, body), do: {content_type(r.headers, "application/json"), body}

  defp fail(conn, ctx, %Error{} = e, n) do
    conn = AI.error(conn, ctx.req.format, e, ctx.rid)

    emit(
      ctx,
      n,
      %{status: :error, error: e.code, http_status: e.status, usage: ctx[:spent]},
      now_us(),
      0
    )

    conn
  end

  # --- non-streamed -----------------------------------------------------------------------------------------------

  defp whole(conn, ctx, r, n, t_sent) do
    case Relay.read_body(r, ctx.cfg.max_body_bytes, ctx.cfg.ttfb_timeout_ms) do
      {:ok, body} ->
        case translate(ctx, body) do
          {:error, %Error{} = e} ->
            fail(conn, ctx, e, n)

          # a 2xx decision answer outside the schema: its tokens count, the next target is tried
          {:error, %Error{} = e, u} ->
            Health.record(Health.key(ctx.auth.env_id, ctx.target), :error)
            ctx = Map.put(ctx, :spent, add_usage(ctx[:spent], u))
            next(conn, log_attempt(ctx, %{error: e.code}), n, {:error, e})

          {body, exact, u} ->
            answer(conn, ctx, r, n, t_sent, body, exact, u)

          {body, exact} ->
            answer(conn, ctx, r, n, t_sent, body, exact)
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

  # `given`: usage the translation already normalized (a decision from a chat model), else read from `body`
  defp answer(conn, ctx, r, n, t_sent, body, exact, given \\ :extract) do
    t_done = now_us()
    {u, finish} = Usage.extract(ctx.req.format, body)
    u = if given == :extract, do: Usage.normalize(ctx.req.format, u), else: given

    conn =
      conn
      |> ket_headers(ctx, r, n)
      |> server_timing(t_sent - ctx.t0 + (now_us() - t_done))
      |> put_resp_header("content-type", content_type(r.headers, "application/json"))
      |> send_resp(r.status, body)

    {usage, est} = settle(ctx, u)
    if not est, do: Health.usage(Health.key(ctx.auth.env_id, ctx.target), usage)
    usage = add_usage(ctx[:spent], usage)

    emit(
      ctx,
      n,
      %{
        status: :ok,
        http_status: r.status,
        usage: usage,
        usage_estimated: est or not exact,
        finish_reason: finish
      },
      now_us(),
      t_sent - ctx.t0 + (now_us() - t_done)
    )

    conn
  end

  # a translated answer in the client's shape (Google embeddings 04 §24.2, decisions from a chat model §24.7);
  # `exact` is false when its usage is Ket's
  defp translate(%{translated: true, req: %{kind: :decision}} = ctx, body) do
    case Decisions.from_chat(ctx.egress, body, ctx.req.body) do
      {:error, _e, _u} = miss -> miss
      {out, nil} -> {out, false}
      {out, u} -> {out, true, u}
    end
  end

  defp translate(%{translated: true} = ctx, body),
    do:
      Adapter.translate_response(ctx.egress, body, %{
        model: ctx.target.upstream_model,
        est_input_tokens: ctx.req.est_input_tokens
      })

  defp translate(_ctx, body), do: {body, true}

  # tokens of earlier attempts that answered 2xx but unusably (04 §24.7) add to the request's usage
  defp add_usage(nil, u), do: u
  defp add_usage(spent, nil), do: spent

  defp add_usage(spent, u),
    do:
      Map.merge(spent, u, fn
        _k, a, b when is_integer(a) and is_integer(b) -> a + b
        _k, a, b -> b || a
      end)

  # no usage, or a rerank answer without search units or tokens: Ket's estimate (04 §24.1), flagged
  # (rerank is billed in search units, so no token estimate there)
  defp settle(%{req: %{kind: :rerank}} = ctx, nil),
    do: {Map.merge(Usage.normalize(:rerank, %{}), ctx.req.est_units), true}

  defp settle(%{req: %{kind: :rerank}} = ctx, %{search_units: 0, input: 0} = u),
    do: {Map.merge(u, ctx.req.est_units), true}

  defp settle(ctx, nil), do: {estimated(nil, ctx, 0), true}

  defp settle(_ctx, u), do: {u, false}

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
    acc = %{conn: conn, scan: Scan.new(ctx.req.format), gone_at: nil, action: nil}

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

  defp relay({:data, bin}, acc, ctx),
    do: write(%{acc | scan: Scan.feed(acc.scan, bin, now_us())}, bin, ctx)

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
    u = usage || Map.merge(Usage.normalize(ctx.req.format, %{}), ctx.req.est_units)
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
          model_kind: ctx.req.kind,
          ingress_format: ctx.req.format,
          egress_format: ctx.egress,
          translated: ctx.translated,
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
        Map.delete(fields, :first_token_at)
      )
    )
  end

  defp now_us, do: System.monotonic_time(:microsecond)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
