defmodule Ket.AI.Batches.Upstream do
  @moduledoc """
  The providers' own batch APIs (04 §25.6) behind `Ket.AI.Batches` native mode, one shape per apiType:

    * `openai` (`settings.supports_batch`): the JSONL is uploaded to `POST …/files` (`purpose=batch`), then
      `POST …/batches`; poll `GET …/batches/{id}`; results from `GET …/files/{output_file_id|error_file_id}/content`;
      cancel `POST …/batches/{id}/cancel`.
    * `anthropic` (unless `settings.supports_batch: false`): Message Batches, `POST /v1/messages/batches`
      `{requests: [{custom_id, params}]}`; poll `GET …/{id}` (`processing_status`); results `GET …/{id}/results`
      (built from the base URL, never the answer's `results_url`); cancel `POST …/{id}/cancel`.
    * `google` (unless `settings.supports_batch: false`): batch mode **[verify]**,
      `POST /v1beta/models/{model}:batchGenerateContent` with inlined requests keyed by `custom_id`; poll
      `GET /v1beta/{batches/…}`; results inlined in the finished operation; cancel `POST …:cancel`.

  Upstream ids are checked against a strict pattern before they enter a URL. Answers are read up to 256 MB.
  """
  alias Ket.AI.{Adapter, Provider, Relay}
  alias Ket.Error

  @max_body 256 * 1_048_576
  @timeout_ms 120_000
  @id ~r/\A[A-Za-z0-9_.\-]{1,200}\z/
  @gm_name ~r/\Abatches\/[A-Za-z0-9_\-]{1,200}\z/

  @type state :: :running | :ended | :failed
  @type result :: %{
          custom_id: String.t(),
          status_code: integer(),
          body: term(),
          error: map() | nil
        }

  @doc "Whether provider `p` has a native batch API for ingress `format`."
  @spec native?(Provider.t(), atom()) :: boolean()
  def native?(%{api_type: :openai, settings: s}, f) when f in [:oa_chat, :oa_resp, :oa_embed],
    do: s["supports_batch"] == true

  def native?(%{api_type: :anthropic, settings: s}, :an_msg), do: s["supports_batch"] != false
  def native?(%{api_type: :google, settings: s}, :gm_gen), do: s["supports_batch"] != false
  def native?(_p, _format), do: false

  @doc """
  Submits `lines` (`custom_id`, `url`, `body` with the upstream model already set) as one upstream batch:
  `{:ok, upstream_id}`. `name` is Ket's batch id (a display name upstream).
  """
  @spec submit(Provider.t(), atom(), String.t(), [map()], String.t()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def submit(%{api_type: :openai} = p, _format, _model, lines, name) do
    jsonl =
      Enum.map_join(lines, "\n", fn l ->
        # bodies come from the proxy's decoder (`null` is `:null`)
        IO.iodata_to_binary(
          :json.encode(%{
            "custom_id" => l["custom_id"],
            "method" => "POST",
            "url" => l["url"],
            "body" => l["body"]
          })
        )
      end)

    {ctype, form} =
      Adapter.multipart(%{
        "purpose" => "batch",
        "file" => %{
          "data" => jsonl,
          "filename" => name <> ".jsonl",
          "content_type" => "application/jsonl"
        }
      })

    {:ok, req} = Adapter.post(p, Adapter.join(p.base_url, "/files"), [], form, false)

    with {:ok, %{"id" => fid}} when is_binary(fid) <-
           json(Adapter.put_header(req, "content-type", ctype)),
         {:ok, %{"id" => id}} when is_binary(id) <-
           post(p, "/batches", %{
             "input_file_id" => fid,
             "endpoint" => hd(lines)["url"],
             "completion_window" => "24h",
             "metadata" => %{"ket_batch_id" => name}
           }),
         :ok <- id_ok(id) do
      {:ok, id}
    else
      {:ok, _} -> unexpected()
      e -> e
    end
  end

  def submit(%{api_type: :anthropic} = p, _format, _model, lines, _name) do
    requests = for l <- lines, do: %{"custom_id" => l["custom_id"], "params" => l["body"]}

    with {:ok, %{"id" => id}} when is_binary(id) <-
           post(p, an_path(p, "/messages/batches"), %{"requests" => requests}),
         :ok <- id_ok(id) do
      {:ok, id}
    else
      {:ok, _} -> unexpected()
      e -> e
    end
  end

  def submit(%{api_type: :google} = p, _format, model, lines, name) do
    requests =
      for l <- lines,
          do: %{"request" => l["body"], "metadata" => %{"key" => l["custom_id"]}}

    body = %{
      "batch" => %{
        "display_name" => name,
        "input_config" => %{"requests" => %{"requests" => requests}}
      }
    }

    path = gm_path(p, "/models/" <> URI.encode(model) <> ":batchGenerateContent")

    with {:ok, %{"name" => id}} when is_binary(id) <- post(p, path, body),
         true <- Regex.match?(@gm_name, id) || unexpected() do
      {:ok, id}
    else
      {:ok, _} -> unexpected()
      e -> e
    end
  end

  @doc """
  Polls an upstream batch: `{:ok, %{state, counts, doc}}`, `state` `:running | :ended | :failed`, `counts`
  `%{"total", "completed", "failed"}`.
  """
  @spec poll(Provider.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def poll(%{api_type: :openai} = p, id) do
    with :ok <- id_ok(id), {:ok, doc} <- get(p, Adapter.join(p.base_url, "/batches/" <> id)) do
      state =
        case doc["status"] do
          s when s in ["completed", "expired", "cancelled"] -> :ended
          "failed" -> :failed
          _ -> :running
        end

      c = doc["request_counts"] || %{}

      {:ok,
       %{
         state: state,
         counts: %{
           "total" => int(c["total"]),
           "completed" => int(c["completed"]),
           "failed" => int(c["failed"])
         },
         doc: doc
       }}
    end
  end

  def poll(%{api_type: :anthropic} = p, id) do
    with :ok <- id_ok(id),
         {:ok, doc} <- get(p, Adapter.join(p.base_url, an_path(p, "/messages/batches/" <> id))) do
      c = doc["request_counts"] || %{}
      done = int(c["succeeded"])
      failed = int(c["errored"]) + int(c["canceled"]) + int(c["expired"])

      {:ok,
       %{
         state: if(doc["processing_status"] == "ended", do: :ended, else: :running),
         counts: %{
           "total" => done + failed + int(c["processing"]),
           "completed" => done,
           "failed" => failed
         },
         doc: doc
       }}
    end
  end

  def poll(%{api_type: :google} = p, name) do
    with true <- Regex.match?(@gm_name, name) || unexpected(),
         {:ok, doc} <- get(p, Adapter.join(p.base_url, gm_path(p, "/" <> name))) do
      meta = if is_map(doc["metadata"]), do: doc["metadata"], else: doc
      stats = meta["batchStats"] || %{}

      {:ok,
       %{
         state: gm_state(meta["state"] || doc["state"] || "", doc["done"]),
         counts: %{
           "total" => int(stats["requestCount"]),
           "completed" => int(stats["successfulRequestCount"]),
           "failed" => int(stats["failedRequestCount"])
         },
         doc: doc
       }}
    end
  end

  defp gm_state(st, done) do
    cond do
      String.ends_with?(st, "_FAILED") -> :failed
      String.ends_with?(st, ["_SUCCEEDED", "_CANCELLED", "_EXPIRED"]) -> :ended
      done == true -> :ended
      true -> :running
    end
  end

  @doc "The item results of an ended upstream batch (`doc` is the last poll's answer)."
  @spec results(Provider.t(), String.t(), map()) :: {:ok, [result()]} | {:error, Error.t()}
  def results(%{api_type: :openai} = p, _id, doc) do
    Enum.reduce_while(["output_file_id", "error_file_id"], {:ok, []}, fn k, {:ok, acc} ->
      case oa_file_lines(p, doc[k]) do
        {:ok, lines} -> {:cont, {:ok, acc ++ lines}}
        e -> {:halt, e}
      end
    end)
  end

  def results(%{api_type: :anthropic} = p, id, _doc) do
    with :ok <- id_ok(id),
         {:ok, body} <-
           raw(
             get_req(p, Adapter.join(p.base_url, an_path(p, "/messages/batches/#{id}/results")))
           ) do
      {:ok, for(l <- jsonl(body), r = an_result(l), r != nil, do: r)}
    end
  end

  def results(%{api_type: :google}, _id, doc) do
    items =
      get_in(doc, ["response", "inlinedResponses", "inlinedResponses"]) ||
        get_in(doc, ["metadata", "output", "inlinedResponses", "inlinedResponses"]) ||
        get_in(doc, ["output", "inlinedResponses", "inlinedResponses"]) || []

    {:ok,
     for(
       {item, i} <- Enum.with_index(List.wrap(items)),
       is_map(item),
       do: gm_result(item, i)
     )}
  end

  @doc "Cancels an upstream batch (best effort)."
  @spec cancel(Provider.t(), String.t()) :: :ok | {:error, Error.t()}
  def cancel(%{api_type: :openai} = p, id) do
    with :ok <- id_ok(id), {:ok, _} <- post(p, "/batches/#{id}/cancel", %{}), do: :ok
  end

  def cancel(%{api_type: :anthropic} = p, id) do
    with :ok <- id_ok(id),
         {:ok, _} <- post(p, an_path(p, "/messages/batches/#{id}/cancel"), %{}),
         do: :ok
  end

  def cancel(%{api_type: :google} = p, name) do
    with true <- Regex.match?(@gm_name, name) || unexpected(),
         {:ok, _} <- post(p, gm_path(p, "/" <> name <> ":cancel"), %{}),
         do: :ok
  end

  # --- result lines ------------------------------------------------------------------------------------------------

  defp oa_file_lines(p, fid) when is_binary(fid) do
    with :ok <- id_ok(fid),
         {:ok, body} <- raw(get_req(p, Adapter.join(p.base_url, "/files/#{fid}/content"))),
         do: {:ok, oa_lines(body)}
  end

  defp oa_file_lines(_p, _fid), do: {:ok, []}

  defp oa_lines(body) do
    for %{"custom_id" => cid} = l <- jsonl(body), is_binary(cid) do
      resp = if is_map(l["response"]), do: l["response"], else: %{}

      %{
        custom_id: cid,
        status_code: int(resp["status_code"]),
        body: resp["body"],
        error: if(is_map(l["error"]), do: l["error"])
      }
    end
  end

  defp an_result(%{"custom_id" => cid, "result" => %{"type" => t} = r}) when is_binary(cid) do
    case t do
      "succeeded" ->
        %{custom_id: cid, status_code: 200, body: r["message"], error: nil}

      "errored" ->
        e = get_in(r, ["error", "error"]) || r["error"] || %{}

        %{
          custom_id: cid,
          status_code: 400,
          body: r["error"],
          error: %{"code" => e["type"] || "upstream_error", "message" => e["message"]}
        }

      other ->
        %{
          custom_id: cid,
          status_code: 0,
          body: nil,
          error: %{"code" => "batch_#{other}", "message" => "the request was #{other} upstream"}
        }
    end
  end

  defp an_result(_), do: nil

  defp gm_result(item, i) do
    cid = get_in(item, ["metadata", "key"]) || {:index, i}

    case item do
      %{"response" => resp} when is_map(resp) ->
        %{custom_id: cid, status_code: 200, body: resp, error: nil}

      %{"error" => e} when is_map(e) ->
        %{
          custom_id: cid,
          status_code: int(e["code"]),
          body: %{"error" => e},
          error: %{"code" => e["status"] || "upstream_error", "message" => e["message"]}
        }

      _ ->
        %{custom_id: cid, status_code: 0, body: nil, error: %{"code" => "upstream_error"}}
    end
  end

  defp jsonl(body) do
    for l <- String.split(body, ["\r\n", "\n"]),
        String.trim(l) != "",
        {:ok, %{} = m} <- [Jason.decode(l)],
        do: m
  end

  # --- HTTP --------------------------------------------------------------------------------------------------------

  defp an_path(p, path),
    do: if(Adapter.versioned?(p.base_url, ["/v1"]), do: path, else: "/v1" <> path)

  defp gm_path(p, path),
    do: if(Adapter.versioned?(p.base_url, ["/v1beta", "/v1"]), do: path, else: "/v1beta" <> path)

  defp post(p, path, body) do
    {:ok, req} = Adapter.post(p, Adapter.join(p.base_url, path), [], body, false)
    json(req)
  end

  defp get(p, url), do: json(get_req(p, url))

  defp get_req(p, url),
    do: %{
      method: "GET",
      url: url,
      headers: [{"accept", "application/json"} | Provider.headers(p)],
      body: nil
    }

  defp json(req) do
    with {:ok, body} <- raw(req) do
      case Jason.decode(body) do
        {:ok, %{} = doc} -> {:ok, doc}
        _ -> unexpected()
      end
    end
  end

  defp raw(req) do
    case Relay.open(req, ttfb_ms: @timeout_ms) do
      {:ok, r} ->
        case Relay.read_body(r, @max_body, @timeout_ms) do
          {:ok, body} when r.status in 200..299 ->
            {:ok, body}

          {:ok, body} ->
            {:error,
             %{Error.new(:upstream_error, upstream_message(r.status, body)) | status: 502}}

          {:error, _} ->
            {:error, Error.new(:upstream_error, "the provider's batch answer could not be read")}
        end

      {:error, :timeout} ->
        {:error, Error.new(:upstream_timeout, "the provider's batch API did not answer in time")}

      {:error, _} ->
        {:error, Error.new(:upstream_error, "could not reach the provider's batch API")}
    end
  end

  defp upstream_message(status, body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"message" => m}}} when is_binary(m) ->
        "the provider answered #{status}: " <> String.slice(m, 0, 500)

      _ ->
        "the provider answered #{status}"
    end
  end

  defp id_ok(id) when is_binary(id), do: if(Regex.match?(@id, id), do: :ok, else: unexpected())
  defp id_ok(_), do: unexpected()

  defp unexpected,
    do:
      {:error,
       Error.new(:upstream_error, "the provider's batch API answered an unexpected shape")}

  defp int(n) when is_integer(n) and n >= 0, do: n
  defp int(_), do: 0
end
