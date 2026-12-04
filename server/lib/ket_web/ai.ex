defmodule KetWeb.AI do
  @moduledoc """
  The `/ai/` routes (04 §2.1) behind `KetWeb.PathDispatch` (the `ai` role). Chat ingress in every native shape:

    * `POST /ai/v1/chat/completions` (OpenAI Chat), `POST /ai/v1/responses` (OpenAI Responses, stateless subset)
    * `POST /ai/v1/messages` and `/ai/v1/messages/count_tokens` (Anthropic Messages)
    * `POST /ai/v1beta/models/{model}:generateContent`, `:streamGenerateContent?alt=sse` and `:countTokens`
      (Gemini; `/ai/v1/models/...` is the same route, §2 Risks)
    * `POST /ai/v1/embeddings` (OpenAI embeddings) and `POST /ai/v1/rerank` (Cohere/OpenRouter rerank), kinds
      `embedding` and `rerank` (04 §24.2)
    * `POST /ai/v1/images/generations` (OpenAI images, kind `image`, 04 §24.3) and
      `GET /ai/v1/outputs/{air_id}/{index}`: a stored output (`Ket.AI.Media`, §24.8) for an `sk` key of the
      environment or the `vk` key that made the request
    * `POST /ai/v1/audio/speech` (OpenAI speech, kind `tts`) and `POST /ai/v1/audio/transcriptions` (OpenAI
      multipart or OpenRouter JSON, kind `stt`) (04 §24.5, §24.6)
    * `POST /ai/v1/decisions` (OpenRouter Decisions), kind `decision` (04 §24.7)
    * `POST /ai/v1/videos` (kind `video`, 04 §24.4): an async job; `GET /ai/v1/videos` (the key's jobs, newest
      first), `GET /ai/v1/videos/{id}`, `GET /ai/v1/videos/{id}/content?index=0` and `DELETE /ai/v1/videos/{id}`
      are `KetWeb.AI.Videos`
    * **[added]** (04 §25.6, #166) `POST /ai/v1/images/edits` and `/ai/v1/images/variations` (multipart, kind
      `image`), `POST /ai/v1/audio/translations` (kind `stt`), `POST /ai/v1beta/interactions` (Gemini Interactions,
      chat), the Files API `/ai/v1/files` and the Batch API `/ai/v1/batches` (`KetWeb.AI.Batches`)
    * `GET /ai/v1/models`: the aliases mapped in the environment, then the `<slug>/<model>` names with direct
      access on that the key may use
    * `GET /ai/v1/prompts/<slug>?label=<label>` (default `production`): the labelled prompt version
      (04 §15.1, what `ket.ai.prompts.get` reads) with `ETag` = the version id; `If-None-Match` gets `304`. A basic
      prompt also has `type: "basic"` and `content`; a vk reads it only when its allowed models list
      `ket/prompt:<slug>`
    * `GET /ai/v1/realtime?model=…` (WebSocket, OpenAI Realtime or Gemini Live by the target) and
      `GET /ai/ws/google.ai.generativelanguage.<v1beta|v1alpha>.GenerativeService.BidiGenerateContent` (Gemini Live,
      the model in the `setup` message): realtime sessions (04 §25.7), `KetWeb.AI.Realtime`
    * `GET /ai/v1/models/{model}/endpoints` (the model may contain slashes) and `GET /ai/v1/generation?id=air_…`:
      endpoint stats and one request's generation stats in OpenRouter's shapes (`Ket.AI.Endpoints`, 04 §25.4). A
      `vk` key reads only its own requests' generations; an unknown or not yet written id is `404`.

  Auth (§2.1): the key arrives as `Authorization: Bearer`, `x-api-key` (Anthropic SDK), `x-goog-api-key` or `?key=`
  (Google SDK), and on WebSocket upgrades the `openai-insecure-api-key.<key>` subprotocol (browsers). `ket_sk_` and
  `ket_vk_` are accepted, `ket_pk_` gets `403 forbidden`. A `ket_vk_` request with an `Origin` header must come from
  one of the key's `allowed_origins` (04 §10.4), else `403`. Every response carries
  `ket-request-id: air_…`; errors use the ingress format's envelope (§2.4). The proxying is `KetWeb.AI.Proxy`.
  """
  import Plug.Conn

  alias Ket.AI.{Budgets, Catalog, Endpoints, Formats, Media, Prompts, Snapshot, Text}
  alias Ket.AI.Observe.Read
  alias Ket.{Error, Keys}
  alias KetWeb.AI.{Batches, Proxy, Realtime, Videos}

  @allow_headers "authorization, content-type, x-api-key, x-goog-api-key, anthropic-version, anthropic-beta, " <>
                   "ket-user-id, ket-anonymous-id, ket-session-id, ket-user-token, ket-conversation-id, " <>
                   "ket-message-id, ket-client, ket-properties, ket-trace-id, ket-parent-id, ket-log, ket-cache, " <>
                   "ket-translation, ket-timeout-ms, ket-consent, x-ket-consent, x-session-id, ket-on-client-abort, " <>
                   "if-none-match, ket-app, http-referer, x-title, range, ket-cache-key, ket-store-conversation, " <>
                   "x-request-id, traceparent, tracestate, ket-trace"
  @expose_headers "ket-request-id, ket-message-id, ket-model, ket-provider, ket-upstream-model, ket-attempts, " <>
                    "ket-route-reason, ket-estimated, ket-cache, ket-warning, ket-healed, x-ket-dropped-params, x-ket-clamped-params, " <>
                    "ket-conversation-id, x-request-id, traceresponse, " <>
                    "retry-after, server-timing, etag, ratelimit-limit, ratelimit-remaining, ratelimit-reset, " <>
                    "content-range, accept-ranges"

  @doc "Serves one `/ai/…` request."
  @spec call(Plug.Conn.t()) :: Plug.Conn.t()
  def call(conn) do
    # the request's `req_` value with the `air` prefix (13 §12.1)
    rid = KetWeb.RequestId.ai_id(conn)
    conn = conn |> fetch_query_params() |> cors() |> put_resp_header("ket-request-id", rid)

    dispatch(route(conn.method, conn.path_info, conn.query_params), conn, rid)
  end

  defp dispatch(:preflight, conn, _rid), do: send_resp(conn, 204, "")
  defp dispatch(:models, conn, rid), do: with_auth(conn, :oa_chat, rid, &models/2)

  defp dispatch({:prompt, slug}, conn, rid),
    do: with_auth(conn, :oa_chat, rid, &prompt(&1, &2, slug, rid))

  defp dispatch({:output, id, index}, conn, rid),
    do: with_auth(conn, :oa_image, rid, &output(&1, &2, id, index, rid))

  defp dispatch({:endpoints, model}, conn, rid),
    do: with_auth(conn, :oa_chat, rid, &endpoints(&1, &2, model, rid))

  defp dispatch({:generation, id}, conn, rid),
    do: with_auth(conn, :oa_chat, rid, &generation(&1, &2, id, rid))

  defp dispatch({:video, action, id}, conn, rid),
    do: with_auth(conn, :oa_video, rid, &Videos.call(&1, &2, action, id, rid))

  defp dispatch({:files, action}, conn, rid),
    do: with_auth(conn, :oa_chat, rid, &Batches.call(&1, &2, action, rid))

  defp dispatch({:proxy, format, opts}, conn, rid),
    do: with_auth(conn, format, rid, &Proxy.call(&1, &2, format, opts, rid))

  defp dispatch({:realtime, format, version}, conn, rid) do
    err = if format == :gm_live, do: :gm_gen, else: :oa_chat
    with_auth(conn, err, rid, &Realtime.upgrade(&1, &2, format, version, rid))
  end

  defp dispatch({:error, format, e}, conn, rid), do: error(conn, format, e, rid)

  defp route("OPTIONS", _path, _q), do: :preflight
  defp route("POST", ["ai", "v1", "chat", "completions"], _q), do: {:proxy, :oa_chat, []}
  defp route("POST", ["ai", "v1", "responses"], _q), do: {:proxy, :oa_resp, []}
  defp route("POST", ["ai", "v1", "messages"], _q), do: {:proxy, :an_msg, []}
  defp route("POST", ["ai", "v1", "embeddings"], _q), do: {:proxy, :oa_embed, []}
  defp route("POST", ["ai", "v1", "rerank"], _q), do: {:proxy, :rerank, []}
  defp route("POST", ["ai", "v1", "images", "generations"], _q), do: {:proxy, :oa_image, []}
  defp route("GET", ["ai", "v1", "outputs", id, index], _q), do: {:output, id, index}
  defp route("POST", ["ai", "v1", "audio", "speech"], _q), do: {:proxy, :oa_speech, []}

  defp route("POST", ["ai", "v1", "images", "edits"], _q), do: {:proxy, :oa_image, [op: :edit]}

  defp route("POST", ["ai", "v1", "images", "variations"], _q),
    do: {:proxy, :oa_image, [op: :variation]}

  defp route("POST", ["ai", "v1", "audio", "translations"], _q),
    do: {:proxy, :oa_transcribe, [op: :translate]}

  defp route("POST", ["ai", v, "interactions"], _q) when v in ["v1beta", "v1"],
    do: {:proxy, :gm_int, []}

  defp route("POST", ["ai", "v1", "files"], _q), do: {:files, :file_create}
  defp route("GET", ["ai", "v1", "files"], _q), do: {:files, :file_list}
  defp route("GET", ["ai", "v1", "files", id], _q), do: {:files, {:file_get, id}}
  defp route("GET", ["ai", "v1", "files", id, "content"], _q), do: {:files, {:file_content, id}}
  defp route("DELETE", ["ai", "v1", "files", id], _q), do: {:files, {:file_delete, id}}
  defp route("POST", ["ai", "v1", "batches"], _q), do: {:files, :batch_create}
  defp route("GET", ["ai", "v1", "batches"], _q), do: {:files, :batch_list}
  defp route("GET", ["ai", "v1", "batches", id], _q), do: {:files, {:batch_get, id}}

  defp route("POST", ["ai", "v1", "batches", id, "cancel"], _q),
    do: {:files, {:batch_cancel, id}}

  defp route("POST", ["ai", "v1", "audio", "transcriptions"], _q),
    do: {:proxy, :oa_transcribe, []}

  defp route("POST", ["ai", "v1", "decisions"], _q), do: {:proxy, :or_decision, []}
  defp route("POST", ["ai", "v1", "videos"], _q), do: {:proxy, :oa_video, []}
  defp route("GET", ["ai", "v1", "videos"], _q), do: {:video, :list, nil}
  defp route("GET", ["ai", "v1", "videos", id], _q), do: {:video, :get, id}
  defp route("DELETE", ["ai", "v1", "videos", id], _q), do: {:video, :delete, id}
  defp route("GET", ["ai", "v1", "videos", id, "content"], _q), do: {:video, :content, id}

  defp route("POST", ["ai", "v1", "messages", "count_tokens"], _q),
    do: {:proxy, :an_msg, [op: :count_tokens]}

  defp route("GET", ["ai", "v1", "models"], _q), do: :models
  defp route("GET", ["ai", "v1", "prompts", slug], _q), do: {:prompt, URI.decode(slug)}
  defp route("GET", ["ai", "v1", "realtime"], _q), do: {:realtime, nil, nil}
  defp route("GET", ["ai", "v1", "generation"], q), do: {:generation, q["id"]}

  defp route("GET", ["ai", "v1", "models" | rest], _q) when length(rest) >= 2 do
    case Enum.split(rest, -1) do
      {model, ["endpoints"]} -> {:endpoints, Enum.map_join(model, "/", &URI.decode/1)}
      _ -> {:error, :oa_chat, Error.new(:not_found, "no such route")}
    end
  end

  defp route("GET", ["ai", "ws", "google.ai.generativelanguage." <> rest], _q) do
    case String.split(rest, ".", parts: 2) do
      [v, "GenerativeService.BidiGenerateContent"] when v in ["v1beta", "v1alpha"] ->
        {:realtime, :gm_live, v}

      _ ->
        {:error, :gm_gen, Error.new(:not_found, "no such route")}
    end
  end

  defp route("POST", ["ai", v, "models" | rest], q) when v in ["v1beta", "v1"] and rest != [],
    do: gemini(Enum.map_join(rest, "/", &URI.decode/1), q)

  defp route(_method, _path, _q), do: {:error, :oa_chat, Error.new(:not_found, "no such route")}

  # `<model, which may contain slashes>:<action>`
  defp gemini(path, q) do
    case :binary.matches(path, ":") do
      [] ->
        {:error, :gm_gen, Error.new(:not_found, "no such route")}

      matches ->
        {at, 1} = List.last(matches)
        model = binary_part(path, 0, at)
        action = binary_part(path, at + 1, byte_size(path) - at - 1)
        gemini_action(model, action, q)
    end
  end

  defp gemini_action(model, "generateContent", _q),
    do: {:proxy, :gm_gen, model: model, stream: false}

  defp gemini_action(model, "streamGenerateContent", %{"alt" => "sse"}),
    do: {:proxy, :gm_gen, model: model, stream: true}

  defp gemini_action(_model, "streamGenerateContent", _q),
    do:
      {:error, :gm_gen,
       Error.new(
         :unsupported_feature,
         "only alt=sse streaming is supported (JSON-array streams are not)"
       )}

  defp gemini_action(model, "countTokens", _q),
    do: {:proxy, :gm_gen, model: model, op: :count_tokens}

  defp gemini_action(_model, _action, _q),
    do: {:error, :gm_gen, Error.new(:not_found, "no such route")}

  # 13 §15.1: `ai.auth` (key and vk origin), then the handler as `ai.handle`, linked to its AI request record
  defp with_auth(conn, format, rid, fun) do
    with {:ok, auth} <- Ket.Trace.span("ai.auth", fn -> authenticate(conn) end),
         {:ok, conn, auth} <- browser(conn, auth) do
      Ket.Trace.span("ai.handle", fn ->
        Ket.Trace.link("ai_request", rid)
        fun.(conn, auth)
      end)
    else
      {:error, e} -> error(conn, format, e, rid)
    end
  end

  # 04 §10.4: a vk answers browsers only from its allowed_origins (then CORS names the origin, not `*`)
  defp browser(conn, %{kind: :vk} = auth) do
    vk = Budgets.vk(Snapshot.get(auth.env_id), auth.key_id)
    auth = Map.put(auth, :vk, vk)

    case header(conn, "origin") do
      nil ->
        {:ok, conn, auth}

      origin ->
        if Budgets.origin_allowed?(vk, origin),
          do:
            {:ok,
             conn
             |> put_resp_header("access-control-allow-origin", origin)
             |> put_resp_header("vary", "origin"), auth},
          else:
            {:error,
             Error.new(:forbidden, "this key does not accept browser requests from #{origin}")}
    end
  end

  defp browser(conn, auth), do: {:ok, conn, auth}

  defp authenticate(conn) do
    token =
      bearer(conn) || header(conn, "x-api-key") || header(conn, "x-goog-api-key") ||
        conn.query_params["key"] || subprotocol_key(conn)

    case Keys.authenticate(token) do
      {:ok, %{key_kind: kind, env_ids: [env_id]} = a} when kind in [:sk, :vk] ->
        {:ok,
         %{
           kind: kind,
           env_id: env_id,
           org_id: a.org_id,
           key_id: a.key_id,
           # realtime sessions re-check the key with it (`Keys.live?/1`)
           digest: Keys.hash(token)
         }}

      {:ok, %{key_kind: :pk}} ->
        {:error,
         Error.new(
           :forbidden,
           "a ket_pk_ key cannot call the AI proxy; use a ket_sk_ or ket_vk_ key"
         )}

      _ ->
        {:error, Error.new(:unauthenticated, "a ket_sk_ or ket_vk_ key is required")}
    end
  end

  @doc false
  # browsers cannot set headers on a WebSocket: OpenAI's SDKs send the key as a subprotocol
  def subprotocol_key(conn) do
    conn
    |> get_req_header("sec-websocket-protocol")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.find_value(fn p ->
      case String.trim(p) do
        "openai-insecure-api-key." <> key -> key
        _ -> nil
      end
    end)
  end

  defp bearer(conn) do
    case header(conn, "authorization") do
      "Bearer " <> token -> token
      _ -> nil
    end
  end

  @doc false
  def header(conn, name) do
    case get_req_header(conn, name) do
      [v | _] -> v
      [] -> nil
    end
  end

  # aliases mapped in the env first, then the direct names; a vk key sees only what it may name (04 §10.4:
  # `allowed_aliases`, `allow_raw_models`)
  defp models(conn, %{env_id: env_id} = auth) do
    snap = Snapshot.get(env_id)
    by_id = Map.new(snap.providers, fn {_slug, p} -> {p.id, p} end)

    aliases =
      for {slug, %{mapping: m} = a} <- Map.get(snap, :aliases, %{}),
          m != nil,
          visible?(auth, slug) do
        %{
          "id" => slug,
          "object" => "model",
          "created" => 0,
          "owned_by" => "ket",
          "ket_kind" => to_string(a.kind),
          "description" => a.usage_description || ""
        }
      end
      |> Enum.sort_by(& &1["id"])

    direct =
      for(
        {prv_id, model} <- Catalog.direct_pairs(snap),
        p = by_id[prv_id],
        p != nil and p.usable,
        id = "#{p.slug}/#{model}",
        visible?(auth, id),
        do: %{
          "id" => id,
          "object" => "model",
          "created" => 0,
          "owned_by" => p.slug,
          "ket_kind" => direct_kind(p, model, snap)
        }
      )
      |> Enum.sort_by(& &1["id"])

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, :json.encode(%{"object" => "list", "data" => aliases ++ direct}))
  end

  defp prompt_visible?(%{kind: :vk, vk: vk}, slug, label),
    do:
      MapSet.member?(vk.allowed, "ket/prompt:" <> slug) or
        MapSet.member?(vk.allowed, "ket/prompt:#{slug}@#{label}")

  defp prompt_visible?(_auth, _slug, _label), do: true

  defp visible?(%{kind: :vk, vk: vk}, id), do: Budgets.model_allowed?(vk, id)
  defp visible?(_auth, _id), do: true

  defp prompt(conn, %{env_id: env_id} = auth, slug, rid) do
    label =
      case conn.query_params["label"] do
        l when is_binary(l) and l != "" -> l
        _ -> Prompts.default_label()
      end

    case labelled_prompt(auth, env_id, slug, label) do
      {:ok, v} ->
        etag = ~s("#{v.id}")

        if header(conn, "if-none-match") == etag do
          conn |> put_resp_header("etag", etag) |> send_resp(304, "")
        else
          body = prompt_body(v, slug, label)

          conn
          |> put_resp_header("etag", etag)
          |> put_resp_content_type("application/json")
          |> send_resp(200, Text.encode(body))
        end

      :error ->
        error(
          conn,
          :oa_chat,
          Error.new(:not_found, "no prompt #{slug} with label #{label} in this environment"),
          rid
        )
    end
  end

  # a vk reads a basic prompt only when its allowed models list it (as for %{ket:prompts:} placeholders)
  defp labelled_prompt(auth, env_id, slug, label) do
    case Map.fetch(Snapshot.get(env_id).prompts, {slug, label}) do
      {:ok, %{prompt_type: "basic"}} = ok ->
        if prompt_visible?(auth, slug, label), do: ok, else: :error

      other ->
        other
    end
  end

  defp prompt_body(v, slug, label) do
    %{
      "slug" => slug,
      "label" => label,
      "version" => v.number,
      "version_id" => v.id,
      "model" => v.model,
      "template" => v.template,
      "variables_schema" => v.variables_schema,
      "params" => v.params,
      "cache_breakpoints" => v.cache_breakpoints,
      "type" => v.prompt_type || "managed",
      "content" => if(v.prompt_type == "basic", do: Prompts.text(v))
    }
  end

  # a stored media output (04 §24.8); the env is the key's, so another env's outputs are not found
  # the path is Ket's own media store key built from ids; the body is the stored output with its sniffed mime
  # sobelow_skip ["Traversal.SendFile", "XSS.SendResp"]
  defp output(conn, auth, id, index, rid) do
    scope = %{
      org_id: auth.org_id,
      project_id: Map.get(Snapshot.get(auth.env_id), :project_id),
      env_id: auth.env_id
    }

    case Media.output(scope, id, index, auth) do
      {:ok, mime, source} ->
        conn =
          conn
          |> put_resp_header("content-type", mime)
          |> put_resp_header("cache-control", "private, max-age=3600")

        case source do
          {:file, path} -> send_file(conn, 200, path)
          {:data, bin} -> send_resp(conn, 200, bin)
        end

      {:error, e} ->
        error(conn, :oa_image, e, rid)
    end
  end

  # the catalog kind of a direct model (04 §24.1), chat when the catalog does not list it
  defp direct_kind(p, model, snap) do
    case Catalog.entry(p, model, Map.get(snap, :overrides, %{})) do
      %{data: d} -> to_string(Catalog.kind(d))
      _ -> "chat"
    end
  end

  defp endpoints(conn, auth, model, rid) do
    case Endpoints.endpoints(auth.env_id, model, auth.kind) do
      {:ok, out} -> json(conn, out)
      {:error, e} -> error(conn, :oa_chat, e, rid)
    end
  end

  defp generation(conn, auth, id, rid) do
    opts = Endpoints.ch_opts([]) ++ [mask_pii: true]

    with true <-
           is_binary(id) ||
             {:error, Error.new(:invalid_input, "id (an air_ request id) is required")},
         {:ok, row} <- Read.get(auth.env_id, id, opts),
         true <- auth.kind == :sk or row.key_id == auth.key_id or {:error, not_found()} do
      json(conn, Endpoints.generation(auth.env_id, row))
    else
      {:error, %Error{code: :not_found}} -> error(conn, :oa_chat, not_found(), rid)
      {:error, e} -> error(conn, :oa_chat, e, rid)
    end
  end

  defp not_found, do: Error.new(:not_found, "generation not found")

  defp json(conn, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, JSON.encode_to_iodata!(body))
  end

  @doc "Sends `e` in `format`'s error envelope (04 §2.4)."
  @spec error(Plug.Conn.t(), atom(), Error.t(), String.t()) :: Plug.Conn.t()
  def error(conn, format, %Error{} = e, rid) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(e.status, Formats.error(format, e, rid))
  end

  # browsers using a vk key call the proxy directly; the key decides what a page may do
  defp cors(conn) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("access-control-allow-methods", "GET, POST, DELETE, OPTIONS")
    |> put_resp_header("access-control-allow-headers", @allow_headers)
    |> put_resp_header("access-control-expose-headers", @expose_headers)
    |> put_resp_header("access-control-max-age", "86400")
  end
end
