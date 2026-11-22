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

  * Images (04 §24.3, #141): `/ai/v1/images/generations` (`:oa_image`): passthrough to `openai` and `openrouter`,
    translated for `google` (`generateContent` with an image part) and for an `openrouter` provider with
    `image_route: "chat"`; a translated request makes one call per image (`n` capped at 4, sequential; a failed
    later call ends the series and the images so far are returned with a `ket-warning`). `response_format: "url"`
    against a translated target needs media storage (`ai_store_media`), else `unsupported_feature`. With storage on,
    base64 outputs are stored (`Ket.AI.Media`) and `url` answers link to `/ai/v1/outputs/{air_id}/{index}`. Usage:
    `images_out` is the images returned, tokens as reported (else the prompt estimate, flagged); the event carries
    `cost_variant` (`<size>:<quality>`, the `unit_prices.image` key), `outputs` and `media_bytes_out`.

  Every request ends with the telemetry event `[:ket, :ai, :request]` (measurements `duration_us`, `overhead_us`
  (Ket's own time, §3.2), `ttft_us`; metadata ids, `model_kind`, formats, `translated`, `status`, `abort_action`,
  `usage` (with the §24.1 unit fields), `usage_estimated`, `finish_reason`), which the `ai_requests` writer (#79) consumes.

  Settings (`config :ket, Ket.AI`): `keepalive_ms`, `ttfb_timeout_ms` and `idle_timeout_ms` (300 s each),
  `drain_max_ms`, `max_body_bytes`, `max_attempts`. `ket-timeout-ms` lowers the two timeouts for one request.
  shortcut: these are node settings with the alias mapping's retry values on top; per-env values (04 §3.6) and the
  alias `total_timeout_ms` deadline across attempts plug in with #76/#80.
  """
  import Plug.Conn

  alias Ket.AI.{Adapter, Attempt, Audio, Catalog, Formats, Media, Relay, Snapshot, Usage}
  alias Ket.AI.Adapter.Custom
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

    case read_request(conn, format, cfg.max_body_bytes) do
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
        case uploads(params) do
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

  defp prepare(conn, auth, format, raw, opts) do
    with {:ok, req} <- Formats.parse(format, raw, opts),
         snap = Snapshot.get(auth.env_id),
         {:ok, [first | _] = ts} <- Snapshot.resolve(snap, req.model, auth.kind),
         :ok <- kind_ok(first, req.kind),
         {:ok, t, egress, entry} <- pick(ts, req, snap),
         :ok <- documents_ok(req, t, entry),
         :ok <- images_ok(req, egress, snap),
         {:ok, adapter} <- adapter(t.provider),
         :ok <- custom_ok(adapter, format, req),
         {:ok, req, warnings} <- fit(egress, req, lenient?(conn)) do
      body = with_params(req.body, t)

      {:ok,
       %{
         req: req,
         target: t,
         adapter: adapter,
         # a custom provider's script takes every client format (04 §4.4)
         native: egress != nil or adapter == Custom,
         translated: egress != nil and egress != format,
         entry: entry,
         warnings: warnings,
         abort: abort_action(conn, auth, t),
         calls: Adapter.calls(egress, body),
         media: Map.get(snap, :media, Media.defaults()),
         project_id: Map.get(snap, :project_id),
         base_url: base_url(conn),
         attempt: %Attempt{
           format: egress || format,
           upstream_model: t.upstream_model,
           body: body,
           op: req.op,
           forward_provider_prefs: Map.get(t, :forward_provider_prefs, false),
           # Google speech streams only for headerless PCM; WAV comes unary (04 §24.5)
           stream:
             if(egress == :gm_tts, do: req.body["response_format"] == "pcm", else: req.stream),
           client_headers: conn.req_headers,
           # conversations are chat-only (04 §24.1)
           conversation_id: if(req.kind == :chat, do: AI.header(conn, "ket-conversation-id"))
         }
       }}
    end
  end

  # a custom provider's script takes the chat client formats with JSON bodies only (03 §7 `AiClientFormat`)
  defp custom_ok(Custom, format, req) do
    if Custom.client_format?(format) and is_binary(req.raw),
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

  # the upstream formats a kind's ingress can be translated to (04 §24.1)
  @translations %{
    embedding: [:gm_embed],
    image: [:gm_image, :or_image],
    tts: [:gm_tts],
    stt: [:or_stt, :gm_stt]
  }

  defp egress(t, kind, format, entry) do
    fs = Adapter.formats(t.provider, kind, t.upstream_model, entry && entry.data)

    if format in fs,
      do: format,
      else: Enum.find(Map.get(@translations, kind, []), &(&1 in fs))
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

  defp lenient?(conn), do: AI.header(conn, "ket-translation") == "lenient"

  # 04 §24.3: a translated target answers base64 only, so `url` needs stored outputs to link to
  defp images_ok(%{kind: :image, body: %{"response_format" => "url"}}, egress, snap)
       when egress in [:gm_image, :or_image] do
    if Map.get(snap, :media, Media.defaults()).store,
      do: :ok,
      else:
        {:error,
         Error.new(
           :unsupported_feature,
           "response_format url needs media storage (ai_store_media) on this target; use b64_json"
         )}
  end

  defp images_ok(_req, _egress, _snap), do: :ok

  # output links start with the public URL (KET_PUBLIC_URL), else the address the client used
  defp base_url(conn) do
    case Application.get_env(:ket, :boot, [])[:public_url] do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> "#{conn.scheme}://#{conn.host}:#{conn.port}"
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

  defp adapter(%{api_type: :custom}), do: {:ok, Custom}
  defp adapter(p), do: Adapter.module(p)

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

  defp attempt(conn, %{adapter: Custom} = ctx, n), do: custom_attempt(conn, ctx, n)

  defp attempt(conn, ctx, n) do
    p = ctx.target.provider

    case ctx.adapter.build(p, %{ctx.attempt | n: n}, ctx.req.raw) do
      {:ok, upstream} ->
        t_sent = now_us()

        case Relay.open(upstream, ttfb_ms: ctx.cfg.ttfb_timeout_ms) do
          {:ok, %{status: s} = r} when s in 200..299 ->
            cond do
              ctx.req.kind == :tts -> speech(conn, ctx, r, n, t_sent)
              ctx.req.stream -> stream(conn, ctx, r, n, t_sent)
              true -> whole(conn, ctx, r, n, t_sent)
            end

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
        bodies = if ctx.calls > 1, do: [body | more_calls(ctx, n, ctx.calls - 1)], else: body
        t_done = now_us()
        {body, exact, extra} = translate(ctx, bodies)
        {body, image} = images(ctx, body)

        if image && ctx.translated && image.count == 0 do
          fail(conn, ctx, Error.new(:upstream_error, "the provider returned no image"), n)
        else
          {u, finish} =
            cond do
              image -> {image.usage, nil}
              is_map_key(extra, :usage) -> {extra.usage, nil}
              true -> Usage.extract(ctx.req.format, body)
            end

          conn =
            conn
            |> ket_headers(ctx, r, n)
            |> image_warning(ctx, image)
            |> server_timing(t_sent - ctx.t0 + (now_us() - t_done))
            |> put_resp_header(
              "content-type",
              extra[:content_type] || content_type(r.headers, "application/json")
            )
            |> send_resp(r.status, body)

          {usage, est} = settle(ctx, Usage.normalize(ctx.req.format, u), image)

          emit(
            ctx,
            n,
            Map.merge(
              %{
                status: :ok,
                http_status: r.status,
                usage: usage,
                usage_estimated: est or not exact,
                finish_reason: finish
              },
              image_fields(ctx, image)
            ),
            now_us(),
            t_sent - ctx.t0 + (now_us() - t_done)
          )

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

  # a translated answer in the client's shape (Google embeddings, 04 §24.2); `exact` is false when its usage is Ket's
  defp translate(%{translated: true} = ctx, body),
    do:
      Adapter.translate_response(ctx.attempt.format, body, %{
        model: ctx.target.upstream_model,
        est_input_tokens: ctx.req.est_input_tokens,
        body: ctx.attempt.body
      })

  defp translate(_ctx, body), do: {body, true, %{}}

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

  defp image_warning(conn, %{req: %{items: n}}, %{count: c}) when c < n,
    do: put_resp_header(conn, "ket-warning", "images: #{c} of #{n} generated")

  defp image_warning(conn, _ctx, _image), do: conn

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

  # no usage, or a rerank answer without search units or tokens: Ket's estimate (04 §24.1), flagged
  # (rerank is billed in search units, so no token estimate there)
  defp settle(%{req: %{kind: :rerank}} = ctx, nil),
    do: {Map.merge(Usage.normalize(:rerank, %{}), ctx.req.est_units), true}

  defp settle(%{req: %{kind: :rerank}} = ctx, %{search_units: 0, input: 0} = u),
    do: {Map.merge(u, ctx.req.est_units), true}

  # transcription: audio seconds from the provider, else the container header; flagged only when the provider
  # reported nothing billable (no seconds, tokens or cost)
  defp settle(%{req: %{kind: :stt}} = ctx, u) do
    u = u || Usage.normalize(ctx.req.format, %{})
    header = Map.get(ctx.req.est_units, :audio_seconds_in, 0)

    cond do
      u.audio_seconds_in > 0 ->
        {u, false}

      u.input + u.output > 0 or u.upstream_cost_micros != nil ->
        {%{u | audio_seconds_in: header}, false}

      true ->
        {%{u | audio_seconds_in: header}, true}
    end
  end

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

  # --- speech (04 §24.5) ------------------------------------------------------------------------------------------

  # Google WAV comes unary: decoded and sent whole; the output seconds are measured from its header
  defp speech(conn, %{attempt: %{format: :gm_tts, stream: false}} = ctx, r, n, t_sent) do
    case Relay.read_body(r, ctx.cfg.max_body_bytes, ctx.cfg.ttfb_timeout_ms) do
      {:ok, body} ->
        case Adapter.speech_response(:gm_tts, body) do
          {:ok, audio, mime, raw_usage} ->
            conn =
              conn
              |> ket_headers(ctx, r, n)
              |> server_timing(t_sent - ctx.t0)
              |> put_resp_header("content-type", mime)
              |> send_resp(200, audio)

            measured = Audio.duration(audio)
            secs = measured || Audio.estimate_seconds("wav", byte_size(audio))
            {usage, est} = speech_usage(ctx, raw_usage, secs)

            emit(
              ctx,
              n,
              %{
                status: :ok,
                http_status: 200,
                usage: usage,
                usage_estimated: est or measured == nil
              },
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

    ctype =
      cond do
        gm -> "audio/l16; rate=24000; channels=1"
        sse -> content_type(r.headers, "text/event-stream")
        true -> content_type(r.headers, speech_mime(fmt))
      end

    conn =
      conn
      |> ket_headers(ctx, r, n)
      |> put_resp_header("content-type", ctype)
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
    {status, acc} =
      case result do
        {:ok, acc} -> {:ok, acc}
        {:halted, acc} -> {:client_aborted, acc}
        {:error, _reason, acc} -> {:upstream_error, acc}
      end

    raw_usage =
      cond do
        acc.usage -> acc.usage
        sse -> elem(Usage.extract(:oa_speech, acc.tail), 0)
        true -> nil
      end

    # SSE carries base64 audio inside JSON events: about 3/4 of the bytes are audio
    audio_bytes = if sse, do: div(acc.bytes * 3, 4), else: acc.bytes
    secs = Audio.estimate_seconds(if(gm, do: "pcm", else: fmt), audio_bytes)
    {usage, _} = speech_usage(ctx, raw_usage, secs)

    emit(
      ctx,
      n,
      %{
        status: status,
        http_status: r.status,
        abort_action: acc.action,
        usage: usage,
        usage_estimated: true,
        first_token_at: acc.first_at
      },
      now_us(),
      overhead
    )

    acc.conn
  end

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
    billing = ctx.entry && ctx.entry.data["billing"]
    est = billing == "tokens" and u.input == 0

    u = %{
      u
      | input_chars: Map.get(ctx.req.est_units, :input_chars, 0),
        audio_seconds_out: secs,
        input: if(est, do: ctx.req.est_input_tokens, else: u.input)
    }

    {u, est}
  end

  defp speech_mime("opus"), do: "audio/ogg"
  defp speech_mime("aac"), do: "audio/aac"
  defp speech_mime("flac"), do: "audio/flac"
  defp speech_mime("wav"), do: "audio/wav"
  defp speech_mime("pcm"), do: "audio/pcm"
  defp speech_mime(_mp3), do: "audio/mpeg"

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

  defp stream_status(%{error: %Error{}}), do: :error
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

        if out.events == 0, do: {:cont, acc}, else: write_frames(acc, out.frames, ctx)

      {:error, e} ->
        {:halt, script_fail(acc, ctx, e)}
    end
  end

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
      |> put_resp_header("ket-model", ctx.target[:alias] || ctx.req.model || "")
      |> put_resp_header("ket-provider", ctx.target.provider.id)
      |> put_resp_header("ket-upstream-model", ctx.target.upstream_model)
      |> put_resp_header("ket-attempts", Integer.to_string(n))
      |> put_resp_header("ket-route-reason", to_string(ctx.target[:route_reason] || :direct))
      |> prepend_resp_headers(Enum.map(Map.get(ctx, :warnings, []), &{"ket-warning", &1}))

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
          model: ctx.target[:alias] || ctx.req.model,
          alias_id: ctx.target[:alias_id],
          provider_id: p.id,
          api_type: p.api_type,
          upstream_model: ctx.target.upstream_model,
          model_kind: ctx.req.kind,
          ingress_format: ctx.req.format,
          egress_format: if(custom, do: :custom, else: ctx.attempt.format),
          translated: custom or ctx.translated,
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
