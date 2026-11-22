defmodule KetWeb.AI.Proxy do
  @moduledoc """
  The request lifecycle of 04 §3.2 / §3.3 for passthrough (the ingress format is one the target serves natively):
  read the body (capped), parse (`Ket.AI.Formats`), resolve the model in the env snapshot (`Ket.AI.Snapshot`, one ETS
  read: an alias's first target, or a direct name), build the upstream request (`Ket.AI.Adapter`), relay it
  (`Ket.AI.Relay`) and answer with Ket's headers.

    * Aliases (04 §6.2): the resolved kind must be `chat` on these endpoints (`invalid_input`, `details.reason =
      "wrong_kind"`); the alias's `default_params` fill fields the client body lacks and the target's
      `params_override` replaces fields, by name in the ingress format (translation then maps them; shortcut: Gemini
      bodies are not decoded, so they take no alias params); the mapping's `retry.max_attempts` and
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

  Plugins (04 §25.2, #163, `Ket.AI.Plugins`): a chat body's `plugins` field is removed before anything else.
  `web` uses the target's own search (a tool added to the final upstream body, or the plugin forwarded to
  OpenRouter) or runs an external search whose results join the system prompt; `file-parser` turns documents into
  text for targets without file input; both edit the request through the IR, which is then encoded for the egress
  format even on passthrough. Whole answers get `url_citation` annotations in the client's shape and healing
  (`ket-healed: 1` when repaired; an unrepairable answer is re-asked on the same target up to `retry` times, the
  usage of every round summed); streams end with `ket.citations` / `ket.healing` SSE events. Telemetry adds
  `plugins`, `web_engine`, `search_requests`, `search_cost_micros`, `files_parsed`, `plugin_usage` and `healed`.
  A lenient request to a target without file input (`Ket.AI.Translate.accepts?/3`, 04 §25.5) gets the
  file-parser on `pdf-text` when it did not ask for it.

  Every request ends with the telemetry event `[:ket, :ai, :request]` (measurements `duration_us`, `overhead_us`
  (Ket's own time, §3.2), `ttft_us`; metadata ids, `model_kind`, formats, `translated`, `status`, `abort_action`,
  `usage` (with the §24.1 unit fields), `usage_estimated`, `finish_reason`), which the `ai_requests` writer (#79) consumes.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  shortcut: these are node settings with the alias mapping's retry values on top; per-env values (04 §3.6) and the
  alias `total_timeout_ms` deadline across attempts plug in with #76/#80.
  """
  import Plug.Conn

  alias Ket.AI.{
    Adapter,
    Attempt,
    Catalog,
    Formats,
    IR,
    Plugins,
    Relay,
    Snapshot,
    Translate,
    Usage
  }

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
         # `plugins` (04 §25.2) is Ket's: read from chat bodies and never sent upstream as such
         {:ok, plugins, body} <-
           if(req.kind == :chat, do: Plugins.parse(req.body), else: {:ok, nil, req.body}),
         req = %{req | body: body},
         snap = Snapshot.get(auth.env_id),
         {:ok, [first | _] = ts} <- Snapshot.resolve(snap, req.model, auth.kind),
         :ok <- kind_ok(first, req.kind),
         {:ok, t, egress, entry} <- pick(ts, req, snap),
         :ok <- documents_ok(req, t, entry),
         {:ok, adapter} <- adapter(t.provider) do
      chat = req.kind == :chat
      # alias params go in by name in the ingress format, so translation maps them too (#74)
      req = %{req | body: with_params(req.body, t)}
      mode = Translate.mode(AI.header(conn, "ket-translation"), req.model)

      {:ok,
       %{
         req: req,
         target: t,
         adapter: adapter,
         native: if(chat, do: egress == format, else: egress != nil),
         egress: egress,
         # chat sets this when it translates (dispatch); Google embeddings are translated by the adapter
         translated: not chat and egress != nil and egress != format,
         notes: nil,
         mode: mode,
         snap: snap,
         plugins:
           file_fallback(
             plugins,
             chat and mode == :lenient and egress != nil,
             t,
             egress,
             snap,
             req
           ),
         run: nil,
         prior: nil,
         abort: abort_action(conn, auth, t),
         attempt: %Attempt{
           format: if(chat, do: format, else: egress || format),
           upstream_model: t.upstream_model,
           body: req.body,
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

  # lenient requests to a target without file input get their base64 documents parsed to text (04 §25.5)
  defp file_fallback(plugins, false, _t, _egress, _snap, _req), do: plugins

  # decoded only for targets without file input, and the plugin is added only when there is a document to parse
  defp file_fallback(plugins, true, t, egress, snap, req) do
    if Translate.accepts?(:file, egress, target_of(t, snap)) or not Translate.documents?(req),
      do: plugins,
      else: Plugins.with_file_parser(plugins)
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
  # (the ingress one, or Google embeddings translated). Chat keeps the first target with the ingress format when it
  # serves it, else its preferred chat format to translate to (#74); a custom provider is answered by `adapter/1`.
  defp pick([t | _], %{kind: :chat, format: f}, _snap),
    do:
      {:ok, t,
       Translate.pick_format(f, Adapter.formats(t.provider, :chat, t.upstream_model, nil)), nil}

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

  # 04 §5: ingress -> IR -> the target's preferred format
  defp dispatch(conn, %{egress: nil} = ctx) do
    e =
      Error.new(
        :unsupported_feature,
        "#{ctx.target.provider.slug} (#{ctx.target.provider.api_type}) serves no chat format Ket translates to"
      )

    fail(conn, ctx, e, 1)
  end

  # plugins (04 §25.2): engines picked, external search and file parsing done once, before the first attempt
  defp dispatch(conn, %{plugins: %{} = pl, run: nil} = ctx) do
    case Plugins.prepare(pl, ctx.req, plugin_info(ctx)) do
      {:ok, run} -> dispatch(conn, %{ctx | run: run})
      {:error, e} -> fail(conn, ctx, e, 1)
    end
  end

  # a plugin edited the request: encode the edited IR for the egress format (the ingress one on passthrough)
  defp dispatch(conn, %{run: %{ir: %IR.Request{} = ir}} = ctx) do
    target = translate_target(ctx)
    ir = %{ir | model: ctx.target.upstream_model, stream: ctx.req.stream}

    with {:ok, ir, notes} <- Translate.adjust(ir, ctx.req.format, ctx.egress, target, ctx.mode),
         {:ok, %{body: body}} <- Translate.encode(ir, ctx.egress, target, notes) do
      ctx =
        if ctx.egress == ctx.req.format,
          do: %{ctx | notes: notes, attempt: %{ctx.attempt | body: body}},
          else: translated(ctx, ctx.egress, body, notes)

      attempt(conn, plugged(ctx), 1)
    else
      {:error, e} -> fail(conn, ctx, e, 1)
    end
  end

  defp dispatch(conn, %{native: true} = ctx), do: attempt(conn, plugged(ctx), 1)

  defp dispatch(conn, ctx) do
    case Translate.request(ctx.req, ctx.egress, translate_target(ctx), ctx.mode) do
      {:ok, %{body: body, notes: notes}} ->
        attempt(conn, plugged(translated(ctx, ctx.egress, body, notes)), 1)

      {:error, e} ->
        fail(conn, ctx, e, 1)
    end
  end

  defp plugin_info(ctx) do
    t = ctx.target
    entry = Catalog.entry(t.provider, t.upstream_model, Map.get(ctx.snap, :overrides, %{}))

    %{
      api_type: t.provider.api_type,
      egress: ctx.egress,
      ingress: ctx.req.format,
      upstream_model: t.upstream_model,
      capabilities: (entry && entry.data["capabilities"]) || [],
      search: Map.get(ctx.snap, :search, []),
      snap: ctx.snap,
      key_kind: ctx.auth.kind
    }
  end

  # what native plugins add to the final upstream body (search tools, plugins forwarded to OpenRouter)
  defp plugged(%{run: nil} = ctx), do: ctx

  defp plugged(ctx) do
    info = %{api_type: ctx.target.provider.api_type, egress: ctx.attempt.format}

    %{
      ctx
      | attempt: %{ctx.attempt | body: Plugins.upstream_body(ctx.attempt.body, ctx.run, info)}
    }
  end

  defp translate_target(ctx), do: target_of(ctx.target, ctx.snap)

  defp target_of(t, snap) do
    p = t.provider
    entry = Catalog.entry(p, t.upstream_model, Map.get(snap, :overrides, %{}))

    %{
      api_type: p.api_type,
      upstream_model: t.upstream_model,
      slug: p.slug,
      capabilities: entry && entry.data["capabilities"]
    }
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
        {ctype, body} = error_body(ctx, r, body)

        conn =
          conn
          |> ket_headers(ctx, r, n)
          |> put_resp_header("content-type", ctype)
          |> send_resp(r.status, body)

        emit(ctx, n, %{status: :upstream_error, error: code, http_status: r.status}, now_us(), 0)
        conn
    end
  end

  # a translated request gets the upstream error in the client's envelope, with the upstream status and message
  defp error_body(%{translated: true, req: %{kind: :chat}} = ctx, r, body),
    do: {"application/json", Translate.error(ctx.egress, ctx.req.format, r.status, body, ctx.rid)}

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
    emit(ctx, n, %{status: :error, error: e.code, http_status: e.status}, now_us(), 0)
    conn
  end

  # --- non-streamed -----------------------------------------------------------------------------------------------

  defp whole(conn, ctx, r, n, t_sent) do
    case Relay.read_body(r, ctx.cfg.max_body_bytes, ctx.cfg.ttfb_timeout_ms) do
      {:ok, body} ->
        t_done = now_us()

        with {:ok, ctype, out, {usage, finish}, exact} <- client_body(ctx, r, body),
             {:ok, ctype, out, healed} <- respond(ctx, body, ctype, out) do
          conn =
            conn
            |> ket_headers(ctx, r, n)
            |> server_timing(t_sent - ctx.t0 + (now_us() - t_done))
            |> put_resp_header("content-type", ctype)
            |> then(&if(healed, do: put_resp_header(&1, "ket-healed", "1"), else: &1))
            |> send_resp(r.status, out)

          {usage, est} = settle(ctx, usage)

          emit(
            ctx,
            n,
            %{
              status: :ok,
              http_status: r.status,
              usage: add_usage(ctx.prior, usage),
              usage_estimated: est or not exact,
              finish_reason: finish,
              healed: healed
            },
            now_us(),
            t_sent - ctx.t0 + (now_us() - t_done)
          )

          conn
        else
          {:reask, ir, usage} ->
            # response-healing (04 §25.2): the same target again, with the failed answer and the validator's error
            {usage, _} = settle(ctx, usage)
            h = ctx.run.healing
            run = %{ctx.run | ir: ir, healing: %{h | retry: h.retry - 1}}
            dispatch(conn, %{ctx | run: run, prior: add_usage(ctx.prior, usage)})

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

  # `{:ok, content_type, client_body, {usage, finish}, exact_usage?}`: chat usage is read from the upstream bytes in the
  # egress format; a translated non-chat answer (Google embeddings, 04 §24.2) is converted first, its usage then Ket's
  defp client_body(%{translated: false} = ctx, r, body),
    do: {:ok, content_type(r.headers, "application/json"), body, usage_of(ctx, body), true}

  defp client_body(%{req: %{op: :count_tokens}} = ctx, _r, body) do
    with {:ok, out} <- Translate.count_response(ctx.egress, ctx.req.format, body),
         do: {:ok, "application/json", out, usage_of(ctx, body), true}
  end

  defp client_body(%{req: %{kind: :chat}} = ctx, _r, body) do
    with {:ok, out} <- Translate.response(ctx.egress, ctx.req.format, body),
         do: {:ok, "application/json", out, usage_of(ctx, body), true}
  end

  defp client_body(ctx, _r, body) do
    {out, exact} =
      Adapter.translate_response(ctx.attempt.format, body, %{
        model: ctx.target.upstream_model,
        est_input_tokens: ctx.req.est_input_tokens
      })

    {u, finish} = Usage.extract(ctx.req.format, out)
    {:ok, "application/json", out, {Usage.normalize(ctx.req.format, u), finish}, exact}
  end

  # plugins on a whole chat answer: citations, then healing (which may re-ask)
  defp respond(%{run: nil}, _raw, ctype, out), do: {:ok, ctype, out, false}

  defp respond(ctx, raw, ctype, out) do
    case Plugins.respond(ctx.run, ctx.req.format, ctx.attempt.format, raw, out) do
      {:ok, ^out, %{healed: false}} -> {:ok, ctype, out, false}
      {:ok, out, %{healed: healed}} -> {:ok, "application/json", out, healed}
      {:reask, ir} -> {:reask, ir, elem(usage_of(ctx, raw), 0)}
    end
  end

  defp add_usage(nil, u), do: u
  defp add_usage(u, nil), do: u

  defp add_usage(a, b),
    do:
      Map.merge(a, b, fn
        _k, x, y when is_number(x) and is_number(y) -> x + y
        _k, nil, y -> y
        _k, x, _y -> x
      end)

  defp usage_of(ctx, body) do
    {u, finish} = Usage.extract(ctx.egress, body)
    {Usage.normalize(ctx.egress, u), finish}
  end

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
    tr = if ctx.translated, do: TStream.new(ctx.egress, ctx.req.format, ctx.rid)
    tap = if Plugins.tap?(ctx.run), do: Plugins.tap_new(ctx.egress)

    acc = %{
      conn: conn,
      scan: Scan.new(ctx.egress),
      tr: tr,
      tap: tap,
      healed: false,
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
        healed: acc.healed
      },
      now_us(),
      overhead
    )

    acc.conn
  end

  defp stream_result({:ok, acc}, ctx),
    do: {if(acc.action, do: :client_aborted, else: :ok), acc |> flush() |> plugin_events(ctx)}

  defp stream_result({:halted, acc}, _ctx), do: {:client_aborted, acc}

  defp stream_result({:error, reason, acc}, ctx),
    do: {:upstream_error, mid_stream_error(acc, ctx, reason)}

  defp relay({:data, bin}, %{tr: nil} = acc, ctx),
    do:
      write(
        %{acc | scan: Scan.feed(acc.scan, bin, now_us()), tap: feed_tap(acc.tap, bin)},
        bin,
        ctx
      )

  defp relay({:data, bin}, acc, ctx) do
    {out, tr} = TStream.feed(acc.tr, bin)

    write(
      %{acc | scan: Scan.feed(acc.scan, bin, now_us()), tr: tr, tap: feed_tap(acc.tap, bin)},
      out,
      ctx
    )
  end

  defp relay(:ping, acc, ctx), do: write(acc, ": ping\n\n", ctx)

  defp feed_tap(nil, _bin), do: nil
  defp feed_tap(t, bin), do: Plugins.tap_feed(t, bin)

  # `ket.citations` / `ket.healing` after the stream's own end (04 §25.2)
  defp plugin_events(%{tap: nil} = acc, _ctx), do: acc

  defp plugin_events(acc, ctx) do
    {out, healed} = Plugins.stream_events(ctx.run, acc.tap)

    with nil <- acc.gone_at,
         true <- IO.iodata_length(out) > 0,
         {:ok, conn} <- chunk(acc.conn, out) do
      %{acc | conn: conn, healed: healed}
    else
      _ -> %{acc | healed: healed}
    end
  end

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
    u = usage || Map.merge(Usage.normalize(ctx.egress || ctx.req.format, %{}), ctx.req.est_units)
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
          model_kind: ctx.req.kind,
          ingress_format: ctx.req.format,
          egress_format: ctx.attempt.format,
          translated: ctx.translated,
          dropped_params: if(ctx.notes, do: ctx.notes.dropped, else: []),
          clamped_params: if(ctx.notes, do: ctx.notes.clamped, else: []),
          warnings: if(ctx.notes, do: ctx.notes.warnings, else: []),
          stream: ctx.req.stream,
          plugins: plugin_meta(ctx, :plugins, []),
          web_engine: plugin_meta(ctx, :web_engine, nil),
          search_requests: plugin_meta(ctx, :search_requests, 0),
          search_cost_micros: plugin_meta(ctx, :search_cost_micros, 0),
          files_parsed: plugin_meta(ctx, :files_parsed, 0),
          plugin_usage: if(ctx[:run], do: ctx.run.usage),
          healed: false,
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

  # before the plugins ran (a parse error), only their ids are known
  defp plugin_meta(%{run: %{meta: m}}, k, _default), do: Map.fetch!(m, k)
  defp plugin_meta(%{plugins: %{ids: ids}}, :plugins, _default), do: ids
  defp plugin_meta(_ctx, _k, default), do: default

  defp now_us, do: System.monotonic_time(:microsecond)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
