defmodule KetWeb.AI.Proxy do
  @moduledoc """
  The request lifecycle of 04 §3.2 / §3.3 for passthrough (the ingress format is one the target serves natively):
  read the body (capped), parse (`Ket.AI.Formats`), plan the route in the env snapshot (`Ket.AI.Router`: alias,
  routing rules, the `initialPickModel` hook, target filter and order, fallback chain), build the upstream request
  (`Ket.AI.Adapter`), relay it (`Ket.AI.Relay`) and answer with Ket's headers.

    * Aliases (04 §6.2): the resolved kind must be `chat` on these endpoints (`invalid_input`, `details.reason =
      "wrong_kind"`); the alias's `default_params` fill fields the client body lacks and the target's
      `params_override` replaces fields, by name in the ingress format (shortcut: Gemini bodies are forwarded
      unchanged unless Ket rewrote them); routing-rule and hook params sit between the two. The primary alias's
      `retry.max_attempts`, `retry.ttfb_timeout_ms` and `total_timeout_ms` bound the attempt loop. `ket-model` is
      the serving alias and `ket-route-reason` `alias`, `direct`, `rule:<rtr_id>`, `hook`, `debug`, `prompt`,
      `guardrail` or `fallback`. `models` (OpenRouter fallbacks) and `provider{}` never reach a provider that is
      not OpenRouter.

  When the target does not serve the ingress format, the request is translated (#74, 04 §5): `Ket.AI.Translate`
  picks the target's preferred format, maps the body through the IR with the parameter matrix (mode from
  `ket-translation`), and the response comes back through the IR (`Ket.AI.Translate.Stream` for SSE). Usage is read
  from the upstream bytes in the egress format; `x-ket-dropped-params`, `x-ket-clamped-params` and `ket-warning`
  report what translation changed. `count_tokens` to an Anthropic or Gemini target is translated to its endpoint.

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
      shortcut: translated requests are not cached; cache them once the stored bytes are the client-format output.
    * Non-streamed: the answer is buffered (`max_response_bytes`, 256 MB) and sent unchanged unless a post guardrail
      or rehydration changed it; usage comes from `Ket.AI.Usage.extract/2`. An answer lost after a 2xx (over the cap,
      timeout, closed) records estimated usage.
    * Streamed: client headers go out on the upstream's first 2xx, then every upstream chunk is written as is and fed
      to `Ket.AI.SSE.Scan`. A silent upstream gets `: ping` comments every `keepalive_ms` (15 s). A mid-stream
      failure ends the stream with the format's error event (§3.5).
    * Client abort (§3.6, `Ket.AI.AbortPolicy`): `cancel` closes the upstream connection (usage estimated);
      `drain` keeps reading to EOF or `drain_max_ms` (300 s, env setting `settings.ai.drain_max_ms`; `drain_cut`)
      with exact usage. The action comes from `ket-on-client-abort` (`sk` only), else the model's policy
      (`cancel`, `drain` or a KEX `when` evaluated at abort time), else `cancel`.
      A routing hook's `setAbortBehavior` sits between the header and the model's policy.
    * Attempts (§7.7), only before the first byte: the plan's targets in order (each translated when it does not
      serve the ingress format), skipping open breakers. `401/403` from the provider → `502 provider_auth_failed`
      (fatal, the breaker opens for 5 min); `429` with `retry-after` ≤ 2 s is retried on the same target when it is
      the only one left, else the target is throttled and the next one tried; `408/5xx/529`, transport failures and
      timeouts fall back to the next target (context-length `400`s to a target with a larger window); other `4xx`
      are passed through. When every attempt failed, the last upstream error is passed through (or
      `upstream_error` (502) / `upstream_timeout` (504) / `no_healthy_target` (503)). Every attempt feeds
      `Ket.AI.Router.Health`. A fallback target never writes the response cache (the key names the first target).
      shortcut: `custom` providers retry their own target only and do not fall back yet.

  Prompt caching (#77, 04 §8): the sticky key (`Ket.AI.Router.Sticky.key/3`) orders the targets (sticky pick first)
  and gives OA-format targets an auto `prompt_cache_key`; a response with cache reads warms a derived key. OA-format
  responses get OpenRouter-shaped usage (`Ket.AI.CacheReport`; the final usage chunk of a stream), and non-streamed
  responses the `ket-cost-micros` / `ket-cache-read-tokens` / `ket-cache-write-tokens` headers.

  * Other kinds (04 §24.1, #140): `/ai/v1/embeddings` (`:oa_embed`) and `/ai/v1/rerank` (`:rerank`). The resolved
    alias's kind, or the catalog row's for a direct name, must be the endpoint's (`wrong_kind`; a name the catalog
    does not list is unchecked). The first target whose adapter serves the kind is used (`Ket.AI.Adapter.formats/4`;
    none → `unsupported_feature`): passthrough to `openai` / `openrouter` (and `openai`-type rerank servers), Google
    embeddings translated to `batchEmbedContents` and back (upstream errors then come in the OpenAI envelope).
    Rerank honours the catalog's `max_documents`. Usage a provider does not report is estimated and flagged
    (`usage_estimated`): embedding tokens as input bytes / 4, rerank `ceil(documents / 100)` search units. No
    conversation id is forwarded for these kinds.

  * Decisions (04 §24.7, #144): `/ai/v1/decisions` (`:or_decision`) passes through to OpenRouter's
    `/api/alpha/decisions` for a decision-kind model; a decision alias's chat target (catalog kind `chat`) gets the
    questions as structured output in its native format and the answer back in the decisions shape
    (`Ket.AI.Decisions`).

  * Images (04 §24.3, #141): `/ai/v1/images/generations` (`:oa_image`): passthrough to `openai` and `openrouter`,
    translated for `google` (`generateContent` with an image part) and for an `openrouter` provider with
    `image_route: "chat"`; a translated request makes one call per image (`n` capped at 4, sequential; a failed
    later call ends the series and the images so far are returned with a `ket-warning`). `response_format: "url"`
    against a translated target needs media storage (`ai_store_media`), else `unsupported_feature`. With storage on,
    base64 outputs are stored (`Ket.AI.Media`) and `url` answers link to `/ai/v1/outputs/{air_id}/{index}`. Usage:
    `images_out` is the images returned, tokens as reported (else the prompt estimate, flagged); the event carries
    `cost_variant` (`<size>:<quality>`, the `unit_prices.image` key), `outputs` and `media_bytes_out`.

  Message transforms (#164, 04 §25.3, `Ket.AI.Transforms`) run on the IR before dispatch; the applied ones are in
  `ket-transforms` and the event's `transforms_applied`.

  Plugins (04 §25.2, #163, `Ket.AI.Plugins`): a chat body's `plugins` field is removed before anything else.
  `web` uses the target's own search (a tool added to the final upstream body, or the plugin forwarded to
  OpenRouter) or runs an external search whose results join the system prompt; `file-parser` turns documents into
  text for targets without file input; both edit the request through the IR, which is then encoded for the egress
  format even on passthrough. Whole answers get `url_citation` annotations in the client's shape and healing
  (`ket-healed: 1` when repaired; an unrepairable answer is re-asked on the same target up to `retry` times, the
  usage of every round summed); streams end with `ket.citations` / `ket.healing` SSE events. Telemetry adds
  `plugins`, `web_engine`, `search_requests`, `search_cost_micros`, `files_parsed`, `plugin_usage` and `healed`.
  shortcut: the plugin run is prepared once, on the first usable target, and reused on fallback targets.
  A lenient request to a target without file input (`Ket.AI.Translate.accepts?/3`, 04 §25.5) gets the
  file-parser on `pdf-text` when it did not ask for it.

  Videos (04 §24.4, #142): `POST /ai/v1/videos` (`:oa_video`) is submitted like any request to `openrouter` or
  an `openai` provider with `settings.supports_video` (`callback_url` removed from the upstream body; a `vk` key
  may name one only on its `callback_hosts`). The provider's acceptance becomes a job (`Ket.AI.Videos.accept/2`)
  and the client gets `202 {id: air_…, object: "video.job", status, polling_url}`; no request event is emitted
  then, the job emits the single one at its terminal state. The job routes are `KetWeb.AI.Videos`.

  Every request ends with the telemetry event `[:ket, :ai, :request]` (measurements `duration_us`, `overhead_us`
  (Ket's own time, §3.2), `ttft_us`; metadata ids, formats, `status`, `abort_action`, `usage`, `usage_estimated`,
  `finish_reason`, `cost_micros`, `uncached_cost_micros`, `cache_savings_micros`, `sticky`, `cache_reset_reason`,
  `cache_status` (`none | hit | miss | bypass`), `saved_usage`, `guardrail_flags`, `prompt_version_id`, `origin`,
  `purpose`, `route_reason`, `route_trace`, `variant`,
  `preset_id`, `preset_version`, `guardrails`, `hook_status`, `tags`, `log_mode`, `attempt_log`)
  and `Ket.AI.Observe.record/1` (#79): spend counters, the `ai_requests` row at the effective log
  level and, at `full`, the bodies. The upstream response is captured for that (`Ket.AI.Capture`, §3.3) at every level.
  Also `model_kind`, `translated` and the §24.1 unit fields in `usage`.
  Request extensions read here (§2.2, headers win over body fields): `ket-user-id` (OA `user` /
  `safety_identifier`, AN `metadata.user_id`), `ket-conversation-id` (body `session_id`, `x-session-id`),
  `ket-message-id` (else a new `msg_`, answered as `ket-message-id`), `ket-client`, `ket-trace-id`,
  `ket-properties` (JSON object ≤ 4 KB, else OA `metadata`), `ket-log` and `ket-consent` / `x-ket-consent`.
  `cache_reset_reason` is also `conversation_set_model` / `effort_change` (the plan's), and the metadata carries
  `conversation_id`, `message_id`, `parent_message_id`, `conv_state` and `conversation_hook_status`.

  Accounting (04 §25.4): every finished request is priced with zero-completion insurance (`Ket.AI.Cost.charge/4`,
  in `Ket.AI.Observe`). With OpenRouter's `usage: {include: true}` (always for `sk` callers) the response carries
  `cost`, `cost_details` and `cache_discount` (`KetWeb.AI.AccountingFields`; OA bodies already get them from
  `Ket.AI.CacheReport`): spliced into the usage object of a non-streamed body, or as a final usage event of a
  complete stream (OpenAI chat: before `data: [DONE]`). The `usage` field is not forwarded to non-OpenRouter
  providers. `ket-app`, `X-Title` or the `HTTP-Referer` (`Referer`) host name the request's `app`.

  Conversations (04 §9): a request with a conversation answers `ket-conversation-id: cnv_…` (the `ai_requests` row
  gets that id) next to `ket-message-id` (its parent is the conversation's last message). After a served response the
  conversation's counters are cast to its owner (`Ket.AI.Conversations.record/2`, usage, cost, last target) and the
  `.background` conversation hooks run with this request's usage counted.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes` (request), `max_response_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  `drain_max_ms` is also an env setting (`settings.ai.drain_max_ms`, 04 §3.6).
  shortcut: these are node settings with the alias mapping's retry values on top; per-env timeouts (04 §3.6) plug in
  with #80.
  """
  import Plug.Conn

  require Logger

  alias Ket.AI.{
    AbortPolicy,
    Adapter,
    Attempt,
    Audio,
    Budgets,
    CacheReport,
    Capture,
    Conversations,
    Cost,
    Decisions,
    Formats,
    LogLevel,
    Media,
    Observe,
    Relay
  }

  alias Ket.AI.{
    Cache,
    Catalog,
    Evals,
    Guardrails,
    IR,
    ParamMatrix,
    Plugins,
    Prompts,
    PromptTemplating,
    Router,
    Satisfaction,
    SemanticCache,
    Snapshot,
    Text,
    Transforms,
    Translate,
    Usage,
    Videos
  }

  alias Ket.AI.Adapter.Custom
  alias Ket.AI.Router.{Health, Sticky}
  alias Ket.AI.SSE.Scan
  alias Ket.AI.Translate.Stream, as: TStream
  alias Ket.Error
  alias KetWeb.AI
  alias KetWeb.AI.AccountingFields

  @defaults %{
    keepalive_ms: 15_000,
    ttfb_timeout_ms: 300_000,
    idle_timeout_ms: 300_000,
    drain_max_ms: 300_000,
    max_body_bytes: 32 * 1024 * 1024,
    # a 2048-input float embeddings answer is ~126 MB at 3072 dims
    max_response_bytes: 256 * 1024 * 1024,
    max_attempts: 3
  }
  @error_body_max 1_048_576
  @collect_max 1_048_576
  @cache_entry_max 256 * 1024
  # shortcut: one rate for audio tokens (Gemini documents 25/s; OpenAI is close), a per-row rate when catalogs carry one
  @audio_tokens_per_second 25

  @doc "Proxies one chat request of ingress `format` for the authenticated key `auth`."
  @spec call(Plug.Conn.t(), map(), atom(), keyword(), String.t()) :: Plug.Conn.t()
  def call(conn, auth, format, opts, rid) do
    t0 = now_us()
    ts_ms = System.os_time(:millisecond)
    cfg = config(conn)

    case read_request(conn, format, cfg.max_body_bytes) do
      {:ok, raw, conn} ->
        case prepare(conn, auth, format, raw, opts, cfg, rid) do
          {:ok, ctx} ->
            cfg = alias_config(ctx.cfg, ctx.target)

            ctx =
              Map.merge(ctx, %{
                cfg: cfg,
                rid: rid,
                t0: t0,
                ts_ms: ts_ms,
                auth: auth,
                deadline: now_ms() + total_timeout(ctx.target)
              })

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
    case Ket.Trace.span("ai.budgets", fn -> Budgets.admit(ctx.snap, admission_facts(ctx)) end) do
      {:ok, adm} ->
        case downgrade(conn, ctx, adm) do
          {:ok, ctx} ->
            try do
              conn
              |> put_headers(adm.headers)
              |> dispatch(%{ctx | adm: adm})
            after
              cleanup(adm)
            end

          {:error, e} ->
            Budgets.release(adm)
            fail(conn, ctx, e, 0)
        end

      {:error, e, headers} ->
        fail(put_headers(conn, headers), ctx, e, 0)
    end
  end

  # 13 §15.1 `ai.cleanup`: after the answer (the client already has its last byte)
  defp cleanup(adm) do
    Ket.Trace.phase(:post_response)
    Ket.Trace.span("ai.cleanup", fn -> Budgets.release(adm) end)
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
      alias_id: Map.get(t, :alias_id),
      model: req.model,
      est_tokens: est,
      est_cost:
        Cost.of(
          %{
            input: req.est_input_tokens,
            output: est - req.est_input_tokens,
            reasoning: 0,
            cache_read: 0,
            cache_write_5m: 0
          },
          ctx.prices,
          req.format
        )
    }
  end

  defp user_id(env_id, u) when is_binary(u), do: Ket.ID.derive_user(env_id, :app_user, u)
  defp user_id(_env_id, _u), do: nil

  defp downgrade(_conn, ctx, %{downgrade: nil}), do: {:ok, ctx}

  # the budget's downgrade model replaces the routed targets; the response cache key named the old target
  defp downgrade(_conn, ctx, %{downgrade: model}) do
    with {:ok, [t | _] = targets} <- Snapshot.resolve(ctx.snap, model, ctx.auth.kind),
         ctx = %{
           ctx
           | base: %{ctx.base | model: model},
             plan: %{ctx.plan | model: model},
             queue: targets,
             first: t,
             cache: nil,
             semantic: nil,
             route_reason: "budget"
         },
         {:ok, ctx} <- for_target(ctx, t),
         do: {:ok, %{ctx | req: %{ctx.req | model: model}}}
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

  # a multipart transcription or image edit form (04 §24.6, §25.6): Plug spools each file part to a temp file, read
  # back and removed here
  defp read_request(conn, format, max) when format in [:oa_transcribe, :oa_image] do
    case get_req_header(conn, "content-type") do
      ["multipart/form-data" <> _ | _] -> read_form(conn, max)
      _ -> read_all(conn, max, [], 0)
    end
  end

  defp read_request(conn, _format, max), do: read_all(conn, max, [], 0)

  defp read_form(conn, max) do
    case parse_form(conn, max) do
      {:ok, params, conn} ->
        read = uploads(params)

        # every other (nested) file part too: Plug.Upload only removes them when the (keep-alive) connection
        # process exits
        rm_uploads(params)

        case read do
          {:ok, params} -> {:ok, {:form, params}, conn}
          {:error, e} -> {:error, e, conn}
        end

      error ->
        error
    end
  end

  @doc false
  # a multipart body as Plug params (file parts are `%Plug.Upload{}` temp files); shared with the Files API
  @spec parse_form(Plug.Conn.t(), pos_integer()) ::
          {:ok, map(), Plug.Conn.t()} | {:error, Error.t(), Plug.Conn.t()}
  def parse_form(conn, max) do
    opts =
      Plug.Parsers.init(
        parsers: [:multipart],
        pass: [],
        length: max,
        read_length: 65_536,
        read_timeout: 15_000
      )

    try do
      conn = Plug.Parsers.call(conn, opts)
      {:ok, conn.body_params, conn}
    rescue
      Plug.Parsers.RequestTooLargeError ->
        {:error, Error.new(:payload_too_large, "the request body is over #{max} bytes"), conn}

      _ in [Plug.Parsers.ParseError, Plug.Parsers.BadEncodingError, Plug.BadRequestError] ->
        {:error, Error.new(:invalid_input, "the multipart body could not be parsed"), conn}

      Plug.Parsers.UnsupportedMediaTypeError ->
        {:error, Error.new(:invalid_input, "the body is multipart/form-data"), conn}
    end
  end

  # a Plug.Upload path is the temp file Plug.Parsers wrote, never request input
  # sobelow_skip ["Traversal.FileModule"]
  defp rm_uploads(%Plug.Upload{path: path}), do: File.rm(path)
  defp rm_uploads(%{} = m), do: Enum.each(m, fn {_, v} -> rm_uploads(v) end)
  defp rm_uploads(l) when is_list(l), do: Enum.each(l, &rm_uploads/1)
  defp rm_uploads(_), do: :ok

  # every file part (a field, or a list of them for `image[]`) read into `{data, filename, content_type}`
  defp uploads(params) do
    Enum.reduce_while(params, {:ok, params}, fn {k, v}, {:ok, acc} ->
      case upload(v) do
        {:ok, ^v} -> {:cont, {:ok, acc}}
        {:ok, f} -> {:cont, {:ok, Map.put(acc, k, f)}}
        error -> {:halt, error}
      end
    end)
  end

  # a Plug.Upload path is the temp file Plug.Parsers wrote, never request input
  # sobelow_skip ["Traversal.FileModule"]
  defp upload(%Plug.Upload{path: path} = u) do
    read = File.read(path)
    File.rm(path)

    case read do
      {:ok, data} ->
        {:ok, %{"data" => data, "filename" => u.filename, "content_type" => u.content_type}}

      {:error, _} ->
        {:error, Error.new(:internal, "the uploaded file could not be read back")}
    end
  end

  defp upload([_ | _] = l) do
    Enum.reduce_while(Enum.reverse(l), {:ok, []}, fn v, {:ok, acc} ->
      case upload(v) do
        {:ok, f} -> {:cont, {:ok, [f | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp upload(v), do: {:ok, v}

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

  defp prepare(conn, auth, format, raw, opts, cfg, rid) do
    with {:ok, req} <- Ket.Trace.span("ai.parse", fn -> Formats.parse(format, raw, opts) end),
         # `plugins` (04 §25.2) is Ket's: read from chat bodies and never sent upstream as such
         {:ok, plugins, body} <-
           if(req.kind == :chat and req.op == :chat,
             do: Plugins.parse(req.body),
             else: {:ok, nil, req.body}
           ),
         req = %{req | body: body},
         requested = req.model,
         snap = Snapshot.get(auth.env_id),
         :ok <- vk_model(auth, requested),
         {:ok, req, prompt} <- route(snap, req, auth),
         {:ok, plan} <-
           Ket.Trace.span("ai.route", fn ->
             Router.plan(snap, %{
               env_id: auth.env_id,
               rid: rid,
               req: req,
               headers: conn.req_headers,
               auth: auth
             })
           end),
         # a preset or variant may have rewritten the body (04 §25.1)
         req = %{req | body: Map.get(plan, :body, req.body)},
         {:ok, req, plan} <- templating(snap, req, plan, auth, conn),
         {:ok, req, plan, guard} <- pre_guard(snap, req, plan, {auth, rid}, requested),
         sticky_key = Sticky.key(format, req.body, conn.req_headers),
         {[t | _] = targets, sticky} <-
           Sticky.order(plan.targets, auth.env_id, sticky_key,
             route_pinned: pinned?(conn, req.body),
             last: last_target(plan),
             healthy?: &Health.admit?(Health.key(auth.env_id, &1))
           ),
         :ok <- kind_ok(t, req.kind),
         {:ok, [t | _] = targets} <- kind_targets(targets, req, snap),
         :ok <- documents_ok(req, t, snap),
         :ok <- video_ok(req, auth, snap),
         {:ok, obs} <- identity(conn, auth, observe_fields(conn, auth, req)),
         ctx = %{
           base: req,
           req: req,
           requested: requested,
           auth: auth,
           plan: plan,
           queue: targets,
           first: t,
           target: t,
           skipped: [],
           attempt_log: [],
           mode: Translate.mode(AI.header(conn, "ket-translation"), req.model),
           cfg: %{cfg | drain_max_ms: snap.drain_max_ms || cfg.drain_max_ms},
           abort: request_abort(conn, auth, plan.abort),
           sticky_key: sticky_key,
           sticky: sticky,
           obs: conv_obs(obs, plan),
           snap: snap,
           plugins: plugins,
           run: nil,
           adm: Budgets.none(),
           guard: guard,
           cache: nil,
           semantic: nil,
           online: online(snap, req, plan, t, requested),
           prompt_version_id: prompt && prompt.id,
           route_reason: guard.reason || if(prompt, do: "prompt", else: plan.reason),
           # images (#141): stored outputs and the links to them
           media: Map.get(snap, :media, Media.defaults()),
           project_id: Map.get(snap, :project_id),
           base_url: base_url(conn),
           video_ttl_min: Map.get(snap, :video_ttl_min, Videos.ttl_min(nil)),
           # conversations are chat-only (04 §24.1)
           conversation_id: if(req.kind == :chat, do: AI.header(conn, "ket-conversation-id")),
           client_headers: conn.req_headers,
           usage_include: usage_include?(auth, req)
         },
         {:ok, ctx} <- for_target(ctx, t) do
      {cache, semantic, req} =
        if ctx.native, do: cache_opts(conn, ctx.req, t, auth), else: {nil, nil, ctx.req}

      {:ok, %{ctx | cache: cache, semantic: semantic, req: req}}
    end
  end

  # the per-target part of the request: adapter, format (native or the translation egress), the body with alias
  # defaults (client wins), rule/hook params and the target's overrides (target wins), prices and the Attempt
  defp for_target(ctx, t) do
    case adapter(t.provider) do
      {:ok, adapter} ->
        for_adapter(ctx, t, adapter)

      :error ->
        {:error,
         Error.new(
           :no_healthy_target,
           "provider #{t.provider.slug} has no adapter for #{t.provider.api_type}"
         )}
    end
  end

  defp for_adapter(ctx, t, adapter) do
    base = ctx.base

    # a non-chat kind (04 §24.1) is passthrough, or Google embeddings translated by the adapter: its egress
    # stays the client format (the answer is translated back before usage is read), the attempt names the wire one
    kind_egress =
      if base.kind != :chat,
        do: kind_egress(t, base, Snapshot.get(ctx.auth.env_id).overrides) || base.format

    with :ok <- custom_ok(adapter, base.format, base),
         {:ok, body} <- decision_body(base, kind_egress, t, ctx.snap),
         req = target_req(base, body, t, ctx.plan.params),
         :ok <- images_ok(base, kind_egress, ctx.snap),
         {:ok, req, warnings} <- fit(kind_egress, req, ctx.mode == :lenient),
         {:ok, fields} <-
           native_effort(ctx, t, target_fields(ctx, t, adapter, kind_egress, req, warnings)) do
      {:ok, Map.merge(ctx, fields)}
    end
  end

  # 04 §5.3: a passthrough body's effort (the client's, an alias default, a rule or the target override) is checked
  # against this target's levels; translated targets get the same from `Translate.adjust/5`
  defp native_effort(
         ctx,
         t,
         %{native: true, req: %{op: :chat, kind: :chat, body: %{} = b} = req} = f
       ) do
    levels = ParamMatrix.levels(t.provider.api_type, t.upstream_model, f.attempt.catalog)

    case ParamMatrix.check_body(
           b,
           req.format,
           levels,
           ctx.mode == :strict_params,
           t.upstream_model
         ) do
      {:ok, _b, nil} ->
        {:ok, f}

      {:ok, b, note} ->
        {:ok,
         %{
           f
           | req: %{req | body: b},
             attempt: %{f.attempt | body: b},
             notes: %{dropped: [], clamped: [note], warnings: []}
         }}

      {:error, _} = e ->
        e
    end
  end

  defp native_effort(_ctx, _t, f), do: {:ok, f}

  # count_tokens endpoints reject generation params (Anthropic: "Extra inputs are not permitted")
  defp target_req(%{op: :chat} = base, body, t, params),
    do: %{base | body: body_for(body, t, params)}

  defp target_req(base, _body, _t, _params), do: base

  defp target_fields(ctx, t, adapter, kind_egress, req, warnings) do
    base = ctx.base
    # a custom provider's script takes every client format (04 §4.4)
    formats =
      if adapter == Custom,
        do: [],
        else:
          Adapter.request_formats(
            t.provider,
            base.format,
            req.body,
            adapter.formats(t.provider, :chat, t.upstream_model)
          )

    entry = Catalog.entry(t.provider, t.upstream_model, ctx.snap.overrides)

    %{
      # a translated `n > 1` image request is one upstream call per image (04 §24.3)
      calls: Adapter.calls(kind_egress, req.body),
      target: t,
      req: req,
      adapter: adapter,
      native: native_target?(kind_egress, adapter, base.format, formats),
      egress: target_egress(kind_egress, base.format, formats),
      translated: kind_egress != nil and kind_egress != base.format,
      notes: nil,
      # audio (#143): the catalog row (its `billing`) and what a translated target dropped (`ket-warning`)
      entry: if(base.kind in [:tts, :stt], do: entry),
      warnings: warnings,
      # message transforms (#164): run per target, the limits are the target's catalog row
      limits: Transforms.limits(entry && entry.data, t.provider.api_type),
      requested_transforms: requested_transforms(base, t),
      transforms_applied: [],
      pre_ir: nil,
      prices: Cost.prices(t.provider, t.upstream_model),
      attempt: %{
        target_attempt(ctx, t, req, kind_egress)
        | catalog: entry && entry.data,
          strict_params: ctx.mode == :strict_params
      }
    }
  end

  defp native_target?(nil, adapter, format, formats), do: adapter == Custom or format in formats
  defp native_target?(kind_egress, _adapter, format, _formats), do: kind_egress == format

  defp target_egress(nil, format, formats), do: Translate.pick_format(format, formats)
  defp target_egress(_kind_egress, format, _formats), do: format

  defp target_attempt(ctx, t, req, kind_egress) do
    %Attempt{
      format: kind_egress || ctx.base.format,
      upstream_model: t.upstream_model,
      body: req |> attempt_body() |> upstream_body(req.kind),
      op: req.op,
      forward_provider_prefs: Map.get(t, :forward_provider_prefs, false),
      # Google speech streams only for headerless PCM; WAV comes unary (04 §24.5)
      stream:
        if(kind_egress == :gm_tts,
          do: req.body["response_format"] == "pcm",
          else: req.stream
        ),
      client_headers: ctx.client_headers,
      conversation_id: ctx.conversation_id,
      prompt_cache_key: auto_cache_key(ctx.auth, req, t, ctx.sticky_key, ctx.conversation_id)
    }
  end

  # the `transforms` field (04 §25.3): the target's override, the client's (for Gemini, from the raw body), else the
  # alias default
  defp requested_transforms(base, t) do
    body = transforms_body(base)

    Map.get(t[:params_override] || %{}, "transforms") || (is_map(body) && body["transforms"]) ||
      Map.get(t[:default_params] || %{}, "transforms")
  end

  defp transforms_body(%{body: body}) when is_map(body), do: body

  defp transforms_body(base) do
    if is_binary(base[:raw]) and :binary.match(base.raw, "\"transforms\"") != :nomatch,
      do: Usage.decode(base.raw)
  end

  # 04 §25.3: transforms run on the IR; passthrough re-encodes in the ingress format only when one changed the
  # prompt (or a Gemini body carried the field, which Gemini would reject)
  defp transform(%{req: %{op: :chat, kind: :chat}} = ctx) do
    gm_field = ctx.req.format == :gm_gen and ctx.requested_transforms != nil

    with {:ok, list} <- Transforms.plan(ctx.requested_transforms, ctx.limits) do
      if list == [] and not gm_field, do: {:ok, ctx}, else: run_transforms(ctx, list, gm_field)
    end
  end

  defp transform(ctx), do: {:ok, ctx}

  defp run_transforms(ctx, list, gm_field) do
    # a plugin's edited IR (04 §25.2) is transformed, not the client's
    case pre_decoded(ctx) do
      {:ok, ir, warns} ->
        run_transforms(ctx, list, gm_field, ir, warns)

      # passthrough forwarded bytes the codec cannot read before; the auto default must not turn that into a 400
      {:error, _} when ctx.native and ctx.requested_transforms == nil ->
        {:ok, ctx}

      {:error, _} = e ->
        e
    end
  end

  defp pre_decoded(%{pre_ir: {ir, warns}}), do: {:ok, ir, warns}
  defp pre_decoded(ctx), do: Translate.decode(ctx.req)

  defp run_transforms(ctx, list, gm_field, ir, warns) do
    {ir, applied} = Transforms.run(ir, list, ctx.limits)
    ctx = %{ctx | transforms_applied: applied}

    # the usage fallback (estimated/3) bills the trimmed prompt, not the client's bytes
    ctx =
      if applied == [],
        do: ctx,
        else: put_in(ctx.req.est_input_tokens, Transforms.estimate(ir, ctx.limits.ratio))

    cond do
      not ctx.native ->
        {:ok, %{ctx | pre_ir: {ir, warns}}}

      applied == [] and not gm_field ->
        {:ok, ctx}

      true ->
        ir = %{ir | model: ctx.target.upstream_model, stream: ctx.req.stream}

        with {:ok, %{body: body}} <- Translate.encode(ir, ctx.req.format, translate_target(ctx)),
             do: {:ok, %{ctx | attempt: %{ctx.attempt | body: body}}}
    end
  end

  # plugins (04 §25.2): engines picked, external search and file parsing done once (on the first usable target)
  defp plugins(%{run: nil} = ctx) do
    case file_fallback(ctx) do
      %{} = pl ->
        with {:ok, run} <- Plugins.prepare(pl, ctx.req, plugin_info(ctx)),
             do: plugin_ir(%{ctx | plugins: pl, run: run})

      nil ->
        {:ok, ctx}
    end
  end

  defp plugins(ctx), do: plugin_ir(ctx)

  # lenient requests to a target without file input get their base64 documents parsed to text (04 §25.5)
  defp file_fallback(%{mode: :lenient, req: %{kind: :chat}, egress: egress} = ctx)
       when egress != nil do
    # the plugin is added only when there is a base64 document to parse
    if Translate.accepts?(:file, egress, translate_target(ctx)) or
         not Translate.documents?(ctx.req),
       do: ctx.plugins,
       else: Plugins.with_file_parser(ctx.plugins)
  end

  defp file_fallback(ctx), do: ctx.plugins

  # a plugin edited the request: a translated target encodes the IR in `start/3`, passthrough re-encodes it here
  defp plugin_ir(%{run: %{ir: %IR.Request{} = ir}} = ctx) do
    ctx = %{ctx | pre_ir: {ir, []}}

    if ctx.native do
      target = translate_target(ctx)
      f = ctx.req.format
      ir = %{ir | model: ctx.target.upstream_model, stream: ctx.req.stream}

      with {:ok, ir, notes} <- Translate.adjust(ir, f, f, target, ctx.mode),
           {:ok, %{body: body}} <- Translate.encode(ir, f, target, notes),
           do: {:ok, %{ctx | notes: notes, attempt: %{ctx.attempt | body: body}}}
    else
      {:ok, ctx}
    end
  end

  defp plugin_ir(ctx), do: {:ok, ctx}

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
      key_kind: ctx.auth.kind,
      env_id: ctx.auth.env_id
    }
  end

  # what native plugins add to the final upstream body (search tools, plugins forwarded to OpenRouter)
  defp plugged(%{run: %{} = run} = ctx, a) do
    info = %{api_type: ctx.target.provider.api_type, egress: a.format}
    %{a | body: Plugins.upstream_body(a.body, run, info)}
  end

  defp plugged(_ctx, a), do: a

  defp total_timeout(%{mapping: %{total_timeout_ms: ms}}) when is_integer(ms) and ms > 0, do: ms
  defp total_timeout(_), do: 600_000

  # Gemini bodies are forwarded as bytes unless Ket rewrote them (a prompt, a redaction)
  defp attempt_body(%{format: :gm_gen} = req), do: if(req[:dirty], do: req.body)
  defp attempt_body(req), do: req.body

  # the body decoded (Gemini's is only decoded when a feature needs it)
  defp decoded(%{body: nil, raw: raw} = req), do: %{req | body: Usage.decode(raw)}
  defp decoded(req), do: req

  # online evals (04 §15.3) sampling this request; never with a hook's log mode none / metadata
  defp online(snap, req, plan, t, requested) do
    if req.kind == :chat and req.op == :chat and plan.log_mode not in ["none", "metadata"],
      do:
        Evals.sample(Map.get(snap, :online_evals, []), [
          requested,
          plan.model,
          t[:alias],
          req.model
        ]),
      else: []
  end

  # n = 0 is a cache replay: not a served upstream answer
  defp online_after(_ctx, 0, _text), do: :ok

  defp online_after(ctx, _n, text) do
    case Map.get(ctx, :online, []) do
      [] ->
        :ok

      ids ->
        req = decoded(ctx.req)

        input =
          if is_map(req.body),
            do: req.format |> Text.request_strings(req.body) |> Enum.join("
"),
            else: ""

        Evals.enqueue_online(ids, %{
          env_id: ctx.auth.env_id,
          request_id: ctx.rid,
          model: model_name(ctx),
          input: input,
          output: text
        })
    end
  end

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

  # `ket/prompt:<slug>[@label]` (04 §15.1): the rendered body names the version's model, which `Router.plan/2`
  # resolves; any other model is routed as named
  defp route(snap, req, auth) do
    case Prompts.parse_ref(req.model) do
      {:ok, slug, label} ->
        req = decoded(req)

        with {:ok, v} <- prompt_version(snap, slug, label),
             :ok <- managed_version(v, slug),
             {:ok, [t | _]} <- Snapshot.resolve(snap, v.model, auth.kind),
             {:ok, body} <- json_object(req.body),
             {:ok, body} <- Prompts.render(v, req.format, body, t.provider.api_type) do
          {:ok, %{rebody(req, body) | model: v.model}, v}
        end

      :no ->
        {:ok, req, nil}
    end
  end

  # "AI request templating" (04 §15.1, `Ket.AI.PromptTemplating`): basic prompts into system text, after routing
  # and before guardrails and the cache keys; the trace names what was inserted
  # `ket-templating: off` opts one request out (an app whose system text carries end-user data)
  defp templating(snap, req, plan, auth, conn) do
    mode =
      if AI.header(conn, "ket-templating") == "off",
        do: "off",
        else: Map.get(snap, :templating, "off")

    if mode == "off" or req.kind != :chat or
         not (is_map(req.body) or PromptTemplating.present?(req.raw)) do
      {:ok, req, plan}
    else
      t0 = System.monotonic_time(:microsecond)
      req = decoded(req)

      with {:ok, body} <- json_object(req.body),
           {:ok, new, used} <-
             PromptTemplating.expand(mode, req.format, body, %{snap: snap, auth: auth}),
           do: {:ok, expanded(req, body, new), templated(plan, used, t0)}
    end
  end

  defp expanded(req, body, body), do: req
  defp expanded(req, _body, new), do: rebody(req, new)

  defp templated(plan, [], _t0), do: plan

  defp templated(plan, used, t0) do
    step = %{
      stage: "prompts",
      decision: Enum.join(used, ", "),
      us: System.monotonic_time(:microsecond) - t0
    }

    %{plan | trace: plan.trace ++ [step]}
  end

  defp json_object(%{} = body), do: {:ok, body}
  defp json_object(_), do: {:error, Error.new(:invalid_input, "the body is not a JSON object")}

  # a basic prompt (or a basic version a label still points at after a conversion) has no model to call
  defp managed_version(%{prompt_type: "basic"}, slug),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "#{slug} is a basic prompt: include it in a system message as %{ket:prompts:#{slug}}",
         %{reason: "basic_prompt"}
       )}

  defp managed_version(%{model: nil, number: n}, slug),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "version #{n} of #{slug} has no model: point the label at a managed version",
         %{reason: "basic_prompt"}
       )}

  defp managed_version(_v, _slug), do: :ok

  defp prompt_version(snap, slug, label) do
    case Map.fetch(snap.prompts, {slug, label}) do
      {:ok, v} ->
        {:ok, v}

      :error ->
        {:error,
         Error.new(:unknown_model, "no prompt #{slug} with label #{label} in this environment")}
    end
  end

  defp pre_guard(snap, req, plan, {auth, rid}, requested) do
    models = Enum.uniq([requested, req.model])
    pre = Guardrails.applicable(snap.guardrails, :pre, models, auth.key_id)
    post = Guardrails.applicable(snap.guardrails, :post, models, auth.key_id)
    guard = %{post: post, back: %{}, flags: [], reason: nil}

    if pre == [],
      do: {:ok, req, plan, guard},
      else: run_pre(pre, snap, decoded(req), {plan, auth, guard}, rid)
  end

  defp run_pre(pre, snap, req, {plan, auth, guard}, rid) do
    with {:ok, _} <- json_object(req.body),
         {:ok, r} <-
           Guardrails.pre(pre, %{
             format: req.format,
             body: req.body,
             est_input_tokens: req.est_input_tokens,
             snap: snap,
             who: %{org_id: auth.org_id, env_id: auth.env_id, request_id: rid}
           }) do
      req = if r.changed, do: rebody(req, r.body), else: req
      pre_route(r.route, snap, req, {plan, auth, %{guard | back: r.back, flags: r.flags}})
    end
  end

  defp pre_route(nil, _snap, req, {plan, _auth, guard}), do: {:ok, req, plan, guard}

  defp pre_route(model, snap, req, {plan, auth, guard}) do
    with {:ok, targets} <- Snapshot.resolve(snap, model, auth.kind),
         do: {:ok, req, %{plan | targets: targets, model: model}, %{guard | reason: "guardrail"}}
  end

  # {exact cache opts | nil, semantic plan | nil, req}: the `ket-cache` header, else the alias's `response_cache`
  # (exact: not for requests with tools, 04 §8.7); the semantic plan only for aliases that opted in (§8.8)
  defp cache_opts(conn, req, t, auth) do
    env_id = auth.env_id
    header = Cache.options(AI.header(conn, "ket-cache"))

    semantic? = semantic_on?(header, t)

    alias_exact? =
      header == nil and match?(%{mapping: %{response_cache: %{"enabled" => true}}}, t)

    req = if semantic? or alias_exact? or header not in [nil, :off], do: decoded(req), else: req
    o = if alias_exact?, do: alias_cache(t, req.body), else: header

    {exact_opts(o, conn, req, t, env_id),
     if(semantic?, do: semantic_plan(conn, req, t, auth, header)), req}
  end

  defp semantic_on?(:off, _t), do: false

  defp semantic_on?(header, t),
    do: SemanticCache.settings(t) != nil and (header == nil or header.semantic)

  defp alias_cache(%{mapping: %{response_cache: rc}}, body) do
    if is_map(body) and not tools?(body),
      do: %{read: true, write: true, ttl_ms: (rc["ttl_s"] || 3600) * 1000, semantic: true}
  end

  defp tools?(body), do: Enum.any?(["tools", "functions"], &(body[&1] not in [nil, []]))

  defp exact_opts(o, _conn, _req, _t, _env_id) when o in [nil, :off], do: nil

  defp exact_opts(_o, _conn, %{op: op, kind: kind}, _t, _env_id)
       when op != :chat or kind in [:tts, :stt],
       do: nil

  defp exact_opts(_o, _conn, %{body: body}, _t, _env_id) when not is_map(body), do: nil

  defp exact_opts(o, conn, req, t, env_id) do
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
          req.body,
          Adapter.forward(conn.req_headers, ["anthropic-version", "anthropic-beta"])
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

  # a custom provider's script takes the chat client formats with JSON bodies only (03 §7 `AiClientFormat`)
  defp custom_ok(Custom, format, req) do
    if Custom.client_format?(format) and is_binary(req[:raw]),
      do: :ok,
      else:
        {:error,
         Error.new(
           :unsupported_feature,
           "a custom provider serves only #{Enum.join(Custom.client_formats(), ", ")} requests"
         )}
  end

  defp custom_ok(_adapter, _format, _req), do: :ok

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

  # Kind-aware target filtering (04 §24.1): non-chat kinds keep the targets whose adapter serves the kind (a target
  # without an adapter stays, `for_target/2` answers it); chat targets are filtered by translation (#74)
  defp kind_targets(targets, %{kind: :chat}, _snap), do: {:ok, targets}

  defp kind_targets([t | _] = targets, req, snap) do
    case Enum.filter(
           targets,
           &(kind_egress(&1, req, snap.overrides) != nil or Adapter.module(&1.provider) == :error)
         ) do
      [] ->
        {:error,
         Error.new(
           :unsupported_feature,
           "#{t[:alias] || "#{t.provider.slug}/#{t.upstream_model}"}: #{t.provider.slug} (#{t.provider.api_type}) does not serve #{req.kind} models"
         )}

      ts ->
        {:ok, ts}
    end
  end

  # the upstream formats a kind's ingress can be translated to (04 §24.1)
  @translations %{
    embedding: [:gm_embed],
    image: [:gm_image, :or_image],
    tts: [:gm_tts],
    stt: [:or_stt, :gm_stt]
  }

  # a decision request (04 §24.7): natively to a decision-kind model; to a chat model (catalog kind `chat`, a decision
  # alias's chat target) as structured output in its first native chat format; a model the catalog does not know is
  # asked natively when its provider serves decisions, else as a chat model
  defp kind_egress(t, %{kind: :decision} = req, overrides) do
    entry = Catalog.entry(t.provider, t.upstream_model, overrides)
    data = entry && entry.data

    native =
      if req.format in Adapter.formats(t.provider, :decision, t.upstream_model, data),
        do: req.format

    chat = fn ->
      Enum.find(
        Decisions.chat_formats(),
        &(&1 in Adapter.formats(t.provider, :chat, t.upstream_model, data))
      )
    end

    case entry && Catalog.kind(data) do
      :chat -> chat.()
      nil -> native || chat.()
      _ -> native
    end
  end

  # the egress format of a non-chat kind: the ingress one, or a translation of `@translations`
  defp kind_egress(t, req, overrides) do
    entry = Catalog.entry(t.provider, t.upstream_model, overrides)
    fs = Adapter.formats(t.provider, req.kind, t.upstream_model, entry && entry.data)

    if req.format in fs,
      do: req.format,
      else: Enum.find(Map.get(@translations, req.kind, []), &(&1 in fs))
  end

  # what a translated audio target cannot serve (04 §24.5, §24.6): Ket does not transcode, so Google speech is
  # wav (the default there) or pcm only; Google transcripts are text only, so verbose_json/srt/vtt and timestamps
  # (and speech `speed`) are refused, or dropped with `ket-warning` under `ket-translation: lenient`
  defp fit(:gm_tts, req, lenient) do
    b = req.body

    if b["response_format"] in [nil, :null, "wav", "pcm"] do
      b = Map.put(b, "response_format", if(b["response_format"] == "pcm", do: "pcm", else: "wav"))
      drop(%{req | body: b}, [{"speed", &(&1 not in [nil, :null])}], lenient)
    else
      {:error,
       Error.new(
         :unsupported_feature,
         "Google speech answers wav or pcm only (Ket does not transcode); got #{inspect(b["response_format"])}"
       )}
    end
  end

  defp fit(:gm_stt, req, lenient),
    do:
      drop(
        req,
        [
          {"response_format", &(&1 in ["verbose_json", "srt", "vtt"])},
          {"timestamp_granularities", &(&1 not in [nil, :null, []])}
        ],
        lenient
      )

  defp fit(_egress, req, _lenient), do: {:ok, req, []}

  defp drop(req, checks, lenient) do
    Enum.reduce_while(checks, {:ok, req, []}, fn {field, bad?}, {:ok, r, w} ->
      v = r.body[field]

      cond do
        not bad?.(v) ->
          {:cont, {:ok, r, w}}

        lenient ->
          {:cont, {:ok, %{r | body: Map.delete(r.body, field)}, w ++ ["#{field}_dropped"]}}

        true ->
          {:halt,
           {:error,
            Error.new(
              :unsupported_feature,
              "the target does not serve #{field} #{inspect(v)} (send ket-translation: lenient to drop it)"
            )}}
      end
    end)
  end

  # a decision request translated for a chat target: the questions as structured output (04 §24.7)
  defp decision_body(%{kind: :decision, format: f} = base, egress, t, snap) when egress != f do
    reasoning? =
      case Catalog.entry(t.provider, t.upstream_model, snap.overrides) do
        %{data: d} -> "reasoning" in (d["capabilities"] || [])
        _ -> false
      end

    Decisions.chat_body(egress, base.body, reasoning?)
  end

  defp decision_body(base, _egress, _t, _snap), do: {:ok, base.body}

  # 04 §24.3: a translated target makes one call per image (capped) and answers base64 only, so `url` needs stored
  # outputs to link to
  defp images_ok(%{kind: :image} = req, egress, snap) when egress in [:gm_image, :or_image] do
    max = Adapter.calls(egress, %{"n" => 1_000_000})

    cond do
      is_integer(req.items) and req.items > max ->
        {:error,
         Error.new(:invalid_input, "this target generates at most #{max} images per request (n)")}

      req.body["response_format"] == "url" and not Map.get(snap, :media, Media.defaults()).store ->
        {:error,
         Error.new(
           :unsupported_feature,
           "response_format url needs media storage (ai_store_media) on this target; use b64_json"
         )}

      true ->
        :ok
    end
  end

  defp images_ok(_req, _egress, _snap), do: :ok

  # 04 §24.4: a vk key names a callback_url only on its allowed hosts
  defp video_ok(%{kind: :video, body: body}, auth, snap), do: Videos.callback_ok(body, auth, snap)
  defp video_ok(_req, _auth, _snap), do: :ok

  # Ket delivers the video callback itself (signed, SSRF-guarded); the provider never sees the URL
  defp upstream_body(body, :video) when is_map(body), do: Map.delete(body, "callback_url")
  defp upstream_body(body, _kind), do: body

  # output links start with the public URL (KET_PUBLIC_URL), else the address the client used
  defp base_url(conn) do
    case Application.get_env(:ket, :boot, [])[:public_url] do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> "#{conn.scheme}://#{conn.host}#{port(conn)}"
    end
  end

  defp port(%{scheme: :http, port: 80}), do: ""
  defp port(%{scheme: :https, port: 443}), do: ""
  defp port(conn), do: ":#{conn.port}"

  # rerank: the catalog's `max_documents` (04 §24.2)
  defp documents_ok(%{kind: :rerank, items: n}, t, snap) do
    case Catalog.entry(t.provider, t.upstream_model, snap.overrides) do
      %{data: %{"max_documents" => max}} when is_integer(max) and n > max ->
        {:error,
         Error.new(
           :invalid_input,
           "#{t.provider.slug}/#{t.upstream_model} takes at most #{max} documents (got #{n})"
         )}

      _ ->
        :ok
    end
  end

  defp documents_ok(_req, _t, _snap), do: :ok

  defp body_for(body, t, params) when is_map(body) do
    # stored params come back through Jason (nil for null), the body encoder is :json (null is :null)
    defaults = t |> Map.get(:default_params, %{}) |> Map.reject(fn {_, v} -> v == nil end)

    # a :thinking variant's reasoning fields sit between the alias defaults and the client body (04 §25.1)
    defaults = Map.merge(defaults, Map.get(t, :variant_params, %{}))
    override = t |> Map.get(:params_override, %{}) |> Map.reject(fn {_, v} -> v == nil end)
    params = Map.reject(params, fn {_, v} -> v == nil end)

    body =
      if defaults == %{} and override == %{} and params == %{},
        do: body,
        else: defaults |> Map.merge(body) |> Map.merge(params) |> Map.merge(override)

    # Ket routes `models[]` and applies `preset`, `guardrails` and `transforms` (#164) itself; `provider{}` and
    # `plugins` are OpenRouter's (its adapter decides whether to forward provider{})
    body = Map.drop(body, ["models", "preset", "guardrails", "transforms"])

    if t.provider.api_type == :openrouter,
      do: body,
      else: body |> Map.drop(["provider", "plugins"]) |> drop_usage_include()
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

  # 04 §10.4: what a virtual key may name, and who its caller is
  defp vk_model(%{kind: :vk, vk: vk}, model) do
    if Budgets.model_allowed?(vk, model || "default"),
      do: :ok,
      else:
        {:error,
         Error.new(:model_not_allowed, "this key may not use #{inspect(model || "default")}")}
  end

  defp vk_model(_auth, _model), do: :ok

  # a vk's `obs.app_user_id` is already only the verified ket-user-token subject (`app_user_id/3`)
  defp identity(conn, %{kind: :vk, vk: vk}, obs) do
    sub = obs.app_user_id
    claimed = limit(AI.header(conn, "ket-user-id"), 200)

    case identity_error(vk, sub, claimed) do
      nil -> {:ok, %{obs | app_user_id: vk.bound_user_id || sub || obs.app_user_id}}
      e -> {:error, e}
    end
  end

  defp identity(_conn, _auth, obs), do: {:ok, obs}

  defp identity_error(vk, sub, claimed) do
    cond do
      vk.require_user_token and sub == nil ->
        Error.new(:unauthenticated, "this key needs a valid ket-user-token")

      sub != nil and claimed not in [nil, sub] ->
        Error.new(:forbidden, "ket-user-id does not match the ket-user-token")

      bound_to_other?(vk.bound_user_id, sub || claimed) ->
        Error.new(:forbidden, "this key is bound to another user")

      true ->
        nil
    end
  end

  defp bound_to_other?(nil, _who), do: false
  defp bound_to_other?(bound, who), do: who not in [nil, bound]

  # 04 §2.2 request extensions for the row; headers win over body fields
  @doc false
  # also read by KetWeb.AI.Realtime
  def observe_fields(conn, auth, req) do
    body = if is_map(req.body), do: req.body, else: %{}
    meta = if is_map(body["metadata"]), do: body["metadata"], else: %{}
    {trace, span} = traceparent(AI.header(conn, "traceparent"))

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
      app: app(conn),
      trace_id: limit(AI.header(conn, "ket-trace-id"), 128) || trace,
      span_id: span,
      properties: properties(AI.header(conn, "ket-properties"), meta),
      log_header: AI.header(conn, "ket-log"),
      consent_denied:
        LogLevel.consent_denied?(
          AI.header(conn, "ket-consent") || AI.header(conn, "x-ket-consent")
        )
    }
  end

  # 12 §6.2: the W3C `traceparent` of the caller's span (`00-<32 hex trace>-<16 hex span>-<flags>`), so the customer's
  # OTel trace shows the AI call; `ket-trace-id` wins for the trace id
  @doc false
  def traceparent(
        <<_v::binary-2, "-", trace::binary-32, "-", span::binary-16, "-", _::binary-2>> = tp
      ) do
    trace = String.downcase(trace)
    span = String.downcase(span)

    if tp =~ ~r/\A[0-9a-f]{2}-[0-9a-f]{32}-[0-9a-f]{16}-[0-9a-f]{2}\z/i and
         trace != String.duplicate("0", 32) and span != String.duplicate("0", 16),
       do: {trace, span},
       else: {nil, nil}
  end

  def traceparent(_), do: {nil, nil}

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

  defp adapter(%{api_type: :custom}), do: {:ok, Custom}
  defp adapter(p), do: Adapter.module(p)

  # the per-request abort behaviour (04 §3.6): the sk header, else the routing hook's `setAbortBehavior`; the
  # model's policy is decided at abort time (`gone/2`)
  defp request_abort(conn, %{kind: :sk}, from_hook),
    do: AbortPolicy.effect(AI.header(conn, "ket-on-client-abort")) || from_hook

  defp request_abort(_conn, _auth, from_hook), do: from_hook

  defp dispatch(conn, ctx), do: next(conn, ctx, 0, nil)

  # the next attempt (§7.7): the first remaining target whose breaker admits it; `n` attempts made so far, `last`
  # the last failure
  defp next(conn, %{queue: []} = ctx, n, last), do: exhausted(conn, ctx, n, last)

  defp next(conn, ctx, n, last) do
    if n >= ctx.cfg.max_attempts or now_ms() >= ctx.deadline do
      exhausted(conn, ctx, n, last)
    else
      [t | rest] = ctx.queue
      ctx = %{ctx | queue: rest}

      with {:ok, ctx} <- usable(ctx, t, n),
           {:ok, ctx} <- plugins(ctx),
           {:ok, ctx} <- transform(ctx) do
        start(conn, ctx, n)
      else
        {:skip, why} -> next(conn, %{ctx | skipped: ctx.skipped ++ [why]}, n, last)
        {:error, e} -> next(conn, %{ctx | skipped: ctx.skipped ++ [{:error, e}]}, n, last)
      end
    end
  end

  defp usable(ctx, t, n) do
    cond do
      not Health.admit?(Health.key(ctx.auth.env_id, t)) ->
        {:skip, :breaker_open}

      # prepared in `prepare/7`, response-cache key included
      n == 0 and t == ctx.first ->
        {:ok, ctx}

      true ->
        case for_target(ctx, t) do
          # the cache key and the semantic partition named the first target: no writes for another one
          {:ok, c} ->
            {:ok,
             %{
               c
               | cache: c.cache && %{c.cache | write: false},
                 semantic: c.semantic && Map.delete(c.semantic, :vector)
             }}

          {:error, e} ->
            {:skip, {:error, e}}
        end
    end
  end

  # nothing left: the last failure, or why no target could be tried
  defp exhausted(conn, ctx, n, {:upstream, r, body, code}),
    do: pass_upstream(conn, ctx, r, body, code, n)

  defp exhausted(conn, ctx, n, {:error, %Error{} = e}), do: fail(conn, ctx, e, max(n, 1))

  defp exhausted(conn, ctx, n, nil) do
    e =
      case ctx.skipped do
        [{:error, e} | _] ->
          e

        [:breaker_open | _] ->
          Error.new(:no_healthy_target, "every target's circuit breaker is open")

        _ ->
          Error.new(:upstream_timeout, "the alias's total timeout passed before an attempt")
      end

    fail(conn, ctx, e, max(n, 1))
  end

  # count_tokens: native, or translated to the target's own count endpoint, else an estimate (04 §2.1)
  defp start(conn, %{req: %{op: :count_tokens}} = ctx, n) do
    api = ctx.target.provider.api_type

    cond do
      ctx.native and api in [:anthropic, :google] ->
        attempt(conn, ctx, n + 1)

      api in [:anthropic, :google] ->
        egress = if api == :anthropic, do: :an_msg, else: :gm_gen

        case Translate.count_request(ctx.req, egress, translate_target(ctx)) do
          {:ok, body} -> attempt(conn, translated(ctx, egress, body, nil), n + 1)
          {:error, e} -> next(conn, ctx, n, {:error, e})
        end

      true ->
        estimate(conn, ctx)
    end
  end

  defp start(conn, %{native: true} = ctx, 0), do: cached(conn, ctx)
  defp start(conn, %{native: true} = ctx, n), do: attempt(conn, ctx, n + 1)

  # a translated non-chat kind: the adapter builds the upstream request
  defp start(conn, %{req: %{kind: k}} = ctx, n) when k != :chat, do: attempt(conn, ctx, n + 1)

  # 04 §5: ingress -> IR -> the target's preferred format
  defp start(conn, %{egress: nil} = ctx, n) do
    e =
      Error.new(
        :unsupported_feature,
        "#{ctx.target.provider.slug} (#{ctx.target.provider.api_type}) serves no chat format Ket translates to"
      )

    next(conn, ctx, n, {:error, e})
  end

  defp start(conn, ctx, n) do
    result =
      case ctx.pre_ir do
        {ir, warns} ->
          Translate.request_ir(ir, warns, ctx.req, ctx.egress, translate_target(ctx), ctx.mode)

        nil ->
          Translate.request(ctx.req, ctx.egress, translate_target(ctx), ctx.mode)
      end

    case result do
      {:ok, %{body: body, notes: notes}} ->
        attempt(conn, translated(ctx, ctx.egress, body, notes), n + 1)

      {:error, e} ->
        next(conn, ctx, n, {:error, e})
    end
  end

  defp translate_target(ctx) do
    t = ctx.target
    p = t.provider
    entry = Catalog.entry(p, t.upstream_model, Map.get(ctx.snap, :overrides, %{}))

    %{
      api_type: p.api_type,
      upstream_model: t.upstream_model,
      slug: p.slug,
      capabilities: entry && entry.data["capabilities"],
      catalog: entry && entry.data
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

  defp cached(conn, %{cache: %{read: true, key: key}} = ctx) do
    case Ket.Trace.span("ai.cache", fn -> cache_get(key, ctx) end) do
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

  defp cache_get(key, ctx) do
    case Cache.get(key, ctx.auth.env_id, ctx.requested) do
      nil ->
        nil

      value ->
        Ket.Trace.cached()
        Ket.Trace.cache_hit("ai_response")
        value
    end
  end

  # after an exact miss: the semantic cache (04 §8.8); the vector is kept so the answer can be stored
  defp semantic(conn, %{semantic: %{partition: _} = plan} = ctx) do
    env_id = ctx.auth.env_id

    who = %{org_id: ctx.auth.org_id, env_id: env_id, properties: %{parent_request_id: ctx.rid}}

    case SemanticCache.lookup(plan, ctx.snap, who) do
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

  defp attempt(conn, %{adapter: Custom} = ctx, n), do: custom_attempt(conn, ctx, n)

  defp attempt(conn, ctx, n) do
    # 13 §15.1 `ai.credentials`: the provider key (vault unwrap, `ket.cached` on a DEK cache hit) and the request
    built =
      Ket.Trace.span("ai.credentials", fn ->
        ctx.adapter.build(ctx.target.provider, plugged(ctx, %{ctx.attempt | n: n}), ctx.req.raw)
      end)

    case built do
      {:ok, upstream} -> open_upstream(conn, ctx, upstream, n)
      {:error, e} -> next(conn, log_attempt(ctx, %{error: e.code}), n, {:error, e})
    end
  end

  # one `ai.upstream` client span per attempt (13 §15.1): connect, send and TTFB inside it (`Ket.AI.Relay`), then the
  # body; a failed attempt ends its span before the next one starts
  defp open_upstream(conn, ctx, upstream, n) do
    hkey = Health.key(ctx.auth.env_id, ctx.target)
    t_sent = now_us()
    ttfb = max(min(ctx.cfg.ttfb_timeout_ms, ctx.deadline - now_ms()), 1)

    span =
      Ket.Trace.start_span(
        "ai.upstream",
        %{
          "ket.attempt" => n,
          "ket.provider" => ctx.target.provider.slug,
          "gen_ai.request.model" => ctx.target.upstream_model
        },
        :client
      )

    case Relay.open(upstream, ttfb_ms: ttfb) do
      {:ok, %{status: s} = r} when s in 200..299 ->
        Health.record(hkey, :ok, ttft_ms: div(now_us() - t_sent, 1000))
        Adapter.healed(ctx.target.provider, ctx.attempt)
        conn = deliver(conn, log_attempt(ctx, %{status: s}), r, n, t_sent)
        Ket.Trace.end_span(span, %{"http.response.status_code" => s})
        conn

      {:ok, r} ->
        Ket.Trace.end_span(span, %{
          "http.response.status_code" => r.status,
          error: "status #{r.status}"
        })

        upstream_error(conn, ctx, r, n)

      {:error, reason} ->
        Ket.Trace.end_span(span, error: inspect(reason))
        Health.record(hkey, :error)
        e = transport_error(ctx.target.provider, reason)
        next(conn, log_attempt(ctx, %{error: e.code}), n, {:error, e})
    end
  end

  defp deliver(conn, %{req: %{kind: :video}} = ctx, r, n, t_sent),
    do: video(conn, ctx, r, n, t_sent)

  defp deliver(conn, %{req: %{kind: :tts}} = ctx, r, n, t_sent),
    do: speech(conn, ctx, r, n, t_sent)

  defp deliver(conn, ctx, r, n, t_sent) do
    if ctx.req.stream,
      do: stream(conn, ctx, r, n, t_sent),
      else: whole(conn, ctx, r, n, t_sent)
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

    ctx = log_attempt(ctx, %{status: r.status})

    case heal(ctx, r.status, body) do
      {:ok, ctx} ->
        attempt(conn, ctx, n + 1)

      :error ->
        verdict = ctx.adapter.classify_error(r.status, r.headers, body)
        on_verdict(verdict, conn, ctx, {r, body}, n)
    end
  end

  # a param the model rejects (04 §5.3): one retry of the same target with it renamed or dropped, and a warning
  defp heal(%{healed: true}, _status, _body), do: :error

  defp heal(ctx, status, body) do
    case Adapter.heal(ctx.target.provider, ctx.attempt, status, body) do
      {:ok, a, warning} ->
        {:ok,
         Map.merge(ctx, %{
           attempt: a,
           healed: true,
           warnings: Map.get(ctx, :warnings, []) ++ [warning]
         })}

      :error ->
        :error
    end
  end

  # the only target left: retry it after a short retry-after (§7.7)
  defp on_verdict({:retry, _, ms}, conn, %{cfg: %{max_attempts: max}, queue: []} = ctx, _rb, n)
       when n < max do
    if ms > 0, do: Process.sleep(ms)
    attempt(conn, ctx, n + 1)
  end

  defp on_verdict({verdict, :rate_limited, ms}, conn, ctx, {r, body}, n)
       when verdict in [:retry, :fallback] do
    Health.record(Health.key(ctx.auth.env_id, ctx.target), :rate_limited, retry_ms: ms)
    next(conn, ctx, n, {:upstream, r, body, :rate_limited})
  end

  defp on_verdict({:fallback, :context_length_exceeded, _}, conn, ctx, {r, body}, n) do
    ctx = %{ctx | queue: larger(ctx, ctx.target)}
    next(conn, ctx, n, {:upstream, r, body, :context_length_exceeded})
  end

  defp on_verdict({:fallback, code, _}, conn, ctx, {r, body}, n) do
    Health.record(Health.key(ctx.auth.env_id, ctx.target), :error)
    next(conn, ctx, n, {:upstream, r, body, code})
  end

  defp on_verdict({:fatal, :provider_auth_failed, _}, conn, ctx, {r, _body}, n) do
    Health.record(Health.key(ctx.auth.env_id, ctx.target), :auth)
    msg = "provider #{ctx.target.provider.slug} rejected its key (#{r.status})"
    fail(conn, ctx, Error.new(:provider_auth_failed, msg), n)
  end

  defp on_verdict({_, code, _}, conn, ctx, {r, body}, n),
    do: pass_upstream(conn, ctx, r, body, code, n)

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

  # an API answer: the provider's own error body (an admin-configured upstream) or Ket's JSON, never a page
  # sobelow_skip ["XSS.SendResp"]
  defp pass_upstream(conn, ctx, r, body, code, n) do
    {ctype, body} =
      cond do
        ctx.req.kind != :chat ->
          error_body(ctx, r, body)

        ctx.translated ->
          {"application/json",
           Translate.error(ctx.egress, ctx.req.format, r.status, body, ctx.rid)}

        true ->
          {content_type(r.headers, "application/json"), body}
      end

    conn =
      conn
      |> ket_headers(ctx, r.headers, n)
      |> put_resp_header("content-type", ctype)
      |> send_resp(r.status, body)

    emit(
      ctx,
      n,
      %{
        status: :upstream_error,
        error: code,
        error_message: Adapter.upstream_failure(ctx.target.provider, r.status, body, "").message,
        http_status: r.status,
        response: body,
        response_kind: :json,
        usage: ctx[:spent]
      },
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

  defp fail(conn, ctx, %Error{} = e, n, extra \\ %{}) do
    conn = AI.error(conn, ctx.req.format, e, ctx.rid)

    fields =
      %{status: :error, usage: ctx[:spent]}
      |> Map.merge(extra)
      |> Map.merge(%{error: e.code, error_message: e.message, http_status: e.status})

    emit(ctx, n, fields, now_us(), 0)
    conn
  end

  # --- video jobs (04 §24.4) -----------------------------------------------------------------------------------------

  # the provider accepted the job: the job row, then `202`; the request row is emitted at the terminal state
  defp video(conn, ctx, r, n, t_sent) do
    case Relay.read_body(r, @error_body_max, ctx.cfg.ttfb_timeout_ms) do
      {:ok, body} ->
        info = %{
          rid: ctx.rid,
          auth: ctx.auth,
          project_id: ctx.project_id,
          target: ctx.target,
          model: ctx.target[:alias] || ctx.req.model,
          body: ctx.attempt.body,
          callback_url: ctx.req.body["callback_url"],
          est_seconds: ctx.req.est_units.video_seconds,
          entry_data: video_entry_data(ctx),
          attempts: n,
          ttl_min: ctx.video_ttl_min
        }

        case Videos.accept(info, body) do
          {:ok, job} ->
            conn
            |> ket_headers(ctx, r.headers, n)
            |> server_timing(t_sent - ctx.t0)
            |> put_resp_content_type("application/json")
            |> send_resp(202, Jason.encode!(Videos.submitted(job)))

          {:error, e} ->
            fail(conn, ctx, e, n)
        end

      {:error, :timeout} ->
        fail(conn, ctx, Error.new(:upstream_timeout, "the provider did not finish in time"), n)

      {:error, _} ->
        fail(conn, ctx, Error.new(:upstream_error, "the provider closed the connection"), n)
    end
  end

  defp video_entry_data(%{target: t, snap: snap}) do
    e = Catalog.entry(t.provider, t.upstream_model, snap.overrides)
    e && e.data
  end

  # --- non-streamed -----------------------------------------------------------------------------------------------

  defp whole(conn, ctx, r, n, t_sent) do
    case Relay.read_body(r, ctx.cfg.max_response_bytes, ctx.cfg.ttfb_timeout_ms) do
      {:ok, body} ->
        bodies = if ctx.calls > 1, do: [body | more_calls(ctx, n, ctx.calls - 1)], else: body
        t_done = now_us()
        {body, exact, extra} = translate(ctx, bodies)
        {body, image} = images(ctx, body)

        if Map.has_key?(extra, :miss) do
          # a 2xx decision answer outside the schema: its tokens count, the next target is tried
          e = extra.miss
          Health.record(Health.key(ctx.auth.env_id, ctx.target), :error)
          ctx = Map.put(ctx, :spent, add_usage(ctx[:spent], extra[:normalized]))
          next(conn, log_attempt(ctx, %{error: e.code}), n, {:error, e})
        else
          answer = %{r: r, t_sent: t_sent, t_done: t_done, body: body, exact: exact}
          whole_answer(conn, ctx, n, Map.merge(answer, %{extra: extra, image: image}))
        end

      {:error, :too_large} ->
        lost(
          conn,
          ctx,
          r,
          Error.new(:upstream_error, "the provider's response is over the size cap"),
          n
        )

      {:error, :timeout} ->
        lost(conn, ctx, r, Error.new(:upstream_timeout, "the provider did not finish in time"), n)

      {:error, _} ->
        lost(conn, ctx, r, Error.new(:upstream_error, "the provider closed the connection"), n)
    end
  end

  # `a`: the answer of one attempt (`r`, `body`, `exact`, `extra`, `image`, `t_sent`, `t_done`)
  defp whole_answer(conn, ctx, n, %{image: image} = a) do
    if image && ctx.translated && image.count == 0 do
      # a blocked prompt is still billed upstream: record its usage
      e = Error.new(:upstream_error, "the provider returned no image")
      fail(conn, ctx, e, n, Map.delete(billed(ctx, image.usage, a.exact, image), :raw_usage))
    else
      {u, finish} = answer_usage(ctx, a)
      a = Map.merge(a, %{usage: u, finish: finish})

      case answer_result(ctx, a) do
        {:reask, ir} -> reask(conn, ctx, n, a, ir)
        {:ok, ctype, out, healed} -> answer_ok(conn, ctx, n, a, {ctype, out, healed})
        {:error, e} -> answer_unrenderable(conn, ctx, n, a, e)
      end
    end
  end

  defp answer_usage(ctx, %{image: image, extra: extra, body: body}) do
    cond do
      image -> {image.usage, nil}
      # a plain-text transcript carries its usage beside the body
      Map.has_key?(extra, :usage) -> {extra.usage, nil}
      # a decision from a chat model: usage the translation already normalized (lossless)
      Map.has_key?(extra, :normalized) -> {{:normalized, extra.normalized}, nil}
      true -> whole_usage(ctx, body)
    end
  end

  defp answer_result(_ctx, %{extra: %{error: e}}) when e not in [nil, false], do: {:error, e}

  defp answer_result(ctx, %{r: r, body: body}) do
    with {:ok, ctype, out} <- client_body(ctx, r, body),
         do: plugin_respond(ctx, body, ctype, out)
  end

  # no usage in the body: estimate output from its size, else it would count as an insured empty completion
  defp answer_billed(ctx, a) do
    bytes = if is_binary(a.body), do: byte_size(a.body), else: 0
    billed(Map.put(ctx, :out_bytes, bytes), a.usage, a.exact, a.image)
  end

  # response-healing (04 §25.2): the same target again, with the failed answer and the validator's error
  defp reask(conn, ctx, n, a, ir) do
    h = ctx.run.healing
    ctx = Map.put(ctx, :spent, answer_billed(ctx, a).usage)

    case plugin_ir(%{ctx | run: %{ctx.run | ir: ir, healing: %{h | retry: h.retry - 1}}}) do
      {:ok, ctx} -> start(conn, ctx, n)
      {:error, e} -> fail(conn, ctx, e, n)
    end
  end

  defp answer_ok(conn, ctx, n, a, {ctype, out, healed}) do
    %{r: r, image: image, t_sent: t_sent, t_done: t_done} = a
    ctype = a.extra[:content_type] || ctype
    billed = answer_billed(ctx, a)
    Health.usage(Health.key(ctx.auth.env_id, ctx.target), billed[:raw_usage])
    out = accounted(ctx, out, billed)

    store(ctx, fn ->
      %{status: r.status, content_type: ctype, body: out, usage: billed[:raw_usage]}
    end)

    warm(ctx, billed[:raw_usage])

    fields =
      %{
        http_status: r.status,
        finish_reason: a.finish,
        response: a.body,
        response_kind: :json,
        upstream_us: t_done - t_sent,
        healed: healed
      }
      |> Map.merge(Map.delete(billed, :raw_usage))
      |> Map.merge(image_fields(ctx, image))

    headers =
      {r.headers,
       CacheReport.headers(billed[:raw_usage], billed) ++
         image_warning(ctx, image) ++ if(healed, do: [{"ket-healed", "1"}], else: [])}

    respond(conn, ctx, headers, n, {r.status, ctype, out}, fields, fn ->
      t_sent - ctx.t0 + (now_us() - t_done)
    end)
  end

  # translations and plugins answer iodata; the usage rewrites splice a binary. The accounting fields first: the
  # cache report keeps a `cost` it finds (04 §8.5), the splice skips one
  defp accounted(ctx, out, billed) do
    out = if is_list(out), do: IO.iodata_to_binary(out), else: out

    out =
      if ctx[:usage_include] == true and is_binary(out) and billed[:usage] != nil,
        do:
          AccountingFields.splice(
            ctx.req.format,
            out,
            billed[:raw_usage],
            charge(ctx, billed.usage, :ok)
          ),
        else: out

    CacheReport.body(ctx.req.format, out, ctx.prices)
  end

  # the provider answered (and billed) but Ket cannot render it: a 502 that keeps the usage
  defp answer_unrenderable(conn, ctx, n, a, e) do
    conn = AI.error(conn, ctx.req.format, e, ctx.rid)

    fields = %{
      status: :upstream_error,
      error: e.code,
      http_status: e.status,
      response: a.body,
      response_kind: :json,
      upstream_us: a.t_done - a.t_sent
    }

    billed = Map.delete(billed(ctx, a.usage, a.exact, a.image), :raw_usage)
    emit(ctx, n, Map.merge(fields, billed), now_us(), 0)
    conn
  end

  # plugins on a whole chat answer: citations, then healing (which may re-ask)
  defp plugin_respond(%{run: %{} = run} = ctx, raw, ctype, out) when is_binary(raw) do
    case Plugins.respond(run, ctx.req.format, ctx.attempt.format, raw, out) do
      {:ok, ^out, %{healed: false}} -> {:ok, ctype, out, false}
      {:ok, out, %{healed: healed}} -> {:ok, "application/json", out, healed}
      {:reask, ir} -> {:reask, ir}
    end
  end

  defp plugin_respond(_ctx, _raw, ctype, out), do: {:ok, ctype, out, false}

  # count_tokens calls are free: no usage, so they are never costed or budgeted
  defp billed(%{req: %{op: :count_tokens}}, _u, _exact, _image), do: %{}

  # `raw_usage` (nil when the provider sent none) feeds the cache headers and sticky warm-up; not emitted
  # `exact` is false when a translated answer's usage is Ket's own
  defp billed(ctx, u, exact, image) do
    usage =
      case u do
        {:normalized, n} -> n
        u -> Usage.normalize(ctx.egress, u)
      end

    {settled, est} = settle(ctx, usage, image)

    # shortcut: earlier unusable attempts' tokens (ctx.spent) are counted but not costed, cost them per target if needed
    settled = add_usage(ctx[:spent], settled)

    # a transcript's header seconds are a measurement, so they are priced
    priced = if ctx.req.kind == :stt, do: settled, else: usage

    %{usage: settled, usage_estimated: est or not exact, raw_usage: usage}
    |> Map.merge(Cost.compute(priced, ctx.prices, ctx.egress))
  end

  # a non-chat answer is already in the client's shape (`translate/2`)
  defp client_body(%{req: %{kind: k}, translated: true}, _r, body) when k != :chat,
    do: {:ok, "application/json", body}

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

  # post guardrails and rehydration, then the response (shared by upstream bodies and cache hits);
  # `headers` = {upstream headers, Ket's cost headers}
  # an API answer (the provider's or a cached one, in its own content type), never a page Ket renders
  # sobelow_skip ["XSS.SendResp"]
  defp respond(conn, ctx, {up_headers, extra}, n, {status, ctype, body}, fields, overhead) do
    case Guardrails.post(ctx.guard.post, ctx.req.format, body, ctx.guard.back, guard_ctx(ctx)) do
      {:ok, out, flags} ->
        ov = overhead.()

        conn =
          conn
          |> ket_headers(ctx, up_headers, n)
          |> put_headers(extra)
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

        if n > 0 and Map.get(ctx, :online, []) != [],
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

  # model checks in guardrails call through the request's snapshot (#167)
  defp guard_ctx(ctx),
    do: %{
      snap: ctx.snap,
      who: %{org_id: ctx.auth.org_id, env_id: ctx.auth.env_id, request_id: ctx.rid}
    }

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

    respond(conn, ctx, {[], []}, 0, {v.status, v.content_type, body}, fields, fn ->
      now_us() - ctx.t0
    end)
  end

  defp hit(conn, ctx, %{chunks: chunks} = v) do
    source = fn acc, fun ->
      Enum.reduce_while(chunks, {:ok, acc}, &replay_chunk(&1, &2, fun))
    end

    run_stream(conn, ctx, %{status: v.status, headers: []}, 0, now_us(), source, v.usage)
  end

  defp replay_chunk(bin, {:ok, acc}, fun) do
    case fun.({:data, bin}, acc) do
      {:cont, acc} -> {:cont, {:ok, acc}}
      {:halt, acc} -> {:halt, {:halted, acc}}
    end
  end

  defp zero(ctx), do: Usage.normalize(ctx.req.format, %{})

  # the body was lost after a 2xx: the provider billed the call, so record Ket's estimated usage
  defp lost(conn, ctx, %{status: s}, %Error{} = e, n) when s in 200..299 do
    conn = AI.error(conn, ctx.req.format, e, ctx.rid)
    {usage, _} = settle(ctx, nil)

    emit(
      ctx,
      n,
      %{
        status: :error,
        error: e.code,
        http_status: e.status,
        usage: usage,
        usage_estimated: true
      },
      now_us(),
      0
    )

    conn
  end

  defp lost(conn, ctx, _r, e, n), do: fail(conn, ctx, e, n)

  # a translated answer in the client's shape (Google embeddings 04 §24.2, decisions from a chat model §24.7); `exact`
  # is false when its usage is Ket's; a chat answer outside the decision schema moves on to the next target
  # (`extra.miss`, its tokens in `extra.normalized`)
  defp translate(%{translated: true, req: %{kind: :decision}} = ctx, body) do
    case Decisions.from_chat(ctx.attempt.format, body, ctx.base.body) do
      {:error, e, u} -> {body, false, %{miss: e, normalized: u}}
      {out, nil} -> {out, false, %{}}
      {out, u} -> {out, true, %{normalized: u}}
    end
  end

  defp translate(%{translated: true, req: %{kind: k}} = ctx, body) when k != :chat,
    do:
      Adapter.translate_response(ctx.attempt.format, body, %{
        model: ctx.target.upstream_model,
        est_input_tokens: ctx.req.est_input_tokens,
        body: ctx.attempt.body
      })

  defp translate(_ctx, body), do: {body, true, %{}}

  # tokens of earlier attempts that answered 2xx but unusably (04 §24.7) add to the request's usage
  defp add_usage(nil, u), do: u
  defp add_usage(spent, nil), do: spent

  defp add_usage(spent, u),
    do:
      Map.merge(spent, u, fn
        _k, a, b when is_integer(a) and is_integer(b) -> a + b
        _k, a, b -> b || a
      end)

  # 04 §24.3: the remaining calls of a translated `n > 1` image request, one after another; a failed call ends the
  # series (the images so far are returned)
  defp more_calls(_ctx, _n, 0), do: []

  defp more_calls(ctx, n, left) do
    with {:ok, up} <- ctx.adapter.build(ctx.target.provider, %{ctx.attempt | n: n}, ctx.req.raw),
         {:ok, %{status: s} = r} when s in 200..299 <-
           Relay.open(up, ttfb_ms: ctx.cfg.ttfb_timeout_ms),
         {:ok, body} <- Relay.read_body(r, ctx.cfg.max_body_bytes, ctx.cfg.ttfb_timeout_ms) do
      [body | more_calls(ctx, n, left - 1)]
    else
      {:ok, %{status: _} = r} ->
        Relay.close(r)
        []

      _ ->
        []
    end
  end

  # images: stored outputs and `url` links (`Ket.AI.Media`), and the facts usage and the event need
  defp images(%{req: %{kind: :image}} = ctx, body) do
    Media.images(body, %{
      media: ctx.media,
      scope: %{org_id: ctx.auth.org_id, project_id: ctx.project_id, env_id: ctx.auth.env_id},
      rid: ctx.rid,
      key_id: ctx.auth.key_id,
      key_kind: ctx.auth.kind,
      want_url: ctx.req.body["response_format"] == "url",
      base_url: ctx.base_url
    })
  end

  defp images(_ctx, body), do: {body, nil}

  defp image_warning(%{req: %{items: n}}, %{count: c}) when c < n,
    do: [{"ket-warning", "images: #{c} of #{n} generated"}]

  defp image_warning(%{req: %{body: %{"response_format" => "url"}}}, %{outputs: outs}) do
    case Enum.count(outs, & &1[:not_stored]) do
      0 -> []
      c -> [{"ket-warning", "images: #{c} not stored, answered as b64_json"}]
    end
  end

  defp image_warning(_ctx, _image), do: []

  defp image_fields(_ctx, nil), do: %{}

  defp image_fields(ctx, image) do
    b = ctx.req.body
    variant = [b["size"], b["quality"]] |> Enum.filter(&is_binary/1) |> Enum.join(":")

    %{
      cost_variant: if(variant != "", do: variant),
      outputs: image.outputs,
      media_bytes_out: image.media_bytes
    }
  end

  # images: `images_out` is what was returned; without reported tokens or cost the input is the prompt estimate
  defp settle(%{req: %{kind: :image}} = ctx, u, %{count: c}) do
    u = u || Usage.normalize(:oa_image, %{})

    if u.input + u.output == 0 and u.upstream_cost_micros == nil,
      do: {%{u | input: ctx.req.est_input_tokens, images_out: c}, true},
      else: {%{u | images_out: c}, false}
  end

  defp settle(ctx, u, _image), do: settle(ctx, u)

  # a text/srt/vtt transcript is the speaker's words: a spoken `"usage":{` must not set the billed seconds
  @doc false
  def whole_usage(%{req: %{kind: :stt, body: %{"response_format" => f}}}, _body)
      when f in ["text", "srt", "vtt"],
      do: {nil, nil}

  def whole_usage(ctx, body), do: Usage.extract(ctx.egress, body)

  # no usage, or a rerank answer without search units or tokens: Ket's estimate (04 §24.1), flagged
  # (rerank is billed in search units, so no token estimate there)
  defp settle(%{req: %{kind: :rerank}} = ctx, nil),
    do: {Map.merge(Usage.normalize(:rerank, %{}), ctx.req.est_units), true}

  defp settle(%{req: %{kind: :rerank}} = ctx, %{search_units: 0, input: 0} = u),
    do: {Map.merge(u, ctx.req.est_units), true}

  # transcription: audio seconds from the provider, else the container header; flagged only when the provider
  # reported nothing billable (no seconds, tokens or cost); a row billed in tokens then gets input tokens from the
  # seconds
  defp settle(%{req: %{kind: :stt}} = ctx, u) do
    u = u || Usage.normalize(ctx.req.format, %{})
    header = Map.get(ctx.req.est_units, :audio_seconds_in, 0)

    cond do
      u.audio_seconds_in > 0 ->
        {u, false}

      u.input + u.output > 0 or u.upstream_cost_micros != nil ->
        {%{u | audio_seconds_in: header}, false}

      ctx.entry && ctx.entry.data["billing"] == "tokens" ->
        {%{u | audio_seconds_in: header, input: round(header * @audio_tokens_per_second)}, true}

      true ->
        {%{u | audio_seconds_in: header}, true}
    end
  end

  defp settle(ctx, nil), do: {estimated(nil, ctx, ctx[:out_bytes] || 0), true}

  defp settle(_ctx, u), do: {u, false}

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

  # n = 0 is a cache replay (`saved` the cached usage), else an upstream stream. `buf` collects the upstream bytes
  # (guardrail text, cache entry); a `buffered` post guardrail holds the client bytes in `held` until it passes.
  defp run_stream(conn, ctx, r, n, t_sent, source, saved) do
    t_head = now_us()
    hold = Enum.any?(ctx.guard.post, &(&1.stream_mode == :buffered))
    write_cache = n > 0 and writes_cache?(ctx)
    # `buf` is needed by a post guardrail, the cache entry or an online eval
    collect = hold or ctx.guard.post != [] or write_cache or online?(ctx, n)

    conn = if hold, do: conn, else: open_stream(conn, ctx, r, n, t_sent, t_head)
    overhead = t_sent - ctx.t0 + (now_us() - t_head)

    {status, acc} =
      stream_result(source.(stream_acc(conn, ctx, hold, collect), &relay(&1, &2, ctx)), ctx)

    scan = Scan.finish(acc.scan)
    exact = status == :ok or acc.action == :drain
    seen = Scan.usage(scan)
    status = stream_status(status, scan, acc)
    {conn, status, flags} = finish_stream(acc, ctx, r, n, t_sent, t_head, status)

    if write_cache, do: stream_store(ctx, r, status, scan, acc, seen)

    usage_fields = stream_usage(ctx, n, saved, exact, seen, scan.out_bytes)
    conn = stream_tail(%{acc | conn: conn}, ctx, n, status, seen, usage_fields)
    # the client has its last byte (or is gone): what follows is post-response work (13 §15.1)
    Ket.Trace.phase(:post_response)

    emit(
      ctx,
      n,
      Map.merge(usage_fields, %{
        status: status,
        http_status: r.status,
        abort_action: acc.action,
        finish_reason: scan.finish,
        first_token_at: scan.first_token_at,
        response: acc.cap,
        response_kind: :sse,
        upstream_us: now_us() - t_sent,
        healed: acc.healed,
        guardrail_flags: ctx.guard.flags ++ flags
      }),
      now_us(),
      overhead
    )

    stream_online(ctx, n, status, acc.buf)
    conn
  end

  defp stream_online(ctx, n, :ok, buf) when is_list(buf),
    do: online_after(ctx, n, stream_text(ctx, buf))

  defp stream_online(_ctx, _n, _status, _buf), do: :ok

  defp online?(ctx, n), do: n > 0 and Map.get(ctx, :online, []) != []

  defp stream_acc(conn, ctx, hold, collect) do
    %{
      conn: conn,
      scan: Scan.new(ctx.egress),
      tr: if(ctx.translated, do: TStream.new(ctx.egress, ctx.req.format, ctx.rid)),
      report: CacheReport.Stream.new(ctx.req.format, ctx.prices),
      cap: Capture.new(ctx.cfg.max_body_bytes),
      tap: if(Plugins.tap?(ctx[:run]), do: Plugins.tap_new(ctx.egress)),
      healed: false,
      gone_at: nil,
      action: nil,
      held_done: false,
      buf: if(collect, do: [], else: nil),
      size: 0,
      hold: hold,
      held: [],
      limit: if(hold, do: ctx.cfg.max_body_bytes, else: @collect_max)
    }
  end

  # a 2xx stream whose events (or translation) failed is an upstream error
  defp stream_status(:ok, scan, acc) do
    if scan.error || (acc.tr != nil and acc.tr.failed), do: :upstream_error, else: :ok
  end

  defp stream_status(status, _scan, _acc), do: status

  # only a stream that reached its terminal event: a clean close mid-answer is not replayed
  defp stream_store(ctx, r, status, scan, acc, seen) do
    if status == :ok and scan.finish != nil and is_list(acc.buf) and acc.size <= @cache_entry_max,
      do: store(ctx, fn -> %{status: r.status, chunks: Enum.reverse(acc.buf), usage: seen} end)
  end

  defp stream_usage(ctx, 0, saved, _exact, _seen, _out_bytes),
    do: %{usage: zero(ctx), saved_usage: saved, usage_estimated: false}

  defp stream_usage(ctx, _n, _saved, exact, seen, out_bytes) do
    usage = if exact and seen, do: seen, else: estimated(seen, ctx, out_bytes)

    if exact do
      warm(ctx, usage)
      Health.usage(Health.key(ctx.auth.env_id, ctx.target), seen)
    end

    Map.merge(
      %{usage: usage, usage_estimated: not (exact and seen != nil)},
      Cost.compute(usage, ctx.prices, ctx.egress)
    )
  end

  # a cache hit has no usage event, but the held `data: [DONE]` still ends it
  defp stream_tail(acc, ctx, 0, _status, _seen, _usage_fields),
    do: usage_tail(acc, ctx, :hit, nil, nil).conn

  defp stream_tail(acc, ctx, _n, status, seen, usage_fields) do
    usage_tail(
      acc,
      ctx,
      status,
      seen || usage_fields.usage,
      charge(ctx, usage_fields.usage, status)
    ).conn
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

  # post guardrails on the streamed text (read from the upstream bytes, in the egress format); a held
  # (`buffered`) stream is sent, or refused, only now
  defp finish_stream(%{hold: false} = acc, ctx, _r, _n, _t_sent, _t_head, status) do
    flags =
      case {ctx.guard.post, acc.buf} do
        # too long to check: every post guardrail counts as hit (a check that could not run is a hit)
        {[_ | _] = post, :overflow} ->
          Enum.map(post, & &1.id)

        {[_ | _] = post, buf} when is_list(buf) ->
          {:ok, flags} = Guardrails.post_text(post, stream_text(ctx, buf), guard_ctx(ctx))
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
      case Guardrails.post_text(ctx.guard.post, stream_text(ctx, acc.buf), guard_ctx(ctx)) do
        {:ok, flags} ->
          acc.conn |> open_stream(ctx, r, n, t_sent, t_head) |> send_held(acc.held, status, flags)

        {:error, e, flags} ->
          {AI.error(acc.conn, ctx.req.format, e, ctx.rid), :guardrail_blocked, flags}
      end
    end
  end

  defp send_held(conn, held, status, flags) do
    case chunk(conn, held) do
      {:ok, conn} -> {conn, status, flags}
      {:error, _} -> {conn, :client_aborted, flags}
    end
  end

  defp stream_text(ctx, buf),
    do:
      Text.sse_output(
        ctx.egress || ctx.req.format,
        buf |> Enum.reverse() |> IO.iodata_to_binary()
      )

  defp stream_result({:ok, acc}, ctx) do
    acc = acc |> flush(ctx) |> flush_report(ctx) |> plugin_events(ctx)
    {if(acc.action, do: :client_aborted, else: :ok), acc}
  end

  defp stream_result({:halted, %{hold: true, buf: :overflow} = acc}, _ctx),
    do: {:upstream_error, acc}

  defp stream_result({:halted, acc}, _ctx), do: {:client_aborted, acc}

  defp stream_result({:error, reason, acc}, ctx),
    do: {:upstream_error, mid_stream_error(acc, ctx, reason)}

  # the capture keeps the upstream bytes (the egress format the row names)
  defp relay({:data, _bin} = data, acc, ctx) do
    {acc, gap} = chunk_gap(acc)

    # 13 §15.3: every upstream chunk adds to one `ai.stream` aggregate (count, bytes, longest gap); after a drained
    # client abort the chunks are `ai.drain` (post-response)
    name = if acc.gone_at, do: "ai.drain", else: "ai.stream"
    Ket.Trace.aggregate(name, 1, gap, gap, %{"ket.bytes" => byte_size(elem(data, 1))})
    relay_data(data, acc, ctx)
  end

  defp relay(:ping, %{hold: true} = acc, _ctx), do: {:cont, acc}
  defp relay(:ping, acc, ctx), do: write(acc, ": ping\n\n", ctx)

  defp chunk_gap(acc) do
    now = System.monotonic_time(:nanosecond)
    {Map.put(acc, :t_chunk, now), now - (acc[:t_chunk] || now)}
  end

  defp relay_data({:data, bin}, %{tr: nil} = acc, ctx) do
    {out, report} = CacheReport.Stream.feed(acc.report, bin)
    scan = Scan.feed(acc.scan, bin, now_us())

    acc =
      collect(
        %{
          acc
          | scan: scan,
            report: report,
            cap: Capture.add(acc.cap, bin),
            tap: feed_tap(acc.tap, bin)
        },
        bin
      )

    if acc.buf == :overflow and acc.hold, do: {:halt, acc}, else: write_out(acc, out, ctx)
  end

  defp relay_data({:data, bin}, acc, ctx) do
    {out, tr} = TStream.feed(acc.tr, bin)
    {out, report} = CacheReport.Stream.feed(acc.report, IO.iodata_to_binary(out))
    scan = Scan.feed(acc.scan, bin, now_us())

    acc =
      collect(
        %{
          acc
          | scan: scan,
            tr: tr,
            report: report,
            cap: Capture.add(acc.cap, bin),
            tap: feed_tap(acc.tap, bin)
        },
        bin
      )

    if acc.buf == :overflow and acc.hold, do: {:halt, acc}, else: write_out(acc, out, ctx)
  end

  defp collect(%{buf: buf, size: size, limit: limit} = acc, bin) when is_list(buf) do
    size = size + byte_size(bin)

    if size <= limit,
      do: %{acc | buf: [bin | buf], size: size},
      else: %{acc | buf: :overflow, size: size}
  end

  defp collect(acc, _bin), do: acc

  defp feed_tap(nil, _bin), do: nil
  defp feed_tap(t, bin), do: Plugins.tap_feed(t, bin)

  # `ket.citations` / `ket.healing` after the stream's own end (04 §25.2)
  defp plugin_events(%{tap: nil} = acc, _ctx), do: acc

  defp plugin_events(acc, ctx) do
    {out, healed} = Plugins.stream_events(ctx.run, acc.tap)
    acc = %{acc | healed: healed}

    if acc.gone_at == nil and IO.iodata_length(out) > 0,
      do: acc |> write(out, ctx) |> elem(1),
      else: acc
  end

  # the translator's closing events at upstream EOF
  defp flush(%{tr: nil} = acc, _ctx), do: acc

  defp flush(acc, ctx) do
    {out, tr} = TStream.finish(acc.tr)
    {out, report} = CacheReport.Stream.feed(acc.report, IO.iodata_to_binary(out))
    acc = %{acc | tr: tr, report: report}

    if acc.gone_at == nil and IO.iodata_length(out) > 0,
      do: acc |> write_out(out, ctx) |> elem(1),
      else: acc
  end

  # a held stream keeps the client bytes for `finish_stream/7`
  defp write(%{hold: true} = acc, data, _ctx), do: {:cont, %{acc | held: [acc.held | data]}}

  # a translated chunk may hold no complete event yet
  defp write(%{gone_at: nil} = acc, data, ctx) do
    size = IO.iodata_length(data)

    if size == 0 do
      {:cont, acc}
    else
      # 13 §15.1 `ai.forward`: one aggregate over the writes to the client
      case forward(acc.conn, data, size) do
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

  defp forward(conn, data, size),
    do:
      Ket.Trace.aggregate_time("ai.forward", 1, %{"ket.bytes" => size}, fn ->
        chunk(conn, data)
      end)

  # the held partial line of the usage rewriter, at upstream end of stream
  defp flush_report(acc, ctx) do
    case CacheReport.Stream.flush(acc.report) do
      tail when tail in ["", []] -> acc
      tail -> acc |> write_out(tail, ctx) |> elem(1)
    end
  end

  # 04 §25.4: with usage included, OpenAI chat's `data: [DONE]` waits until the usage chunk is out.
  # shortcut: a [DONE] split across two client chunks passes through (the usage chunk then follows it)
  defp write_out(acc, out, %{usage_include: true, req: %{format: :oa_chat}} = ctx) do
    bin = IO.iodata_to_binary(out)

    case :binary.split(bin, "data: [DONE]") do
      [before, tail] ->
        if String.trim(tail) == "",
          do: write(%{acc | held_done: true}, before, ctx),
          else: write(acc, bin, ctx)

      _ ->
        write(acc, bin, ctx)
    end
  end

  defp write_out(acc, out, ctx), do: write(acc, out, ctx)

  # the final usage event of a stream with usage included (a complete stream only: a failed one already ended with
  # the format's error event, a gone client gets nothing)
  # an error answer (a guardrail block of a held stream) is no stream to end
  defp usage_tail(%{conn: %Plug.Conn{state: s}} = acc, _ctx, _status, _usage, _charge)
       when s != :chunked,
       do: acc

  defp usage_tail(%{gone_at: nil} = acc, %{usage_include: true} = ctx, :ok, %{} = usage, charge) do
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

  # what the request costs at the target's prices, with zero-completion insurance (04 §25.4)
  defp charge(ctx, usage, status) do
    format = ctx.egress || ctx.req.format

    Map.put(
      Cost.charge(usage, ctx.prices, format, status),
      :breakdown,
      Cost.breakdown(usage, ctx.prices, format)
    )
  end

  # 04 §8.4: a cache hit activates a derived sticky key
  defp warm(ctx, %{cache_read: n}) when n > 0, do: Sticky.warm(ctx.auth.env_id, ctx.sticky_key)
  defp warm(_ctx, _usage), do: :ok

  defp put_headers(conn, headers),
    do: Enum.reduce(headers, conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)

  defp gone(acc, ctx) do
    Ket.Trace.vars(%{"response.client_aborted" => true})

    case AbortPolicy.decide(ctx.abort, ctx.target.on_client_abort, fn -> abort_vars(acc, ctx) end) do
      :drain ->
        # the client is gone: the drained rest of the stream is post-response work (13 §15.1 `ai.drain`)
        Ket.Trace.phase(:post_response)
        {:cont, %{acc | gone_at: now_ms(), action: :drain}}

      :cancel ->
        {:halt, %{acc | gone_at: now_ms(), action: :cancel}}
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
        # a custom stream counts its own output bytes (no Scan)
        "output_tokens_est" => div(if(acc[:scan], do: acc.scan.out_bytes, else: acc.out_bytes), 4)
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
    u = usage || Map.merge(Usage.normalize(ctx.egress || ctx.req.format, %{}), ctx.req.est_units)
    input = if u.input + u.cache_read > 0, do: u.input, else: ctx.req.est_input_tokens
    %{u | input: input, output: max(u.output, div(out_bytes, 4))}
  end

  # --- custom apiType (04 §4.4): the provider's script converts both directions ------------------------------------

  defp custom_attempt(conn, ctx, n) do
    p = ctx.target.provider
    env = ctx.auth.env_id
    streams = ctx.req.stream and Custom.streams?(env, p)
    # the cap before the body is decoded into the ctx: bodies up to max_body_bytes are accepted
    case inline(ctx.req.raw) do
      :ok -> custom_request(conn, ctx, n, streams)
      {:error, e} -> fail(conn, ctx, e, n)
    end
  end

  defp custom_request(conn, ctx, n, streams) do
    p = ctx.target.provider
    env = ctx.auth.env_id
    # without convertStream the upstream call is non-streamed and the client stream is synthesized
    base = Custom.ctx(p, %{ctx.attempt | n: n, stream: streams}, ctx.req.raw, env)
    # convertStream gets the client body on its first call only (a stream makes ~40 calls/s)
    later = put_in(base, ["request", "body"], nil)
    ctx = Map.put(ctx, :custom, %{base: base, later: later, streams: streams})

    case Custom.request(env, p, base, ctx.rid) do
      {:ok, upstream} -> custom_open(conn, ctx, upstream, n)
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

  # post guardrails run on the converted client-format body, before a synthesized stream is built from it
  defp custom_send(conn, ctx, r, n, out, {t_sent, t_done}) do
    # no usage from the script: the converted client-format body's own usage, else an estimate
    {u, finish} = Usage.extract(ctx.req.format, out.body)
    usage = out.usage || Usage.normalize(ctx.req.format, u)
    billed = usage || estimated(nil, ctx, byte_size(out.body))

    fields =
      Map.merge(
        %{
          status: if(out.status < 400, do: :ok, else: :upstream_error),
          http_status: out.status,
          usage: billed,
          usage_estimated: usage == nil,
          finish_reason: finish,
          response: out.body,
          response_kind: :json,
          upstream_us: t_done - t_sent
        },
        Cost.compute(billed, ctx.prices, ctx.req.format)
      )

    case Guardrails.post(ctx.guard.post, ctx.req.format, out.body, ctx.guard.back, guard_ctx(ctx)) do
      {:ok, body, flags} ->
        fields = Map.put(fields, :guardrail_flags, ctx.guard.flags ++ flags)
        custom_respond(conn, ctx, r, n, %{out | body: body}, t_sent, t_done, fields)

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

  # the custom provider script's answer (an admin-written script) in its own content type: an API answer, not a page
  # sobelow_skip ["XSS.SendResp"]
  defp custom_respond(conn, ctx, r, n, out, t_sent, t_done, fields) do
    synth = ctx.req.stream and out.status in 200..299
    conn = ket_headers(conn, ctx, r.headers, n)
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
    emit(ctx, n, fields, now_us(), overhead)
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
      |> ket_headers(ctx, r.headers, n)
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

    fields = stream_fields(status, acc, ctx, r)

    emit(
      ctx,
      n,
      Map.merge(fields, Cost.compute(fields.usage, ctx.prices, ctx.req.format)),
      now_us(),
      overhead
    )

    acc.conn
  end

  # upstream `text/event-stream` is parsed into events, anything else goes to the script as raw lines
  defp stream_acc(conn, r) do
    sse = String.contains?(content_type(r.headers, ""), "text/event-stream")

    %{
      conn: conn,
      gone_at: nil,
      action: nil,
      hold: false,
      sse: sse,
      tail: "",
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
    # an unterminated last event or line (servers that close right after it) still reaches the script
    acc = add(%{acc | tail: ""}, Custom.rest(acc.sse, acc.tail), "")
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

  defp buffer(acc, bin) do
    {events, tail} =
      if acc.sse, do: Custom.sse(acc.tail, bin), else: Custom.lines(acc.tail, bin)

    if byte_size(tail) > Custom.max_inline(),
      do: {:error, Error.new(:upstream_error, "an upstream stream event or line is over 1 MB")},
      else: {:ok, add(%{acc | tail: tail}, events, bin)}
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
           if(acc.flushed_at, do: ctx.custom.later, else: ctx.custom.base),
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

  # --- speech (04 §24.5) ------------------------------------------------------------------------------------------

  # Google WAV comes unary: decoded and sent whole; the output seconds are measured from its header
  # the audio bytes go out with the provider's audio content type: not a page
  # sobelow_skip ["XSS.SendResp"]
  defp speech(conn, %{attempt: %{format: :gm_tts, stream: false}} = ctx, r, n, t_sent) do
    case Relay.read_body(r, ctx.cfg.max_response_bytes, ctx.cfg.ttfb_timeout_ms) do
      {:ok, body} ->
        case Adapter.speech_response(:gm_tts, body) do
          {:ok, audio, mime, raw_usage} ->
            conn =
              conn
              |> ket_headers(ctx, r.headers, n)
              |> server_timing(t_sent - ctx.t0)
              |> put_resp_header("content-type", mime)
              |> send_resp(200, audio)

            measured = Audio.duration(audio)
            secs = measured || Audio.estimate_seconds("wav", byte_size(audio))
            {usage, est} = speech_usage(ctx, raw_usage, secs)

            emit(
              ctx,
              n,
              Map.merge(
                %{
                  status: :ok,
                  http_status: 200,
                  usage: usage,
                  usage_estimated: est or measured == nil
                },
                Cost.compute(usage, ctx.prices, ctx.egress)
              ),
              now_us(),
              t_sent - ctx.t0
            )

            conn

          :error ->
            fail(conn, ctx, Error.new(:upstream_error, "the provider answered no audio"), n)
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

  # the relay of §3.3 without an SSE scanner: bytes go out as they come (Google PCM decoded from its SSE events),
  # no keepalive bytes (they would corrupt the audio), and a client abort always cancels (no drain for TTS)
  defp speech(conn, ctx, r, n, t_sent) do
    t_head = now_us()
    gm = ctx.attempt.format == :gm_tts
    fmt = ctx.req.body["response_format"] || "mp3"
    sse = ctx.req.body["stream_format"] == "sse"

    conn =
      conn
      |> ket_headers(ctx, r.headers, n)
      |> put_resp_header("content-type", speech_ctype(gm, sse, fmt, r.headers))
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("x-accel-buffering", "no")
      |> server_timing(t_sent - ctx.t0 + (now_us() - t_head))
      |> send_chunked(r.status)

    overhead = t_sent - ctx.t0 + (now_us() - t_head)

    acc = %{
      conn: conn,
      bytes: 0,
      first_at: nil,
      gm: if(gm, do: ""),
      tail: "",
      usage: nil,
      action: nil
    }

    result =
      Relay.stream(r, acc, &speech_relay(&1, &2, sse),
        keepalive_ms: ctx.cfg.keepalive_ms,
        idle_ms: ctx.cfg.idle_timeout_ms
      )

    # shortcut: raw audio has no error frame, so a mid-stream failure ends the response early and only the
    # request row says upstream_error; a trailer-based signal would need HTTP/2 trailers end to end
    {status, acc} = speech_result(result)
    secs = Audio.estimate_seconds(if(gm, do: "pcm", else: fmt), speech_audio_bytes(acc, sse))
    {usage, _} = speech_usage(ctx, speech_raw_usage(acc, sse), secs)

    emit(
      ctx,
      n,
      Map.merge(
        %{
          status: status,
          http_status: r.status,
          abort_action: acc.action,
          usage: usage,
          usage_estimated: true,
          first_token_at: acc.first_at
        },
        Cost.compute(usage, ctx.prices, ctx.egress)
      ),
      now_us(),
      overhead
    )

    acc.conn
  end

  defp speech_ctype(true, _sse, _fmt, _headers), do: "audio/l16; rate=24000; channels=1"
  defp speech_ctype(_gm, true, _fmt, headers), do: content_type(headers, "text/event-stream")
  defp speech_ctype(_gm, _sse, fmt, headers), do: content_type(headers, speech_mime(fmt))

  defp speech_result({:ok, acc}), do: {:ok, flush_gm(acc)}
  defp speech_result({:halted, acc}), do: {:client_aborted, acc}
  defp speech_result({:error, _reason, acc}), do: {:upstream_error, acc}

  defp speech_raw_usage(%{usage: u}, _sse) when u not in [nil, false], do: u
  defp speech_raw_usage(acc, true), do: elem(Usage.extract(:oa_speech, acc.tail), 0)
  defp speech_raw_usage(_acc, _sse), do: nil

  # SSE carries base64 audio inside JSON events: about 3/4 of the bytes are audio
  defp speech_audio_bytes(acc, true), do: div(acc.bytes * 3, 4)
  defp speech_audio_bytes(acc, _sse), do: acc.bytes

  # a last Google SSE frame the upstream closed without a blank line after it
  defp flush_gm(%{gm: buf} = acc) when is_binary(buf) and buf != "",
    do: {:data, "\n\n"} |> speech_relay(acc, false) |> elem(1)

  defp flush_gm(acc), do: acc

  # shortcut: nothing is written on ping (it would corrupt the audio), so a client abort during a silent upstream
  # stretch is noticed at the next chunk or the idle timeout; probing the socket needs Bandit transport access
  defp speech_relay(:ping, acc, _sse), do: {:cont, acc}

  defp speech_relay({:data, bin}, %{gm: nil} = acc, sse) do
    acc = if sse, do: %{acc | tail: keep_tail(acc.tail, bin)}, else: acc
    speech_write(acc, [bin], byte_size(bin))
  end

  defp speech_relay({:data, bin}, acc, _sse) do
    {buf, chunks, usage} = Adapter.speech_stream_feed(:gm_tts, acc.gm, bin)
    acc = %{acc | gm: buf, usage: usage || acc.usage}
    speech_write(acc, chunks, Enum.reduce(chunks, 0, &(byte_size(&1) + &2)))
  end

  defp speech_write(acc, _chunks, 0), do: {:cont, acc}

  defp speech_write(acc, chunks, size) do
    acc = %{acc | bytes: acc.bytes + size, first_at: acc.first_at || now_us()}

    Enum.reduce_while(chunks, {:cont, acc}, fn data, {:cont, acc} ->
      case chunk(acc.conn, data) do
        {:ok, conn} -> {:cont, {:cont, %{acc | conn: conn}}}
        {:error, _} -> {:halt, {:halt, %{acc | action: :cancel}}}
      end
    end)
  end

  # the last 8 KiB of an SSE speech stream, where `speech.audio.done` carries the usage
  defp keep_tail(tail, bin) do
    t = tail <> bin
    if byte_size(t) > 8192, do: binary_part(t, byte_size(t) - 8192, 8192), else: t
  end

  # input characters from the request, output seconds as measured or estimated, tokens from the provider or (when
  # the catalog row bills tokens) the input estimate; `{usage, tokens_estimated?}`
  defp speech_usage(ctx, raw_usage, secs) do
    u = Usage.normalize(:oa_speech, raw_usage || %{})
    tokens? = ctx.entry != nil and ctx.entry.data["billing"] == "tokens"
    est_in = tokens? and u.input == 0

    # token-billed speech is mostly audio output tokens: estimated from the seconds when not reported
    est_out = tokens? and u.output == 0

    u = %{
      u
      | input_chars: Map.get(ctx.req.est_units, :input_chars, 0),
        audio_seconds_out: secs,
        input: if(est_in, do: ctx.req.est_input_tokens, else: u.input),
        output: if(est_out, do: round(secs * @audio_tokens_per_second), else: u.output)
    }

    {u, est_in or est_out}
  end

  defp speech_mime("opus"), do: "audio/ogg"
  defp speech_mime("aac"), do: "audio/aac"
  defp speech_mime("flac"), do: "audio/flac"
  defp speech_mime("wav"), do: "audio/wav"
  defp speech_mime("pcm"), do: "audio/pcm"
  defp speech_mime(_mp3), do: "audio/mpeg"

  # --- headers and telemetry --------------------------------------------------------------------------------------

  defp ket_headers(conn, ctx, up_headers, n) do
    conn =
      conn
      |> put_resp_header("ket-model", model_name(ctx) || "")
      |> put_resp_header("ket-provider", ctx.target.provider.id)
      |> put_resp_header("ket-upstream-model", ctx.target.upstream_model)
      |> put_resp_header("ket-attempts", Integer.to_string(n))
      |> put_resp_header("ket-route-reason", route_reason(ctx))
      |> notes(ctx.notes)
      |> prepend_resp_headers(Enum.map(Map.get(ctx, :warnings, []), &{"ket-warning", &1}))
      |> cache_headers(ctx.cache)
      |> semantic_headers(Map.get(ctx, :semantic))
      |> conversation_headers(ctx)
      |> list_header("ket-transforms", Map.get(ctx, :transforms_applied, []))

    Enum.reduce(up_headers, conn, fn {k, v}, conn ->
      case upstream_header(k) do
        nil -> conn
        name -> put_resp_header(conn, name, v)
      end
    end)
  end

  # the name the client asked for: a managed prompt ref, else the serving alias slug or the model as routed
  defp model_name(%{prompt_version_id: id} = ctx) when id != nil, do: ctx.requested
  defp model_name(ctx), do: ctx.target[:alias] || ctx.plan.model || ctx.requested

  # the planned reason, `fallback` once another target than the planned first one serves
  defp route_reason(ctx), do: if(fallback?(ctx), do: "fallback", else: ctx.route_reason)

  defp conversation_headers(conn, %{plan: %{conversation: %{id: id}}}),
    do: put_resp_header(conn, "ket-conversation-id", id)

  defp conversation_headers(conn, _ctx), do: conn

  # the row joins ai_conversations by the derived cnv_ id, and says how the conversation was identified
  defp conv_obs(obs, %{conversation: %{id: id} = conv}),
    do:
      Map.merge(obs, %{conversation_id: id, conv_source: conv[:source], conv_store: conv[:store]})

  defp conv_obs(obs, _plan), do: obs

  # a continuing conversation's previous target (owner item 3i): its history is in that provider's prompt cache
  defp last_target(%{conversation: %{state: "ok", entry: %{last_target: {_, _} = t}}}), do: t
  defp last_target(_plan), do: nil

  defp fallback?(ctx),
    do:
      {ctx.target.provider.id, ctx.target.upstream_model} !=
        {ctx.first.provider.id, ctx.first.upstream_model}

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
      do: prepend_resp_headers(conn, [{"ket-warning", "response cache: " <> c.warning}]),
      else: conn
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
    trace_vars(ctx, n, fields)
    # a whole answer is out once its response started: observing is post-response work (13 §15.1)
    if KetWeb.RequestId.response_started?(), do: Ket.Trace.phase(:post_response)
    Ket.Trace.span("ai.observe", fn -> do_emit(ctx, n, fields, t_end, overhead_us) end)
  end

  # the 13 §16.2 `ai.*` variables of the request's trace
  defp trace_vars(ctx, n, fields) do
    u = if is_map(fields[:usage]), do: fields[:usage], else: %{}

    Ket.Trace.vars(%{
      "ai.model" => ctx.requested,
      "ai.alias" => ctx.plan[:model],
      "ai.provider" => ctx.target.provider.slug,
      "ai.upstream_model" => ctx.target.upstream_model,
      "ai.cache" => cache_var(cache_status(ctx)),
      "ai.attempts" => n,
      "ai.input_tokens" => u[:input],
      "ai.output_tokens" => u[:output],
      "ai.cost_micros" => fields[:cost_micros],
      "ai.ttft_ms" => fields[:first_token_at] && div(fields[:first_token_at] - ctx.t0, 1000)
    })
  rescue
    # the variables are best effort: a ctx without a target (an early failure) names fewer
    _ -> :ok
  end

  defp cache_var(:none), do: "bypass"
  defp cache_var(s), do: Atom.to_string(s)

  defp do_emit(ctx, n, fields, t_end, overhead_us) do
    Budgets.settle(ctx.adm, Observe.tokens(fields[:usage]))
    conv = ctx.plan[:conversation]

    # 04 §13.3: what this request says about the conversation's previous assistant message (numbers only)
    follow = conv && followup(ctx.req, conv)
    ttft = ttft(fields[:first_token_at], ctx.t0)

    :telemetry.execute(
      [:ket, :ai, :request],
      %{duration_us: t_end - ctx.t0, overhead_us: overhead_us, ttft_us: ttft},
      ctx
      |> request_meta(n)
      |> Map.merge(feature_meta(ctx))
      |> Map.merge(plan_meta(ctx, conv, follow))
      |> Map.merge(Map.drop(fields, [:first_token_at, :response, :response_kind, :upstream_us]))
    )

    observe(ctx, n, fields, t_end, overhead_us, ttft)

    if conv && fields[:status] in [:ok, :client_aborted],
      do: conversation_after(ctx, conv, fields, follow)

    if conv, do: satisfaction(ctx, conv, fields, follow, ttft)

    :ok
  end

  defp ttft(nil, _t0), do: nil
  defp ttft(at, t0), do: at - t0

  # the telemetry metadata of a request; the outcome fields are the defaults `emit/5`'s fields override
  defp request_meta(ctx, n) do
    p = ctx.target.provider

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
      model_kind: ctx.req.kind,
      ingress_format: ctx.req.format,
      egress_format: egress_meta(ctx),
      translated: p.api_type == :custom or ctx.translated,
      stream: ctx.req.stream,
      healed: false,
      attempts: n,
      abort_action: nil,
      usage: nil,
      usage_estimated: false,
      finish_reason: nil,
      error: nil,
      cost_micros: nil,
      uncached_cost_micros: nil,
      cache_savings_micros: nil,
      saved_usage: nil,
      # R-29: a script's inference (KetWeb.AI.ScriptInference) carries its origin, hook and ids in `auth`
      origin: ctx.auth[:origin] || :app,
      purpose: ctx.auth[:purpose],
      script_version: ctx.auth[:script_version],
      invocation_id: ctx.auth[:invocation_id]
    }
  end

  defp egress_meta(%{target: %{provider: %{api_type: :custom}}}), do: :custom
  defp egress_meta(%{req: %{kind: :chat}} = ctx), do: ctx.egress || ctx.req.format
  defp egress_meta(ctx), do: ctx.attempt.format

  defp feature_meta(ctx) do
    notes = ctx.notes || %{dropped: [], clamped: [], warnings: []}
    semantic = ctx[:semantic] || %{}

    %{
      dropped_params: notes.dropped,
      clamped_params: notes.clamped,
      warnings: notes.warnings,
      transforms_applied: Map.get(ctx, :transforms_applied, []),
      plugins: plugin_meta(ctx, :plugins, []),
      web_engine: plugin_meta(ctx, :web_engine, nil),
      search_requests: plugin_meta(ctx, :search_requests, 0),
      search_cost_micros: plugin_meta(ctx, :search_cost_micros, 0),
      files_parsed: plugin_meta(ctx, :files_parsed, 0),
      plugin_usage: if(ctx[:run], do: ctx.run.usage),
      sticky: ctx.sticky.sticky,
      # the owner's rule (04 A8): a provider or model change resets the prompt cache
      cache_reset_reason:
        if(fallback?(ctx),
          do: "fallback",
          else: ctx.plan[:cache_reset] || ctx.sticky.cache_reset_reason
        ),
      cache_status: cache_status(ctx),
      semantic_cache: semantic[:status],
      cache_similarity: semantic[:similarity],
      guardrail_flags: ctx.guard.flags
    }
  end

  defp plan_meta(ctx, conv, follow) do
    plan = ctx.plan

    %{
      prompt_version_id: ctx.prompt_version_id,
      route_reason: route_reason(ctx),
      route_trace: plan.trace,
      variant: Map.get(plan, :variant),
      preset_id: get_in(plan, [:preset, :id]),
      preset_version: get_in(plan, [:preset, :version]),
      guardrails: Map.get(plan, :guardrails, []),
      hook_status: plan.hook_status,
      tags: plan.tags,
      log_mode: plan.log_mode,
      attempt_log: ctx.attempt_log,
      conversation_id: conv && conv.id,
      message_id: ctx.obs.message_id,
      parent_message_id: conv && conv.entry.last_message_id,
      conv_state: conv && conv.state,
      conversation_hook_status: plan[:conversation_hook_status] || "none",
      followup_features: follow && follow.features
    }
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
        model: model_name(ctx),
        alias_id: ctx.target[:alias_id],
        provider_id: p.id,
        provider_slug: p.slug,
        api_type: p.api_type,
        upstream_model: ctx.target.upstream_model,
        route_reason: route_reason(ctx),
        script_log_mode: ctx.plan.log_mode,
        ingress_format: ctx.req.format,
        egress_format: ctx.egress || ctx.req.format,
        translated: ctx.translated,
        stream: ctx.req.stream,
        attempts: n,
        status: fields[:status],
        abort_action: fields[:abort_action],
        error: fields[:error],
        error_message: fields[:error_message],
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
        response_kind: fields[:response_kind],
        origin: ctx.auth[:origin] || :app,
        purpose: ctx.auth[:purpose],
        script_version: ctx.auth[:script_version],
        invocation_id: ctx.auth[:invocation_id]
      })
    )
  rescue
    e ->
      Logger.warning("AI request #{ctx.rid} not recorded: #{Exception.message(e)}")
      with %Capture{} = c <- fields[:response], do: Capture.discard(c)
  end

  # a satisfaction bug must never skip the request row (usage, cost, budgets) emitted below
  defp followup(req, conv) do
    Satisfaction.followup(req, conv)
  rescue
    e ->
      Logger.warning("ket ai satisfaction: follow-up features skipped: #{Exception.message(e)}")
      nil
  end

  # 04 §13.3: the provisional estimate of this message and the window close of the previous one
  defp satisfaction(ctx, conv, fields, follow, ttft_us) do
    if Satisfaction.Writer.running?() do
      env = ctx.auth.env_id
      parent = conv.entry.last_message_id
      texts = follow && follow.texts

      Satisfaction.Writer.observe(%{
        env_id: env,
        message_id: ctx.obs.message_id,
        conversation_id: conv.id,
        parent_message_id: parent,
        user_id: conv.user_id,
        alias_id: ctx.target[:alias_id],
        upstream_model: ctx.target.upstream_model,
        status: fields[:status],
        finish_reason: fields[:finish_reason],
        ttft_ms: ttft_us && div(ttft_us, 1000),
        ewma_ms: Health.ttft_ms(Health.key(env, ctx.target)),
        out_tokens: get_in(fields, [:usage, :output]),
        at: System.os_time(:millisecond),
        followup: follow && follow.features,
        judge_texts:
          if(parent && texts && Satisfaction.Writer.judge?(env, ctx.plan.log_mode), do: texts)
      })
    end
  end

  # 04 §9.2 update path: counters to the owner, then the .background conversation hooks (§9.3)
  defp conversation_after(ctx, conv, fields, follow) do
    t = ctx.target
    usage = fields[:usage] || %{}
    snap = Snapshot.get(ctx.auth.env_id)
    data = with %{data: d} <- Catalog.entry(t.provider, t.upstream_model, snap.overrides), do: d

    {cost, _missing} =
      if is_integer(fields[:cost_micros]),
        do: {fields[:cost_micros], false},
        else: Catalog.cost(data, usage)

    Conversations.record(conv, %{
      usage: usage,
      cost_micros: cost,
      messages: Map.get(conv, :length, 0),
      target: {t.provider.id, t.upstream_model},
      provider: t.provider.slug,
      key_id: ctx.auth.key_id,
      alias_id: t[:alias_id],
      # the verified user (ket-user-token, a bound key) the request row carries too
      user_id:
        ctx.obs.app_user_id && Ket.ID.derive_user(ctx.auth.env_id, :app_user, ctx.obs.app_user_id),
      message_id: ctx.obs.message_id,
      # regenerate vs edit detection on the next request (04 §13.1)
      changes: if(follow, do: follow.changes, else: %{})
    })

    if ctx.plan[:bg_ctx] && fields[:status] == :ok,
      do:
        Conversations.background(conv, ctx.plan.bg_ctx, Map.put(usage, :cost_micros, cost),
          rid: ctx.rid,
          aliases: Map.get(snap, :aliases, %{})
        )
  end

  # before the plugins ran (a parse error), only their ids are known
  defp plugin_meta(%{run: %{meta: m}}, k, _default), do: Map.fetch!(m, k)
  defp plugin_meta(%{plugins: %{ids: ids}}, :plugins, _default), do: ids
  defp plugin_meta(_ctx, _k, default), do: default

  # a semantic hit is a hit; a semantic lookup without an exact cache reports its own result
  defp cache_status(%{semantic: %{status: :hit}}), do: :hit
  defp cache_status(%{cache: %{status: s}}), do: s
  defp cache_status(%{semantic: %{status: s}}) when s in [:miss, :timeout, :error], do: :miss
  defp cache_status(%{semantic: %{status: :bypass}}), do: :bypass
  defp cache_status(_ctx), do: :none

  defp now_us, do: System.monotonic_time(:microsecond)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
