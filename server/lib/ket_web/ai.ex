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
    * **[added]** (04 §25.6, #166) `POST /ai/v1/images/edits` and `/ai/v1/images/variations` (multipart, kind
      `image`), `POST /ai/v1/audio/translations` (kind `stt`), `POST /ai/v1beta/interactions` (Gemini Interactions,
      chat), the Files API `/ai/v1/files` and the Batch API `/ai/v1/batches` (`KetWeb.AI.Batches`)
    * `GET /ai/v1/models`: the aliases mapped in the environment, then the `<slug>/<model>` names with direct
      access on that the key may use

  Auth (§2.1): the key arrives as `Authorization: Bearer`, `x-api-key` (Anthropic SDK), `x-goog-api-key` or `?key=`
  (Google SDK). `ket_sk_` and `ket_vk_` are accepted, `ket_pk_` gets `403 forbidden`. Every response carries
  `ket-request-id: air_…`; errors use the ingress format's envelope (§2.4). The proxying is `KetWeb.AI.Proxy`.
  """
  import Plug.Conn

  alias Ket.{Error, Keys}
  alias Ket.AI.{Formats, Snapshot}
  alias KetWeb.AI.Proxy

  @allow_headers "authorization, content-type, x-api-key, x-goog-api-key, anthropic-version, anthropic-beta, " <>
                   "ket-user-id, ket-anonymous-id, ket-session-id, ket-user-token, ket-conversation-id, " <>
                   "ket-message-id, ket-client, ket-properties, ket-trace-id, ket-parent-id, ket-log, ket-cache, " <>
                   "ket-translation, ket-timeout-ms"
  @expose_headers "ket-request-id, ket-model, ket-provider, ket-upstream-model, ket-attempts, ket-route-reason, " <>
                    "ket-estimated, ket-warning, retry-after, server-timing"

  @doc "Serves one `/ai/…` request."
  @spec call(Plug.Conn.t()) :: Plug.Conn.t()
  def call(conn) do
    rid = Ket.ID.generate("air")
    conn = conn |> fetch_query_params() |> cors() |> put_resp_header("ket-request-id", rid)

    case route(conn.method, conn.path_info, conn.query_params) do
      :preflight ->
        send_resp(conn, 204, "")

      :models ->
        with_auth(conn, :oa_chat, rid, &models/2)

      {:output, id, index} ->
        with_auth(conn, :oa_image, rid, &output(&1, &2, id, index, rid))

      {:files, action} ->
        with_auth(conn, :oa_chat, rid, &KetWeb.AI.Batches.call(&1, &2, action, rid))

      {:proxy, format, opts} ->
        with_auth(conn, format, rid, &Proxy.call(&1, &2, format, opts, rid))

      {:error, format, e} ->
        error(conn, format, e, rid)
    end
  end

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

  defp route("POST", ["ai", "v1", "messages", "count_tokens"], _q),
    do: {:proxy, :an_msg, [op: :count_tokens]}

  defp route("GET", ["ai", "v1", "models"], _q), do: :models

  defp route("POST", ["ai", v, "models" | rest], q) when v in ["v1beta", "v1"] and rest != [],
    do: gemini(rest |> Enum.map(&URI.decode/1) |> Enum.join("/"), q)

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

  defp with_auth(conn, format, rid, fun) do
    case authenticate(conn) do
      {:ok, auth} -> fun.(conn, auth)
      {:error, e} -> error(conn, format, e, rid)
    end
  end

  defp authenticate(conn) do
    token =
      bearer(conn) || header(conn, "x-api-key") || header(conn, "x-goog-api-key") ||
        conn.query_params["key"]

    case Keys.authenticate(token) do
      {:ok, %{key_kind: kind, env_ids: [env_id]} = a} when kind in [:sk, :vk] ->
        {:ok, %{kind: kind, env_id: env_id, org_id: a.org_id, key_id: a.key_id}}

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

  # aliases mapped in the env first (every key kind; `allowed_aliases` narrows a vk with #82), then the direct names
  # (sk only; a vk key gets them with `allow_raw_models`, #82)
  defp models(conn, %{env_id: env_id, kind: kind}) do
    snap = Snapshot.get(env_id)
    by_id = Map.new(snap.providers, fn {_slug, p} -> {p.id, p} end)

    aliases =
      for {slug, %{mapping: m} = a} <- Map.get(snap, :aliases, %{}), m != nil do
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
      if kind == :sk,
        do:
          for(
            {{prv_id, model}, _} <- snap.direct,
            p = by_id[prv_id],
            p != nil and p.usable,
            do: %{
              "id" => "#{p.slug}/#{model}",
              "object" => "model",
              "created" => 0,
              "owned_by" => p.slug
            }
          )
          |> Enum.sort_by(& &1["id"]),
        else: []

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, :json.encode(%{"object" => "list", "data" => aliases ++ direct}))
  end

  # a stored media output (04 §24.8); the env is the key's, so another env's outputs are not found
  defp output(conn, auth, id, index, rid) do
    scope = %{
      org_id: auth.org_id,
      project_id: Map.get(Snapshot.get(auth.env_id), :project_id),
      env_id: auth.env_id
    }

    case Ket.AI.Media.output(scope, id, index, auth) do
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
