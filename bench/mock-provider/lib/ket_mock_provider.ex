defmodule KetMock.Provider do
  @moduledoc """
  The mock LLM provider (01 §11.3, 04 §19, §21): a Bandit app that answers every built-in apiType's wire format with
  fixed tokens, so the AI proxy tests and the P9/P10 harness measure Ket only. No dependency beyond Plug and Bandit:
  the server tests load this file with `Code.require_file/2`; `bench/mock-provider/run.exs` runs it standalone.

  Routes (any prefix before them is accepted, so `base_url` can be `http://mock`, `http://mock/v1` or
  `http://mock/api/v1`):

    * `POST …/chat/completions` (OpenAI Chat, `stream` + `stream_options.include_usage`)
    * `POST …/responses` (OpenAI Responses)
    * `POST …/messages`, `POST …/messages/count_tokens` (Anthropic Messages)
    * `POST …/models/<model>:generateContent`, `:streamGenerateContent?alt=sse`, `:embedContent`,
      `:batchEmbedContents`, `:countTokens` (Gemini); a `generateContent` asking for `IMAGE` in
      `generationConfig.responseModalities` answers with one PNG `inlineData` part (Gemini image output)
    * a chat completion with `modalities` containing `image` answers with one PNG in `message.images` (OpenRouter
      image output)
    * kinds: `POST …/embeddings`, `…/rerank`, `…/images/generations`, `…/audio/speech` (chunked raw bytes),
      `…/audio/transcriptions` (multipart or JSON), `…/decisions` (OpenRouter Decisions)
    * async job mode: `POST …/videos` → `queued`, `GET …/videos/<id>` advances one state per poll
      (`queued → in_progress → completed`, or `failed` with `video_fail=1`), `GET …/videos/<id>/content`,
      `DELETE …/videos/<id>` (cancel)
    * probes: `GET …/models` (OpenRouter's models list from `bench/fixtures/ai/openrouter_models.json`, or
      `openrouter_models_v2.json` with `?catalog=v2`: the catalog sync's source), `GET …/key`
    * a bespoke wire format for `custom` providers (04 §4.4): `POST …/custom/generate` with
      `{model, input, stream}` → `{text, stop, tokens: {in, out}}`, streamed as SSE `event: token` (`{t}`) per chunk
      and a closing `event: done` (`{stop, tokens}`); errors are `{fault: {code, reason}}`

  Knobs, from `x-mock-<name>` request headers (set them as the provider's static `headers`) or from `;name=value`
  suffixes on the model id (`gpt;chunks=3;ttft=50`, which also works in a Gemini path segment):

    * `ttft` ms before the first byte, `chunks` content chunks (default 5), `chunk_ms` ms between chunks,
      `chunk_bytes` bytes of text per chunk (default 4, `tok `), `ping=1` an SSE comment before the first chunk
    * `status` an error status in the format's native envelope, `retry_after` seconds for it
    * `fail_after` N: close the connection after N content chunks (mid-stream failure)
    * `cost` OpenRouter `usage.cost` in USD, `no_usage=1` leaves usage out, `video_fail=1`
    * `fixture` (header only): answer any route with the `upstream_response` of
      `bench/fixtures/ai/kinds/<fixture>.json`, the golden fixtures of the non-chat kinds (04 §24.2): `status` with
      a JSON `body`, raw bytes (`body_base64`, `content_type`), or `sse` (a list of JSON events sent as `data:`
      frames)
    * audio (04 §24.5, §24.6): speech honours `response_format` and `stream_format: sse`, `status`, `chunks`,
      `chunk_ms`, `fail_after`; transcriptions answer plain text for `response_format` text/srt/vtt; Gemini
      `POST …/interactions` answers WAV (unary) or `content.delta` PCM events (`stream: true`)

  Every streamed event carries `mock_ts` (µs, `System.os_time/1`) so a client can measure inter-chunk delay.
  With `notify: pid`, each request is sent as `{:mock_request, %{method, path, query, headers, body, conn}}` where
  `conn` is the connection's handler pid (one per keep-alive connection), so tests can see connection reuse.
  """
  @behaviour Plug
  import Plug.Conn

  @fixtures Path.expand("../../fixtures/ai", __DIR__)

  @doc "Starts the mock (an Agent for video jobs plus Bandit). Opts: `port` (0), `ip` (:loopback), `notify`."
  def start_link(opts \\ []) do
    jobs = :"ket_mock_jobs_#{System.unique_integer([:positive])}"
    plug = {__MODULE__, %{notify: opts[:notify], jobs: jobs}}

    children = [
      %{id: :jobs, start: {Agent, :start_link, [fn -> %{} end, [name: jobs]]}},
      {Bandit,
       plug: plug,
       port: Keyword.get(opts, :port, 0),
       ip: Keyword.get(opts, :ip, :loopback),
       startup_log: false,
       thousand_island_options: [num_acceptors: Keyword.get(opts, :acceptors, 10)]}
    ]

    Supervisor.start_link(children, strategy: :one_for_one)
  end

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :id, __MODULE__), start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  @doc "The port the mock listens on."
  def port(sup) do
    {_, pid, _, _} = Enum.find(Supervisor.which_children(sup), &(elem(&1, 0) != :jobs))
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    port
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    {body, conn} = read_all(conn, [])
    conn = fetch_query_params(conn)

    if pid = opts[:notify] do
      send(
        pid,
        {:mock_request,
         %{
           method: conn.method,
           path: conn.request_path,
           query: conn.query_string,
           headers: conn.req_headers,
           body: body,
           conn: self()
         }}
      )
    end

    case golden(conn) do
      {status, %{"body" => reply}} -> json(conn, status, reply)
      {status, %{"body_base64" => b64} = r} -> raw(conn, status, r["content_type"], Base.decode64!(b64))
      {status, %{"sse" => events}} -> sse(conn, status, events)
      nil -> route(conn, conn.method, Enum.reverse(conn.path_info), body, opts)
    end
  end

  # `x-mock-fixture: <name>` answers with `upstream_response` of bench/fixtures/ai/kinds/<name>.json (golden tests)
  defp golden(conn) do
    with [name] <- get_req_header(conn, "x-mock-fixture"),
         true <- Regex.match?(~r/\A[a-z0-9_]{1,64}\z/, name),
         {:ok, raw} <- File.read(Path.join([@fixtures, "kinds", name <> ".json"])),
         {:ok, %{"upstream_response" => %{"status" => status} = reply}} <- JSON.decode(raw) do
      {status, reply}
    else
      _ -> nil
    end
  end

  defp read_all(conn, acc) do
    case read_body(conn, length: 1_000_000) do
      {:ok, data, conn} -> {IO.iodata_to_binary(Enum.reverse([data | acc])), conn}
      {:more, data, conn} -> read_all(conn, [data | acc])
    end
  end

  # path_info reversed: the route is the tail, any base-URL prefix is ignored
  # batch mode (04 §25.6): OpenAI Files + Batch, Anthropic Message Batches, Gemini batch mode
  defp route(conn, "POST", ["batches", "messages" | _], body, o), do: an_batch_submit(conn, decode(body), o)
  defp route(conn, "GET", ["results", id, "batches", "messages" | _], _b, o), do: an_batch_results(conn, id, o)
  defp route(conn, "GET", [id, "batches", "messages" | _], _b, o), do: batch_poll(conn, id, o)
  defp route(conn, "POST", ["cancel", id, "batches", "messages" | _], _b, o), do: batch_cancel(conn, id, o)
  defp route(conn, "POST", ["files" | _], body, o), do: file_upload(conn, body, o)
  defp route(conn, "GET", ["content", id, "files" | _], _b, o), do: file_content(conn, id, o)
  defp route(conn, "POST", ["batches" | _], body, o), do: oa_batch_submit(conn, decode(body), o)
  defp route(conn, "POST", ["cancel", id, "batches" | _], _b, o), do: batch_cancel(conn, id, o)
  defp route(conn, "GET", [id, "batches" | _], _b, o), do: batch_poll(conn, id, o)

  defp route(conn, "POST", [last, "batches" | _], _b, o) when binary_part(last, byte_size(last) - 7, 7) == ":cancel",
    do: batch_cancel(conn, binary_part(last, 0, byte_size(last) - 7), o)

  defp route(conn, "POST", ["edits", "images" | _], body, _o), do: images(conn, form(conn, body))
  defp route(conn, "POST", ["variations", "images" | _], body, _o), do: images(conn, form(conn, body))
  defp route(conn, "POST", ["translations", "audio" | _], body, _o), do: transcribe(conn, body)
  defp route(conn, "POST", ["completions", "chat" | _], body, _o), do: chat(conn, :oa, decode(body))
  defp route(conn, "POST", ["generate", "custom" | _], body, _o), do: chat(conn, :ck, decode(body))
  defp route(conn, "POST", ["responses" | _], body, _o), do: chat(conn, :rs, decode(body))
  defp route(conn, "POST", ["count_tokens", "messages" | _], body, _o), do: count(conn, body)
  defp route(conn, "POST", ["messages" | _], body, _o), do: chat(conn, :an, decode(body))
  defp route(conn, "POST", ["embeddings" | _], body, _o), do: embeddings(conn, decode(body))
  defp route(conn, "POST", ["rerank" | _], body, _o), do: rerank(conn, decode(body))
  defp route(conn, "POST", ["generations", "images" | _], body, _o), do: images(conn, decode(body))
  defp route(conn, "POST", ["speech", "audio" | _], body, _o), do: speech(conn, decode(body))
  defp route(conn, "POST", ["transcriptions", "audio" | _], body, _o), do: transcribe(conn, body)
  defp route(conn, "POST", ["decisions" | _], body, _o), do: decisions(conn, decode(body))
  defp route(conn, "POST", ["interactions" | _], body, _o), do: interactions(conn, decode(body))
  defp route(conn, "POST", ["videos" | _], body, o), do: video_submit(conn, decode(body), o)
  defp route(conn, "GET", ["content", id, "videos" | _], _b, o), do: video_content(conn, id, o)
  defp route(conn, "GET", [id, "videos" | _], _b, o), do: video_poll(conn, id, o)
  defp route(conn, "DELETE", [id, "videos" | _], _b, o), do: video_cancel(conn, id, o)
  defp route(conn, "GET", ["models" | _], _b, _o), do: models(conn)
  defp route(conn, "GET", ["key" | _], _b, _o), do: json(conn, 200, %{data: %{label: "mock"}})

  defp route(conn, "POST", rev, body, o) do
    case gemini(rev) do
      {model, "batchGenerateContent"} -> gm_batch_submit(conn, model, decode(body), o)
      {model, action} -> gm(conn, model, action, decode(body))
      nil -> json(conn, 404, %{error: %{message: "no such route"}})
    end
  end

  defp route(conn, _m, _rev, _b, _o), do: json(conn, 404, %{error: %{message: "no such route"}})

  # an OpenRouter-shaped models list (the catalog sync's source, 04 §6.1); `?catalog=v2` serves the changed one
  defp models(conn) do
    name = if conn.query_params["catalog"] == "v2", do: "openrouter_models_v2.json", else: "openrouter_models.json"

    case File.read(Path.join(@fixtures, name)) do
      {:ok, body} -> conn |> put_resp_content_type("application/json") |> send_resp(200, body)
      {:error, _} -> json(conn, 200, %{data: [%{id: "mock"}]})
    end
  end

  # `…/models/<model with slashes>:<action>`
  defp gemini(rev) do
    path = rev |> Enum.reverse() |> Enum.join("/")

    with [_, rest] <- :binary.split(path, "models/"),
         [model, action] <- String.split(rest, ":", parts: 2) do
      {model, action}
    else
      _ -> nil
    end
  end

  defp decode(""), do: %{}

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  # --- knobs ------------------------------------------------------------------------------------------------------

  defp knobs(conn, model) do
    from_model =
      (model || "")
      |> String.split(";")
      |> tl_or_empty()
      |> Enum.flat_map(fn kv ->
        case String.split(kv, "=", parts: 2) do
          [k, v] -> [{k, v}]
          _ -> []
        end
      end)
      |> Map.new()

    from_headers =
      for {"x-mock-" <> k, v} <- conn.req_headers, into: %{}, do: {String.replace(k, "-", "_"), v}

    Map.merge(from_headers, from_model)
  end

  defp tl_or_empty([_ | rest]), do: rest
  defp tl_or_empty([]), do: []

  defp int(k, key, default) do
    case Integer.parse(Map.get(k, key, "")) do
      {n, _} -> n
      :error -> default
    end
  end

  defp wait(k, key), do: if((ms = int(k, key, 0)) > 0, do: Process.sleep(ms))

  # --- chat -------------------------------------------------------------------------------------------------------

  defp chat(conn, :oa, %{"modalities" => ms} = req) when is_list(ms) do
    if "image" in ms, do: or_image(conn, knobs(conn, req["model"]), req), else: chat(conn, :oa, Map.delete(req, "modalities"))
  end

  defp chat(conn, fmt, req) do
    model = req["model"]
    k = knobs(conn, model)
    # a `mock_status` body field fails one request of a batch (04 §25.6)
    k = if s = req["mock_status"], do: Map.put(k, "status", to_string(s)), else: k
    stream = req["stream"] == true
    chat_reply(conn, fmt, model, k, stream, req)
  end

  # --- image output in chat formats (Gemini, OpenRouter) -------------------------------------------------------------

  @png <<137, 80, 78, 71, 13, 10, 26, 10>>

  defp image_out?(%{"generationConfig" => %{"responseModalities" => ms}}) when is_list(ms), do: "IMAGE" in ms
  defp image_out?(_), do: false

  defp gm_image(conn, k) do
    if (status = int(k, "status", 0)) >= 400 do
      error(conn, :gm, status, k)
    else
      json(conn, 200, %{
        candidates: [
          %{
            content: %{role: "model", parts: [%{text: "a mock image"}, %{inlineData: %{mimeType: "image/png", data: Base.encode64(@png)}}]},
            finishReason: "STOP"
          }
        ],
        usageMetadata: %{promptTokenCount: 4, candidatesTokenCount: 1290, totalTokenCount: 1294}
      })
    end
  end

  defp or_image(conn, k, req) do
    if (status = int(k, "status", 0)) >= 400 do
      error(conn, :oa, status, k)
    else
      usage = %{prompt_tokens: 4, completion_tokens: 1290, total_tokens: 1294}
      usage = if c = k["cost"], do: Map.put(usage, :cost, elem(Float.parse(c), 0)), else: usage

      json(conn, 200, %{
        id: "gen-mock",
        object: "chat.completion",
        model: req["model"],
        choices: [
          %{
            index: 0,
            message: %{
              role: "assistant",
              content: "",
              images: [%{type: "image_url", image_url: %{url: "data:image/png;base64," <> Base.encode64(@png)}}]
            },
            finish_reason: "stop"
          }
        ],
        usage: usage
      })
    end
  end

  defp gm(conn, model, action, req) do
    k = knobs(conn, model)

    case action do
      "generateContent" -> if image_out?(req), do: gm_image(conn, k), else: chat_reply(conn, :gm, model, k, false, req)
      "streamGenerateContent" -> chat_reply(conn, :gm, model, k, true, req)
      "countTokens" -> json(conn, 200, %{totalTokens: est(req)})
      "embedContent" -> json(conn, 200, %{embedding: %{values: vector(3)}})
      "batchEmbedContents" -> json(conn, 200, %{embeddings: List.duplicate(%{values: vector(3)}, length(req["requests"] || []))})
      _ -> json(conn, 404, %{error: %{code: 404, message: "unknown action", status: "NOT_FOUND"}})
    end
  end

  defp chat_reply(conn, fmt, model, k, stream, req) do
    wait(k, "ttft")

    cond do
      (status = int(k, "status", 0)) >= 400 -> error(conn, fmt, status, k)
      stream -> stream_reply(conn, fmt, model, k, req)
      true -> json(conn, 200, whole(fmt, model, k, req))
    end
  end

  defp text(k), do: binary_part(String.duplicate("tok ", 64), 0, min(int(k, "chunk_bytes", 4), 256))

  defp usage(fmt, k, req) do
    input = est(req)
    output = int(k, "chunks", 5)

    case fmt do
      :oa ->
        u = %{prompt_tokens: input, completion_tokens: output, total_tokens: input + output}
        if c = k["cost"], do: Map.put(u, :cost, elem(Float.parse(c), 0)), else: u

      :rs ->
        %{input_tokens: input, output_tokens: output, total_tokens: input + output}

      :an ->
        %{input_tokens: input, output_tokens: output}

      :gm ->
        %{promptTokenCount: input, candidatesTokenCount: output, totalTokenCount: input + output}

      :ck ->
        %{in: input, out: output}
    end
  end

  defp est(req), do: max(div(byte_size(JSON.encode!(req)), 4), 1)

  defp whole(fmt, model, k, req) do
    content = String.duplicate(text(k), int(k, "chunks", 5))
    u = if k["no_usage"] == "1", do: nil, else: usage(fmt, k, req)

    case fmt do
      :oa ->
        %{
          id: "chatcmpl-mock",
          object: "chat.completion",
          created: 0,
          model: model,
          choices: [%{index: 0, message: %{role: "assistant", content: content}, finish_reason: "stop"}],
          usage: u
        }

      :rs ->
        %{
          id: "resp_mock",
          object: "response",
          status: "completed",
          model: model,
          output: [
            %{type: "message", role: "assistant", content: [%{type: "output_text", text: content}]}
          ],
          usage: u
        }

      :an ->
        %{
          id: "msg_mock",
          type: "message",
          role: "assistant",
          model: model,
          content: [%{type: "text", text: content}],
          stop_reason: "end_turn",
          usage: u
        }

      :gm ->
        %{
          candidates: [
            %{content: %{role: "model", parts: [%{text: content}]}, finishReason: "STOP", index: 0}
          ],
          usageMetadata: u,
          modelVersion: model
        }

      :ck ->
        %{text: content, stop: "done", tokens: u, model: model}
    end
  end

  defp stream_reply(conn, fmt, model, k, req) do
    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("x-ratelimit-remaining-requests", "99")
      |> send_chunked(200)

    if k["ping"] == "1", do: chunk(conn, ": ping\n\n")
    n = int(k, "chunks", 5)
    fail_after = int(k, "fail_after", -1)
    u = if k["no_usage"] == "1", do: nil, else: usage(fmt, k, req)
    include_usage = fmt != :oa or get_in(req, ["stream_options", "include_usage"]) == true

    {:ok, conn} = send_events(conn, start_events(fmt, model, u))

    Enum.each(1..n//1, fn i ->
      if i > 1, do: wait(k, "chunk_ms")
      if fail_after >= 0 and i > fail_after, do: die()
      send_events(conn, delta_events(fmt, model, text(k), u))
    end)

    if fail_after >= 0, do: die()

    {:ok, conn} = send_events(conn, end_events(fmt, model, u, include_usage))
    conn
  end

  # the handler process owns the socket: killing it drops the connection without the closing chunk
  defp die, do: Process.exit(self(), :kill)

  # `:done` is OpenAI's `data: [DONE]` tail
  defp send_events(conn, events) do
    Enum.reduce(events, {:ok, conn}, fn
      :done, {:ok, conn} ->
        chunk(conn, "data: [DONE]\n\n")

      {event, data}, {:ok, conn} ->
        data = data |> Map.put(:mock_ts, System.os_time(:microsecond)) |> JSON.encode!()

        frame =
          if event,
            do: ["event: ", event, "\ndata: ", data, "\n\n"],
            else: ["data: ", data, "\n\n"]

        chunk(conn, frame)
    end)
  end

  defp oa_chunk(model, delta, finish, extra \\ %{}) do
    Map.merge(
      %{
        id: "chatcmpl-mock",
        object: "chat.completion.chunk",
        created: 0,
        model: model,
        choices: [%{index: 0, delta: delta, finish_reason: finish}]
      },
      extra
    )
  end

  defp start_events(:oa, model, _u), do: [{nil, oa_chunk(model, %{role: "assistant", content: ""}, nil)}]

  defp start_events(:rs, model, _u),
    do: [{"response.created", %{type: "response.created", response: %{id: "resp_mock", model: model, status: "in_progress"}}}]

  defp start_events(:an, model, u) do
    input = (u && u.input_tokens) || 0

    [
      {"message_start",
       %{
         type: "message_start",
         message: %{
           id: "msg_mock",
           type: "message",
           role: "assistant",
           model: model,
           content: [],
           usage: %{input_tokens: input, output_tokens: 1, cache_read_input_tokens: 0}
         }
       }},
      {"content_block_start", %{type: "content_block_start", index: 0, content_block: %{type: "text", text: ""}}},
      {"ping", %{type: "ping"}}
    ]
  end

  defp start_events(:gm, _model, _u), do: []
  defp start_events(:ck, _model, _u), do: []

  defp delta_events(:oa, model, t, _u), do: [{nil, oa_chunk(model, %{content: t}, nil)}]

  defp delta_events(:rs, _model, t, _u),
    do: [{"response.output_text.delta", %{type: "response.output_text.delta", output_index: 0, content_index: 0, delta: t}}]

  defp delta_events(:an, _model, t, _u),
    do: [{"content_block_delta", %{type: "content_block_delta", index: 0, delta: %{type: "text_delta", text: t}}}]

  defp delta_events(:ck, _model, t, _u), do: [{"token", %{t: t}}]

  defp delta_events(:gm, model, t, _u),
    do: [{nil, %{candidates: [%{content: %{role: "model", parts: [%{text: t}]}, index: 0}], modelVersion: model}}]

  defp end_events(:oa, model, u, include_usage) do
    last = [{nil, oa_chunk(model, %{}, "stop")}]
    usage = if u && include_usage, do: [{nil, %{oa_chunk(model, %{}, nil, %{usage: u}) | choices: []}}], else: []
    last ++ usage ++ [:done]
  end

  defp end_events(:rs, model, u, _),
    do: [
      {"response.completed",
       %{type: "response.completed", response: %{id: "resp_mock", model: model, status: "completed", usage: u}}}
    ]

  defp end_events(:an, _model, u, _),
    do: [
      {"content_block_stop", %{type: "content_block_stop", index: 0}},
      {"message_delta",
       %{type: "message_delta", delta: %{stop_reason: "end_turn"}, usage: %{output_tokens: (u && u.output_tokens) || 0}}},
      {"message_stop", %{type: "message_stop"}}
    ]

  defp end_events(:ck, _model, u, _), do: [{"done", %{stop: "done", tokens: u}}]

  defp end_events(:gm, model, u, _),
    do: [
      {nil,
       %{
         candidates: [%{content: %{role: "model", parts: [%{text: ""}]}, finishReason: "STOP", index: 0}],
         usageMetadata: u,
         modelVersion: model
       }}
    ]

  # --- errors -----------------------------------------------------------------------------------------------------

  defp error(conn, fmt, status, k) do
    conn = if ra = k["retry_after"], do: put_resp_header(conn, "retry-after", ra), else: conn
    message = "mock error #{status}"

    body =
      case fmt do
        f when f in [:oa, :rs] ->
          %{error: %{message: message, type: oa_type(status), code: nil, param: nil}}

        :an ->
          %{type: "error", error: %{type: an_type(status), message: message}}

        :gm ->
          %{error: %{code: status, message: message, status: gm_status(status)}}

        :ck ->
          %{fault: %{code: status, reason: message}}
      end

    json(conn, status, body)
  end

  defp oa_type(401), do: "authentication_error"
  defp oa_type(429), do: "rate_limit_error"
  defp oa_type(s) when s >= 500, do: "server_error"
  defp oa_type(_), do: "invalid_request_error"

  defp an_type(401), do: "authentication_error"
  defp an_type(429), do: "rate_limit_error"
  defp an_type(529), do: "overloaded_error"
  defp an_type(s) when s >= 500, do: "api_error"
  defp an_type(_), do: "invalid_request_error"

  defp gm_status(401), do: "UNAUTHENTICATED"
  defp gm_status(429), do: "RESOURCE_EXHAUSTED"
  defp gm_status(503), do: "UNAVAILABLE"
  defp gm_status(s) when s >= 500, do: "INTERNAL"
  defp gm_status(_), do: "INVALID_ARGUMENT"

  # --- other kinds ------------------------------------------------------------------------------------------------

  defp count(conn, body) do
    req = decode(body)
    k = knobs(conn, req["model"])

    if (status = int(k, "status", 0)) >= 400,
      do: error(conn, :an, status, k),
      else: json(conn, 200, %{input_tokens: est(req)})
  end

  defp vector(n), do: Enum.map(1..n, &(&1 / 10))

  defp embeddings(conn, req) do
    inputs = List.wrap(req["input"])
    data = inputs |> Enum.with_index() |> Enum.map(fn {_, i} -> %{object: "embedding", index: i, embedding: vector(3)} end)
    tokens = est(req)
    json(conn, 200, %{object: "list", data: data, model: req["model"], usage: %{prompt_tokens: tokens, total_tokens: tokens}})
  end

  defp rerank(conn, req) do
    docs = req["documents"] || []

    results =
      docs
      |> Enum.with_index()
      |> Enum.map(fn {_, i} -> %{index: i, relevance_score: 1 / (i + 1)} end)
      |> Enum.take(req["top_n"] || length(docs))

    json(conn, 200, %{id: "rr_mock", model: req["model"], results: results, usage: %{search_units: 1}})
  end

  defp images(conn, req) do
    k = knobs(conn, req["model"])
    n = req["n"] || 1

    cond do
      (status = int(k, "status", 0)) >= 400 -> error(conn, :oa, status, k)
      req["response_format"] == "url" -> json(conn, 200, %{created: 0, data: List.duplicate(%{url: "https://mock.invalid/img.png"}, n)})
      true -> json(conn, 200, %{created: 0, data: List.duplicate(%{b64_json: Base.encode64(@png)}, n), usage: %{images: n}})
    end
  end

  @speech_types %{"mp3" => "audio/mpeg", "opus" => "audio/ogg", "aac" => "audio/aac", "flac" => "audio/flac",
    "wav" => "audio/wav", "pcm" => "audio/pcm"}

  # `chunks` chunks of 64 bytes (`chunk_ms` apart), or `speech.audio.delta` events with stream_format sse;
  # `fail_after` N drops the connection after N chunks
  defp speech(conn, req) do
    k = knobs(conn, req["model"])
    sse = req["stream_format"] == "sse"
    fail_after = int(k, "fail_after", -1)

    if (status = int(k, "status", 0)) >= 400 do
      error(conn, :oa, status, k)
    else
      ctype = if sse, do: "text/event-stream", else: Map.get(@speech_types, req["response_format"] || "mp3", "audio/mpeg")
      conn = conn |> put_resp_header("content-type", ctype) |> send_chunked(200)

      conn =
        Enum.reduce(1..int(k, "chunks", 3)//1, conn, fn i, conn ->
          wait(k, "chunk_ms")
          if fail_after >= 0 and i > fail_after, do: die()
          audio = :binary.copy(<<0xFF>>, 64)

          data =
            if sse,
              do: ["data: ", JSON.encode!(%{type: "speech.audio.delta", audio: Base.encode64(audio)}), "\n\n"],
              else: audio

          {:ok, conn} = chunk(conn, data)
          conn
        end)

      if sse do
        done = %{type: "speech.audio.done", usage: %{input_tokens: 4, output_tokens: 20, total_tokens: 24}}
        {:ok, conn} = chunk(conn, ["data: ", JSON.encode!(done), "\n\n"])
        conn
      else
        conn
      end
    end
  end

  # multipart (OpenAI) or JSON `input_audio` (OpenRouter); `response_format` text/srt/vtt answer plain text
  defp transcribe(conn, body) do
    k = knobs(conn, nil)

    format =
      case Regex.run(~r/name="response_format"\r\n\r\n([a-z_]+)/, body) do
        [_, f] -> f
        nil -> decode(body)["response_format"] || "json"
      end

    cond do
      (status = int(k, "status", 0)) >= 400 -> error(conn, :oa, status, k)
      format in ["text", "srt", "vtt"] -> raw(conn, 200, "text/plain; charset=utf-8", "mock transcript")
      true -> json(conn, 200, %{text: "mock transcript", usage: %{type: "duration", seconds: 1}})
    end
  end

  # Gemini Interactions API: text (the chat ingress of 04 §25.6) unless `response_format.type` is `audio`
  defp interactions(conn, %{"response_format" => %{"type" => "audio"}} = req), do: interactions_audio(conn, req)

  defp interactions(conn, req) do
    k = knobs(conn, req["model"])
    n = int(k, "chunks", 5)
    t = text(k)
    usage = %{total_input_tokens: est(req), total_output_tokens: n}

    cond do
      (status = int(k, "status", 0)) >= 400 ->
        error(conn, :gm, status, k)

      req["stream"] == true ->
        events =
          [%{event_type: "interaction.start", interaction: %{id: "int_mock", status: "in_progress"}}] ++
            List.duplicate(%{event_type: "content.delta", delta: %{type: "text", text: t}}, n) ++
            [%{event_type: "interaction.complete", interaction: %{id: "int_mock", status: "completed", usage: usage}}]

        sse(conn, 200, events)

      true ->
        json(conn, 200, %{
          id: "int_mock",
          model: req["model"],
          status: "completed",
          outputs: [%{type: "text", text: String.duplicate(t, n)}],
          usage: usage
        })
    end
  end

  # Gemini Interactions API speech: unary WAV (24 kHz 16-bit mono, 0.1 s) or SSE `content.delta` PCM chunks
  defp interactions_audio(conn, req) do
    k = knobs(conn, req["model"])
    pcm = :binary.copy(<<0, 0>>, 2400)
    usage = %{total_input_tokens: 3, total_output_tokens: 60}

    cond do
      (status = int(k, "status", 0)) >= 400 ->
        error(conn, :gm, status, k)

      req["stream"] == true ->
        events =
          List.duplicate(%{event_type: "content.delta", delta: %{type: "audio", data: Base.encode64(pcm)}}, int(k, "chunks", 2)) ++
            [%{event_type: "interaction.complete", interaction: %{status: "completed", usage: usage}}]

        sse(conn, 200, events)

      true ->
        wav = wav_header(byte_size(pcm)) <> pcm
        json(conn, 200, %{id: "int_mock", status: "completed", outputs: [%{type: "audio", mime_type: "audio/wav", data: Base.encode64(wav)}], usage: usage})
    end
  end

  defp wav_header(size),
    do: <<"RIFF", size + 36::32-little, "WAVEfmt ", 16::32-little, 1::16-little, 1::16-little, 24_000::32-little,
          48_000::32-little, 2::16-little, 16::16-little, "data", size::32-little>>

  defp sse(conn, status, events) do
    conn = conn |> put_resp_header("content-type", "text/event-stream") |> send_chunked(status)

    Enum.reduce(events, conn, fn e, conn ->
      {:ok, conn} = chunk(conn, ["data: ", JSON.encode!(e), "\n\n"])
      conn
    end)
  end

  defp raw(conn, status, ctype, bytes),
    do: conn |> put_resp_header("content-type", ctype || "application/octet-stream") |> send_resp(status, bytes)

  defp decisions(conn, req) do
    answers =
      Map.new(req["questions"] || %{}, fn {name, q} ->
        {name, %{type: q["type"], probabilities: %{yes: 0.9, no: 0.1}, confidence: 0.9}}
      end)

    json(conn, 200, Map.put(answers, :usage, %{prompt_tokens: est(req), cost: 0.0}))
  end

  # --- batch mode (04 §25.6) ---------------------------------------------------------------------------------------
  # Each poll advances a batch one state (OpenAI validating → in_progress → completed, Anthropic in_progress →
  # ended, Gemini PENDING → RUNNING → SUCCEEDED). Items answer like the unary routes; an item whose model carries
  # `;status=<code>` (or a `mock_status` body field) fails with that status.

  # a multipart form as a map (file parts as their bytes, `n` as an integer)
  defp form(conn, body) do
    with [ctype | _] <- get_req_header(conn, "content-type"),
         [_, boundary] <- Regex.run(~r/boundary=([^;]+)/, ctype) do
      body
      |> String.split("--" <> boundary)
      |> Enum.flat_map(fn part ->
        with [head, value] <- :binary.split(part, "\r\n\r\n"),
             [_, name] <- Regex.run(~r/name="([^"]+)"/, head) do
          [{String.trim_trailing(name, "[]"), String.replace_suffix(value, "\r\n", "")}]
        else
          _ -> []
        end
      end)
      |> Map.new(fn
        {"n", v} -> {"n", String.to_integer(v)}
        kv -> kv
      end)
    else
      _ -> %{}
    end
  end

  defp file_upload(conn, body, o) do
    f = form(conn, body)
    data = f["file"] || ""
    id = "file-mock-#{System.unique_integer([:positive])}"
    Agent.update(o.jobs, &Map.put(&1, id, %{kind: :file, data: data}))
    json(conn, 200, %{id: id, object: "file", purpose: f["purpose"], bytes: byte_size(data)})
  end

  defp file_content(conn, id, o) do
    case Agent.get(o.jobs, & &1[id]) do
      %{kind: :file, data: d} -> raw(conn, 200, "application/jsonl", d)
      _ -> json(conn, 404, %{error: %{message: "no such file"}})
    end
  end

  defp oa_batch_submit(conn, req, o) do
    case Agent.get(o.jobs, & &1[req["input_file_id"]]) do
      %{kind: :file, data: d} ->
        lines = for l <- String.split(d, "\n"), l != "", do: JSON.decode!(l)
        id = put_batch(o, %{kind: :oa, status: "validating", lines: lines, endpoint: req["endpoint"], out: nil, err: nil})
        json(conn, 200, view_batch(id, batch(o, id)))

      _ ->
        json(conn, 400, %{error: %{message: "no such input file", type: "invalid_request_error"}})
    end
  end

  defp an_batch_submit(conn, req, o) do
    lines = for r <- req["requests"] || [], do: %{"custom_id" => r["custom_id"], "body" => r["params"]}
    id = put_batch(o, %{kind: :an, status: "in_progress", lines: lines})
    json(conn, 200, view_batch(id, batch(o, id)))
  end

  defp gm_batch_submit(conn, model, req, o) do
    lines =
      for r <- get_in(req, ["batch", "input_config", "requests", "requests"]) || [],
          do: %{"custom_id" => get_in(r, ["metadata", "key"]), "body" => Map.put(r["request"] || %{}, "model", model)}

    id = put_batch(o, %{kind: :gm, status: "BATCH_STATE_PENDING", lines: lines})
    json(conn, 200, view_batch(id, batch(o, id)))
  end

  defp put_batch(o, b) do
    id = "batchmock#{System.unique_integer([:positive])}"
    Agent.update(o.jobs, &Map.put(&1, id, b))
    id
  end

  defp batch(o, id), do: Agent.get(o.jobs, & &1[id])

  defp batch_poll(conn, id, o) do
    b =
      Agent.get_and_update(o.jobs, fn jobs ->
        case jobs[id] do
          %{lines: _} = b ->
            b = %{b | status: next_state(b.status)}
            jobs = jobs |> Map.put(id, b) |> put_outputs(id, b)
            {jobs[id], jobs}

          other ->
            {other, jobs}
        end
      end)

    case b do
      %{lines: _} -> json(conn, 200, view_batch(id, b))
      _ -> json(conn, 404, %{error: %{message: "no such batch"}})
    end
  end

  # OpenAI: a finished batch's output and error files
  defp put_outputs(jobs, id, %{kind: :oa, status: "completed"} = b) do
    fmt = %{"/v1/embeddings" => :emb, "/v1/responses" => :rs}[b.endpoint] || :oa

    {out, err} =
      b.lines
      |> Enum.with_index()
      |> Enum.map(fn {l, i} ->
        {s, body} = item(fmt, l["body"])
        %{id: "batch_req_#{i}", custom_id: l["custom_id"], response: %{status_code: s, request_id: "req_#{i}", body: body}, error: nil}
      end)
      |> Enum.split_with(&(&1.response.status_code == 200))

    put = fn jobs, _name, [] -> {jobs, nil}
             jobs, name, lines -> {Map.put(jobs, name, %{kind: :file, data: Enum.map_join(lines, "\n", &JSON.encode!/1)}), name}
          end

    {jobs, out_id} = put.(jobs, id <> "-out", out)
    {jobs, err_id} = put.(jobs, id <> "-err", err)
    Map.put(jobs, id, %{b | out: out_id, err: err_id})
  end

  defp put_outputs(jobs, _id, _b), do: jobs

  defp next_state("validating"), do: "in_progress"
  defp next_state("in_progress"), do: "completed"
  defp next_state("cancelling"), do: "cancelled"
  defp next_state("canceling"), do: "ended"
  defp next_state("BATCH_STATE_PENDING"), do: "BATCH_STATE_RUNNING"
  defp next_state("BATCH_STATE_RUNNING"), do: "BATCH_STATE_SUCCEEDED"
  defp next_state(s), do: s

  defp batch_cancel(conn, id, o) do
    b =
      Agent.get_and_update(o.jobs, fn jobs ->
        case jobs[id] do
          %{lines: _} = b ->
            b = %{b | status: %{oa: "cancelling", an: "canceling", gm: "BATCH_STATE_CANCELLED"}[b.kind]}
            {b, Map.put(jobs, id, b)}

          other ->
            {other, jobs}
        end
      end)

    case b do
      %{lines: _} -> json(conn, 200, view_batch(id, b))
      _ -> json(conn, 404, %{error: %{message: "no such batch"}})
    end
  end

  # one item's answer `{status, body}`; `;status=<code>` on the item's model or a `mock_status` field fails it
  defp item(fmt, body) do
    k = knobs(%Plug.Conn{}, body["model"])

    case body["mock_status"] || int(k, "status", 0) do
      s when s >= 400 -> {s, %{error: %{message: "mock error #{s}", type: oa_type(s)}}}
      _ when fmt == :emb -> {200, %{object: "list", data: [%{object: "embedding", index: 0, embedding: vector(3)}], model: body["model"], usage: %{prompt_tokens: est(body), total_tokens: est(body)}}}
      _ -> {200, whole(fmt, body["model"], k, body)}
    end
  end

  defp view_batch(id, %{kind: :oa} = b) do
    n = length(b.lines)
    failed = if b.status == "completed", do: Enum.count(b.lines, &(elem(item(:oa, &1["body"]), 0) != 200)), else: 0
    done = if b.status == "completed", do: n - failed, else: 0

    %{id: id, object: "batch", endpoint: b.endpoint, status: b.status, output_file_id: b.out, error_file_id: b.err,
      request_counts: %{total: n, completed: done, failed: failed}}
  end

  defp view_batch(id, %{kind: :an} = b) do
    ended = b.status in ["completed", "ended"]
    n = length(b.lines)

    %{id: id, type: "message_batch", processing_status: if(ended, do: "ended", else: b.status),
      request_counts: %{processing: if(ended, do: 0, else: n), succeeded: if(ended, do: n, else: 0), errored: 0, canceled: 0, expired: 0},
      results_url: if(ended, do: "https://mock.invalid/results")}
  end

  defp view_batch(id, %{kind: :gm} = b) do
    done = b.status == "BATCH_STATE_SUCCEEDED"
    n = length(b.lines)

    responses =
      for l <- b.lines do
        case item(:gm, l["body"]) do
          {200, r} -> %{response: r, metadata: %{key: l["custom_id"]}}
          {s, _} -> %{error: %{code: s, message: "mock error #{s}", status: gm_status(s)}, metadata: %{key: l["custom_id"]}}
        end
      end

    %{
      name: "batches/" <> id,
      metadata: %{state: b.status, batchStats: %{requestCount: n, successfulRequestCount: if(done, do: n, else: 0), failedRequestCount: 0}},
      done: b.status in ["BATCH_STATE_SUCCEEDED", "BATCH_STATE_CANCELLED"],
      response: if(done, do: %{inlinedResponses: %{inlinedResponses: responses}})
    }
  end

  defp an_batch_results(conn, id, o) do
    case batch(o, id) do
      %{kind: :an} = b ->
        body =
          Enum.map_join(b.lines, "\n", fn l ->
            case item(:an, l["body"]) do
              {200, m} -> JSON.encode!(%{custom_id: l["custom_id"], result: %{type: "succeeded", message: m}})
              {s, _} -> JSON.encode!(%{custom_id: l["custom_id"], result: %{type: "errored", error: %{type: "error", error: %{type: an_type(s), message: "mock error #{s}"}}}})
            end
          end)

        raw(conn, 200, "application/binary", body)

      _ ->
        json(conn, 404, %{type: "error", error: %{type: "not_found_error", message: "no such batch"}})
    end
  end

  # --- async video jobs -------------------------------------------------------------------------------------------

  defp video_submit(conn, req, o) do
    k = knobs(conn, req["model"])
    id = "vid_mock_#{System.unique_integer([:positive])}"
    Agent.update(o.jobs, &Map.put(&1, id, %{status: "queued", fail: k["video_fail"] == "1", duration: req["duration"] || 4}))
    json(conn, 202, %{id: id, object: "video", status: "queued", polling_url: "/videos/#{id}"})
  end

  defp video_poll(conn, id, o) do
    job =
      Agent.get_and_update(o.jobs, fn jobs ->
        case jobs[id] do
          nil -> {nil, jobs}
          j -> j = advance(j); {j, Map.put(jobs, id, j)}
        end
      end)

    case job do
      nil ->
        json(conn, 404, %{error: %{message: "no such video"}})

      %{status: "completed"} = j ->
        json(conn, 200, %{
          id: id,
          status: "completed",
          progress: 100,
          outputs: [%{index: 0, mime: "video/mp4", url: "/videos/#{id}/content"}],
          usage: %{video_seconds: j.duration, cost: 0.1}
        })

      %{status: "failed"} ->
        json(conn, 200, %{id: id, status: "failed", error: %{code: "mock_failure", message: "mock video failed"}})

      j ->
        json(conn, 200, %{id: id, status: j.status, progress: if(j.status == "queued", do: 0, else: 50)})
    end
  end

  defp advance(%{status: "queued"} = j), do: %{j | status: "in_progress"}
  defp advance(%{status: "in_progress", fail: true} = j), do: %{j | status: "failed"}
  defp advance(%{status: "in_progress"} = j), do: %{j | status: "completed"}
  defp advance(j), do: j

  defp video_content(conn, id, o) do
    case Agent.get(o.jobs, & &1[id]) do
      %{status: "completed"} ->
        conn |> put_resp_header("content-type", "video/mp4") |> send_resp(200, <<0, 0, 0, 24, "ftypmp42">>)

      _ ->
        json(conn, 404, %{error: %{message: "no content"}})
    end
  end

  defp video_cancel(conn, id, o) do
    found =
      Agent.get_and_update(o.jobs, fn jobs ->
        if j = jobs[id], do: {true, Map.put(jobs, id, %{j | status: "cancelled"})}, else: {false, jobs}
      end)

    if found, do: json(conn, 200, %{id: id, status: "cancelled"}), else: json(conn, 404, %{error: %{message: "no such video"}})
  end

  defp json(conn, status, body) do
    conn |> put_resp_header("content-type", "application/json") |> send_resp(status, JSON.encode!(body))
  end
end
