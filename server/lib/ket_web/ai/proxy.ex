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

    * Managed prompts (§15.1): `model: "ket/prompt:<slug>[@label]"` renders the labelled version
      (`Ket.AI.Prompts.render/4`) with the body's `ket_prompt_variables` and extra turns, then routes the version's
      model.
    * Guardrails (§14, `Ket.AI.Guardrails`): pre checks run on the routed request (block, redact, flag, route); post
      checks on the response (non-streamed: block, redact, flag, and the pre-redaction placeholders are put back;
      streamed: after the stream, or before it is sent in `buffered` mode).
    * Response cache (§8.7, `Ket.AI.Cache`): with `ket-cache: on` (or the alias mapping's `response_cache.enabled`
      for requests without tools), the key is computed after routing and a hit replays the stored bytes (streams:
      the SSE chunks at full speed) with `ket-cache: hit`, no upstream call and zero usage (`saved_usage` = the
      original's). `n > 1` (or Gemini `candidateCount > 1`) bypasses it. `ket-cache: off` turns caching off.
    * Semantic cache (§8.8, `Ket.AI.SemanticCache`, aliases with `response_cache.semantic`): after an exact miss the
      last user message is embedded and a stored answer of a similar one is replayed like an exact hit
      (`ket-cache: hit`, `ket-cache-semantic: hit`, `ket-cache-similarity`); else `ket-cache-semantic` is `miss`,
      `timeout` (the search deadline) or `bypass` (with `ket-warning`), and the answer is stored.
    * Non-streamed: the body is buffered (`max_body_bytes`, 32 MB) and sent unchanged unless a post guardrail or
      rehydration changed it; usage comes from `Ket.AI.Usage.extract/2`.
    * Streamed: client headers go out on the upstream's first 2xx, then every upstream chunk is written as is and fed
      to `Ket.AI.SSE.Scan`. A silent upstream gets `: ping` comments every `keepalive_ms` (15 s). A mid-stream
      failure ends the stream with the format's error event (§3.5).
    * Client abort (§3.6): `cancel` closes the upstream connection (usage estimated); `drain` keeps reading to EOF
      or `drain_max_ms` (300 s; `drain_cut`) with exact usage. The action comes from `ket-on-client-abort` (`sk`
      only), else the direct-model row, else `cancel`.
    * Errors before the first byte (§7.7): `401/403` from the provider → `502 provider_auth_failed`; `429` with
      `retry-after` ≤ 2 s is retried on the same target up to `max_attempts` (3); any other upstream error is passed
      through with its status and body; transport failures → `upstream_error` (502) / `upstream_timeout` (504).

  * Other kinds (04 §24.1, #140): `/ai/v1/embeddings` (`:oa_embed`) and `/ai/v1/rerank` (`:rerank`). The resolved
    alias's kind, or the catalog row's for a direct name, must be the endpoint's (`wrong_kind`; a name the catalog
    does not list is unchecked). The first target whose adapter serves the kind is used (`Ket.AI.Adapter.formats/4`;
    none → `unsupported_feature`): passthrough to `openai` / `openrouter` (and `openai`-type rerank servers), Google
    embeddings translated to `batchEmbedContents` and back (upstream errors then come in the OpenAI envelope).
    Rerank honours the catalog's `max_documents`. Usage a provider does not report is estimated and flagged
    (`usage_estimated`): embedding tokens as input bytes / 4, rerank `ceil(documents / 100)` search units. No
    conversation id is forwarded for these kinds.

  Every request ends with the telemetry event `[:ket, :ai, :request]` (measurements `duration_us`, `overhead_us`
  (Ket's own time, §3.2), `ttft_us`; metadata ids, `model_kind`, formats, `translated`, `status`, `abort_action`,
  `usage` (with the §24.1 unit fields), `usage_estimated`, `finish_reason`, `cache_status` (`none | hit | miss |
  bypass`), `saved_usage`, `guardrail_flags`, `prompt_version_id`, `origin`, `purpose`), which the `ai_requests`
  writer (#79) consumes.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  shortcut: these are node settings with the alias mapping's retry values on top; per-env values (04 §3.6) and the
  alias `total_timeout_ms` deadline across attempts plug in with #76/#80.
  """
  import Plug.Conn

  alias Ket.AI.{
    Adapter,
    Attempt,
    Cache,
    Catalog,
    Formats,
    Guardrails,
    Prompts,
    Relay,
    SemanticCache,
    Snapshot,
    Text,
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
  @collect_max 1_048_576
  @cache_entry_max 256 * 1024

  @doc "Proxies one chat request of ingress `format` for the authenticated key `auth`."
  @spec call(Plug.Conn.t(), map(), atom(), keyword(), String.t()) :: Plug.Conn.t()
  def call(conn, auth, format, opts, rid) do
    t0 = now_us()
    cfg = config(conn)

    case read_all(conn, cfg.max_body_bytes, [], 0) do
      {:ok, raw, conn} ->
        case prepare(conn, auth, format, raw, opts) do
          {:ok, ctx} ->
            cfg = alias_config(cfg, ctx.target)
            dispatch(conn, Map.merge(ctx, %{cfg: cfg, rid: rid, t0: t0, auth: auth}))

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

  defp prepare(conn, auth, format, raw, opts) do
    with {:ok, req} <- Formats.parse(format, raw, opts),
         requested = req.model,
         snap = Snapshot.get(auth.env_id),
         {:ok, req, ts, prompt} <- route(snap, req, auth),
         {:ok, req, [first | _] = ts, guard} <- pre_guard(snap, req, ts, auth, requested),
         :ok <- kind_ok(first, req.kind),
         {:ok, t, egress, entry} <- pick(ts, req, snap),
         :ok <- documents_ok(req, t, entry),
         {:ok, adapter} <- adapter(t.provider) do
      body = with_params(attempt_body(req), t)
      {cache, semantic, req} = cache_opts(conn, req, t, auth)
      # an empty model is alias `default` (04 §2.2)
      requested = if requested in [nil, ""], do: first[:alias], else: requested

      {:ok,
       %{
         req: req,
         requested: requested,
         target: t,
         adapter: adapter,
         native: egress != nil,
         translated: egress != nil and egress != format,
         abort: abort_action(conn, auth, t),
         guard: guard,
         cache: cache,
         semantic: semantic,
         snap: snap,
         prompt_version_id: prompt && prompt.id,
         route_reason:
           guard.reason ||
             if(prompt, do: "prompt", else: to_string(t[:route_reason] || :direct)),
         attempt: %Attempt{
           format: egress || format,
           upstream_model: t.upstream_model,
           body: body,
           op: req.op,
           forward_provider_prefs: Map.get(t, :forward_provider_prefs, false),
           stream: req.stream,
           client_headers: conn.req_headers,
           # conversations are chat-only (04 §24.1)
           conversation_id: if(req.kind == :chat, do: AI.header(conn, "ket-conversation-id"))
         }
       }}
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

  # Kind-aware target filtering (04 §24.1): the first target whose adapter serves the kind, with the egress format
  # (the ingress one, or Google embeddings translated). Chat keeps the first target: a chat format it does not serve
  # natively waits for translation (#74), and a custom provider is answered by `adapter/1`.
  defp pick([t | _], %{kind: :chat, format: f}, _snap) do
    native = f in Adapter.formats(t.provider, :chat, t.upstream_model, nil)
    {:ok, t, if(native, do: f), nil}
  end

  defp pick(ts, req, snap) do
    overrides = Map.get(snap, :overrides, %{})

    found =
      Enum.find_value(ts, fn t ->
        entry = Catalog.entry(t.provider, t.upstream_model, overrides)

        case egress(t, req.kind, req.format, entry) do
          nil -> if Adapter.module(t.provider) == :error, do: {t, nil, entry}
          e -> {t, e, entry}
        end
      end)

    case found do
      {t, e, entry} ->
        {:ok, t, e, entry}

      nil ->
        t = hd(ts)

        {:error,
         Error.new(
           :unsupported_feature,
           "#{t[:alias] || "#{t.provider.slug}/#{t.upstream_model}"}: #{t.provider.slug} (#{t.provider.api_type}) does not serve #{req.kind} models"
         )}
    end
  end

  defp egress(t, kind, format, entry) do
    fs = Adapter.formats(t.provider, kind, t.upstream_model, entry && entry.data)

    cond do
      format in fs -> format
      kind == :embedding and :gm_embed in fs -> :gm_embed
      true -> nil
    end
  end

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

  # Gemini bodies are forwarded as bytes unless Ket rewrote them (a prompt, a redaction)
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

  # `ket/prompt:<slug>[@label]` (04 §15.1), else the model as named
  defp route(snap, req, auth) do
    case Prompts.parse_ref(req.model) do
      {:ok, slug, label} ->
        req = decoded(req)

        with {:ok, v} <- prompt_version(snap, slug, label),
             {:ok, [t | _] = ts} <- Snapshot.resolve(snap, v.model, auth.kind),
             {:ok, body} <- json_object(req.body),
             {:ok, body} <- Prompts.render(v, req.format, body, t.provider.api_type) do
          {:ok, rebody(req, body), ts, v}
        end

      :no ->
        with {:ok, ts} <- Snapshot.resolve(snap, req.model, auth.kind),
             do: {:ok, req, ts, nil}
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

  # guardrails, prompts and the cache are chat-only; other kinds (04 §24.1) skip them
  defp pre_guard(_snap, %{kind: kind} = req, ts, _auth, _requested) when kind != :chat,
    do: {:ok, req, ts, %{post: [], back: %{}, flags: [], reason: nil}}

  defp pre_guard(snap, req, ts, auth, requested) do
    models = Enum.uniq([requested, req.model])
    pre = Guardrails.applicable(snap.guardrails, :pre, models, auth.key_id)
    post = Guardrails.applicable(snap.guardrails, :post, models, auth.key_id)
    guard = %{post: post, back: %{}, flags: [], reason: nil}

    if pre == [] do
      {:ok, req, ts, guard}
    else
      req = decoded(req)

      with :ok <- object_body(req.body),
           {:ok, r} <-
             Guardrails.pre(pre, %{
               format: req.format,
               body: req.body,
               est_input_tokens: req.est_input_tokens,
               snap: snap,
               who: %{org_id: auth.org_id, env_id: auth.env_id}
             }) do
        req = if r.changed, do: rebody(req, r.body), else: req
        guard = %{guard | back: r.back, flags: r.flags}

        case r.route do
          nil ->
            {:ok, req, ts, guard}

          model ->
            with {:ok, ts2} <- Snapshot.resolve(snap, model, auth.kind),
                 do: {:ok, req, ts2, %{guard | reason: "guardrail"}}
        end
      end
    end
  end

  # Gemini bodies are decoded on demand and may be any JSON value; checks need an object
  defp object_body(%{}), do: :ok

  defp object_body(_),
    do: {:error, Error.new(:invalid_input, "the request body is not a JSON object")}

  # {exact cache opts | nil, semantic plan | nil, req}: the `ket-cache` header, else the alias's `response_cache`
  # (exact: not for requests with tools, 04 §8.7); the semantic plan only for aliases that opted in (§8.8)
  defp cache_opts(conn, req, t, auth) do
    env_id = auth.env_id
    header = Cache.options(AI.header(conn, "ket-cache"))

    semantic? =
      header != :off and SemanticCache.settings(t) != nil and (header == nil or header.semantic)

    alias_exact? =
      header == nil and match?(%{mapping: %{response_cache: %{"enabled" => true}}}, t)

    req = if semantic? or alias_exact? or header not in [nil, :off], do: decoded(req), else: req

    exact =
      exact_opts(if(alias_exact?, do: alias_cache(t, req.body), else: header), req, t, env_id)

    {exact, if(semantic?, do: semantic_plan(conn, req, t, auth, header)), req}
  end

  defp alias_cache(%{mapping: %{response_cache: rc}}, body) do
    if is_map(body) and not tools?(body),
      do: %{read: true, write: true, ttl_ms: (rc["ttl_s"] || 3600) * 1000, semantic: true}
  end

  defp tools?(body), do: Enum.any?(["tools", "functions"], &(body[&1] not in [nil, []]))

  defp exact_opts(o, _req, _t, _env_id) when o in [nil, :off], do: nil
  defp exact_opts(_o, %{op: op}, _t, _env_id) when op != :chat, do: nil
  defp exact_opts(_o, %{body: body}, _t, _env_id) when not is_map(body), do: nil

  defp exact_opts(o, req, t, env_id) do
    if multi?(req.body) do
      Map.merge(o, %{read: false, write: false, status: :bypass, warning: "n > 1 is not cached"})
    else
      key =
        Cache.key(
          env_id,
          t.provider.id,
          t.upstream_model,
          req.format,
          req.op,
          req.stream,
          req.body
        )

      Map.merge(o, %{key: key, status: if(o.read, do: :miss, else: :bypass), warning: nil})
    end
  end

  defp semantic_plan(conn, req, t, auth, header) do
    case SemanticCache.plan(req, t, auth.env_id, end_user(conn, auth, req.body)) do
      nil ->
        nil

      {:bypass, why} ->
        %{status: :bypass, warning: why}

      # a `ket-cache` header applies to the semantic cache too: `refresh` reads nothing, an explicit `ttl=` wins
      plan when is_map(header) ->
        ttl? = String.contains?(String.downcase(AI.header(conn, "ket-cache")), "ttl=")

        Map.merge(plan, %{
          status: :miss,
          warning: nil,
          read: header.read,
          ttl_ms: if(ttl?, do: header.ttl_ms, else: plan.ttl_ms)
        })

      plan ->
        Map.merge(plan, %{status: :miss, warning: nil})
    end
  end

  # the end user a semantic cache entry is scoped to (§8.8). An end-user key (`vk`) is untrusted and could claim any
  # id, so its scope is the key itself; a server key (`sk`) names its user: `ket-user-id`, else the body's fields
  defp end_user(_conn, %{kind: :vk, key_id: key_id}, _body), do: "vk:#{key_id}"

  defp end_user(conn, _auth, body) do
    b = if is_map(body), do: body, else: %{}
    meta = if is_map(b["metadata"]), do: b["metadata"], else: %{}

    [AI.header(conn, "ket-user-id"), b["user"], b["safety_identifier"], meta["user_id"]]
    |> Enum.find(&(is_binary(&1) and &1 != ""))
  end

  defp multi?(body) do
    n = body["n"] || get_in(body, ["generationConfig", "candidateCount"])
    is_integer(n) and n > 1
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

  defp dispatch(conn, %{native: true} = ctx), do: cached(conn, ctx)

  # shortcut: translation between formats arrives with #74; until then only passthrough
  defp dispatch(conn, ctx) do
    e =
      Error.new(
        :unsupported_feature,
        "#{ctx.target.provider.slug} (#{ctx.target.provider.api_type}) does not serve #{ctx.req.format} natively"
      )

    fail(conn, ctx, e, 1)
  end

  defp cached(conn, %{cache: %{read: true, key: key}} = ctx) do
    case Cache.get(key, ctx.auth.env_id, ctx.requested) do
      nil ->
        Cache.count(ctx.auth.env_id, :miss)
        semantic(conn, ctx)

      value ->
        Cache.count(ctx.auth.env_id, :hit)
        hit(conn, put_in(ctx.cache.status, :hit), value)
    end
  end

  defp cached(conn, %{cache: %{status: :bypass}} = ctx) do
    Cache.count(ctx.auth.env_id, :bypass)
    semantic(conn, ctx)
  end

  defp cached(conn, ctx), do: semantic(conn, ctx)

  # after an exact miss: the semantic cache (04 §8.8); the vector is kept so the answer can be stored
  defp semantic(conn, %{semantic: %{partition: _} = plan} = ctx) do
    env_id = ctx.auth.env_id

    case SemanticCache.lookup(plan, ctx.snap, %{org_id: ctx.auth.org_id, env_id: env_id}) do
      {:hit, value, sim, _vector} ->
        Cache.count(env_id, :semantic_hit)
        hit(conn, %{ctx | semantic: Map.merge(plan, %{status: :hit, similarity: sim})}, value)

      {:error, _} ->
        attempt(conn, %{ctx | semantic: %{plan | status: :error}}, 1)

      {status, vector} ->
        Cache.count(env_id, :semantic_miss)
        attempt(conn, %{ctx | semantic: Map.merge(plan, %{status: status, vector: vector})}, 1)
    end
  end

  defp semantic(conn, ctx), do: attempt(conn, ctx, 1)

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
        {ctype, body} = error_body(ctx, r, body)

        conn =
          conn
          |> ket_headers(ctx, r.headers, n)
          |> put_resp_header("content-type", ctype)
          |> send_resp(r.status, body)

        emit(ctx, n, %{status: :upstream_error, error: code, http_status: r.status}, now_us(), 0)
        conn
    end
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
        {body, exact} = translate(ctx, body)
        {u, finish} = Usage.extract(ctx.req.format, body)
        {usage, est} = settle(ctx, Usage.normalize(ctx.req.format, u))
        ctype = content_type(r.headers, "application/json")

        store(ctx, fn ->
          %{status: r.status, content_type: ctype, body: body, usage: usage}
        end)

        fields = %{
          http_status: r.status,
          usage: usage,
          usage_estimated: est or not exact,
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

  # a translated answer in the client's shape (Google embeddings, 04 §24.2); `exact` is false when its usage is Ket's
  defp translate(%{translated: true} = ctx, body),
    do:
      Adapter.translate_response(ctx.attempt.format, body, %{
        model: ctx.target.upstream_model,
        est_input_tokens: ctx.req.est_input_tokens
      })

  defp translate(_ctx, body), do: {body, true}

  # no usage, or a rerank answer without search units or tokens: Ket's estimate (04 §24.1), flagged
  # (rerank is billed in search units, so no token estimate there)
  defp settle(%{req: %{kind: :rerank}} = ctx, nil),
    do: {Map.merge(Usage.normalize(:rerank, %{}), ctx.req.est_units), true}

  defp settle(%{req: %{kind: :rerank}} = ctx, %{search_units: 0, input: 0} = u),
    do: {Map.merge(u, ctx.req.est_units), true}

  defp settle(ctx, nil), do: {estimated(nil, ctx, 0), true}

  defp settle(_ctx, u), do: {u, false}
  # post guardrails and rehydration, then the response (shared by upstream bodies and cache hits)
  defp respond(conn, ctx, up_headers, n, status, ctype, body, fields, overhead) do
    case Guardrails.post(ctx.guard.post, ctx.req.format, body, ctx.guard.back, guard_ctx(ctx)) do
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

  # model checks in guardrails call through the request's snapshot (#167)
  defp guard_ctx(ctx),
    do: %{snap: ctx.snap, who: %{org_id: ctx.auth.org_id, env_id: ctx.auth.env_id}}

  defp store(ctx, value) do
    v =
      case ctx.cache do
        %{write: true, key: key, ttl_ms: ttl} ->
          v = value.()
          Cache.put(key, ctx.auth.env_id, ctx.requested, v, ttl)
          v

        _ ->
          nil
      end

    case ctx.semantic do
      %{vector: [_ | _] = vector} = plan ->
        SemanticCache.store(plan, vector, ctx.auth.env_id, ctx.requested, v || value.())

      _ ->
        :ok
    end
  end

  defp writes_cache?(ctx),
    do: match?(%{write: true}, ctx.cache) or match?(%{vector: [_ | _]}, ctx.semantic)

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
    write_cache = n > 0 and writes_cache?(ctx)
    collect = hold or post != [] or write_cache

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
        # too long to check: every post guardrail counts as hit (a check that could not run is a hit)
        {[_ | _] = post, :overflow} ->
          Enum.map(post, & &1.id)

        {[_ | _] = post, buf} when is_list(buf) ->
          {:ok, flags} =
            Guardrails.post_text(
              post,
              Text.sse_output(ctx.req.format, Enum.reverse(buf)),
              guard_ctx(ctx)
            )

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

      case Guardrails.post_text(
             ctx.guard.post,
             Text.sse_output(ctx.req.format, bytes),
             guard_ctx(ctx)
           ) do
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
    u = usage || Map.merge(Usage.normalize(ctx.req.format, %{}), ctx.req.est_units)
    input = if u.input + u.cache_read > 0, do: u.input, else: ctx.req.est_input_tokens
    %{u | input: input, output: max(u.output, div(out_bytes, 4))}
  end

  # --- headers and telemetry --------------------------------------------------------------------------------------

  defp ket_headers(conn, ctx, up_headers, n) do
    conn =
      conn
      |> put_resp_header("ket-model", ctx.requested || "")
      |> put_resp_header("ket-provider", ctx.target.provider.id)
      |> put_resp_header("ket-upstream-model", ctx.target.upstream_model)
      |> put_resp_header("ket-attempts", Integer.to_string(n))
      |> put_resp_header("ket-route-reason", ctx.route_reason)
      |> cache_headers(ctx.cache)
      |> semantic_headers(Map.get(ctx, :semantic))

    Enum.reduce(up_headers, conn, fn {k, v}, conn ->
      case upstream_header(k) do
        nil -> conn
        name -> put_resp_header(conn, name, v)
      end
    end)
  end

  defp semantic_headers(conn, nil), do: conn

  defp semantic_headers(conn, %{status: :hit} = s) do
    conn
    |> put_resp_header("ket-cache", "hit")
    |> put_resp_header("ket-cache-semantic", "hit")
    |> put_resp_header(
      "ket-cache-similarity",
      :erlang.float_to_binary(s.similarity * 1.0, decimals: 4)
    )
  end

  defp semantic_headers(conn, s) do
    conn = put_resp_header(conn, "ket-cache-semantic", Atom.to_string(s.status))

    if s[:warning],
      do: put_resp_header(conn, "ket-warning", "semantic cache: " <> s.warning),
      else: conn
  end

  defp cache_headers(conn, nil), do: conn

  defp cache_headers(conn, c) do
    conn = put_resp_header(conn, "ket-cache", Atom.to_string(c.status))

    if c.warning,
      do: put_resp_header(conn, "ket-warning", "response cache: " <> c.warning),
      else: conn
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
          model: ctx.requested,
          alias_id: ctx.target[:alias_id],
          provider_id: p.id,
          api_type: p.api_type,
          upstream_model: ctx.target.upstream_model,
          model_kind: ctx.req.kind,
          ingress_format: ctx.req.format,
          egress_format: ctx.attempt.format,
          translated: ctx.translated,
          stream: ctx.req.stream,
          attempts: n,
          abort_action: nil,
          usage: nil,
          usage_estimated: false,
          finish_reason: nil,
          error: nil,
          cache_status: cache_status(ctx),
          semantic_cache: (ctx[:semantic] || %{})[:status],
          cache_similarity: (ctx[:semantic] || %{})[:similarity],
          saved_usage: nil,
          guardrail_flags: ctx.guard.flags,
          prompt_version_id: ctx.prompt_version_id,
          origin: :app,
          purpose: nil
        },
        Map.delete(fields, :first_token_at)
      )
    )
  end

  # a semantic hit is a hit; a semantic lookup without an exact cache reports its own result
  defp cache_status(%{semantic: %{status: :hit}}), do: :hit
  defp cache_status(%{cache: %{status: s}}), do: s
  defp cache_status(%{semantic: %{status: s}}) when s in [:miss, :timeout, :error], do: :miss
  defp cache_status(%{semantic: %{status: :bypass}}), do: :bypass
  defp cache_status(_ctx), do: :none

  defp now_us, do: System.monotonic_time(:microsecond)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
