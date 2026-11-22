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
      (`queued → in_progress → completed`, or `failed` with `video_fail=1`, or stays `in_progress` with
      `video_hang=1`), `GET …/videos/<id>/content` (`video_bytes/0`, a single `Range` answered `206`; `410` with
      `video_gone=1`), `DELETE …/videos/<id>` (cancel). `video_shape=openrouter` answers a finished job in
      OpenRouter's shape (`unsigned_urls`, `usage.cost` 0.25), `video_shape=openai` in OpenAI's (`seconds`, no
      outputs, no cost); the default lists `outputs` with `usage.cost` 0.1. Knobs are read at submit.
    * probes: `GET …/models` (OpenRouter's models list from `bench/fixtures/ai/openrouter_models.json`, or
      `openrouter_models_v2.json` with `?catalog=v2`: the catalog sync's source), `GET …/key`

  Knobs, from `x-mock-<name>` request headers (set them as the provider's static `headers`) or from `;name=value`
  suffixes on the model id (`gpt;chunks=3;ttft=50`, which also works in a Gemini path segment):

    * `ttft` ms before the first byte, `chunks` content chunks (default 5), `chunk_ms` ms between chunks,
      `chunk_bytes` bytes of text per chunk (default 4, `tok `), `ping=1` an SSE comment before the first chunk
    * `status` an error status in the format's native envelope, `retry_after` seconds for it
    * `fail_after` N: close the connection after N content chunks (mid-stream failure)
    * `cost` OpenRouter `usage.cost` in USD, `no_usage=1` leaves usage out, the video knobs above
    * `fixture` (header only): answer any route with the `upstream_response` (`status`, `body`) of
      `bench/fixtures/ai/kinds/<fixture>.json`, the golden fixtures of the non-chat kinds (04 §24.2)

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
      {status, reply} -> json(conn, status, reply)
      nil -> route(conn, conn.method, Enum.reverse(conn.path_info), body, opts)
    end
  end

  # `x-mock-fixture: <name>` answers with `upstream_response` of bench/fixtures/ai/kinds/<name>.json (golden tests)
  defp golden(conn) do
    with [name] <- get_req_header(conn, "x-mock-fixture"),
         true <- Regex.match?(~r/\A[a-z0-9_]{1,64}\z/, name),
         {:ok, raw} <- File.read(Path.join([@fixtures, "kinds", name <> ".json"])),
         {:ok, %{"upstream_response" => %{"status" => status, "body" => reply}}} <- JSON.decode(raw) do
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
  defp route(conn, "POST", ["completions", "chat" | _], body, _o), do: chat(conn, :oa, decode(body))
  defp route(conn, "POST", ["responses" | _], body, _o), do: chat(conn, :rs, decode(body))
  defp route(conn, "POST", ["count_tokens", "messages" | _], body, _o), do: count(conn, body)
  defp route(conn, "POST", ["messages" | _], body, _o), do: chat(conn, :an, decode(body))
  defp route(conn, "POST", ["embeddings" | _], body, _o), do: embeddings(conn, decode(body))
  defp route(conn, "POST", ["rerank" | _], body, _o), do: rerank(conn, decode(body))
  defp route(conn, "POST", ["generations", "images" | _], body, _o), do: images(conn, decode(body))
  defp route(conn, "POST", ["speech", "audio" | _], body, _o), do: speech(conn, decode(body))
  defp route(conn, "POST", ["transcriptions", "audio" | _], body, _o), do: transcribe(conn, body)
  defp route(conn, "POST", ["decisions" | _], body, _o), do: decisions(conn, decode(body))
  defp route(conn, "POST", ["videos" | _], body, o), do: video_submit(conn, decode(body), o)
  defp route(conn, "GET", ["content", id, "videos" | _], _b, o), do: video_content(conn, id, o)
  defp route(conn, "GET", [id, "videos" | _], _b, o), do: video_poll(conn, id, o)
  defp route(conn, "DELETE", [id, "videos" | _], _b, o), do: video_cancel(conn, id, o)
  defp route(conn, "GET", ["models" | _], _b, _o), do: models(conn)
  defp route(conn, "GET", ["key" | _], _b, _o), do: json(conn, 200, %{data: %{label: "mock"}})

  defp route(conn, "POST", rev, body, _o) do
    case gemini(rev) do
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

  defp delta_events(:oa, model, t, _u), do: [{nil, oa_chunk(model, %{content: t}, nil)}]

  defp delta_events(:rs, _model, t, _u),
    do: [{"response.output_text.delta", %{type: "response.output_text.delta", output_index: 0, content_index: 0, delta: t}}]

  defp delta_events(:an, _model, t, _u),
    do: [{"content_block_delta", %{type: "content_block_delta", index: 0, delta: %{type: "text_delta", text: t}}}]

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

  defp speech(conn, req) do
    k = knobs(conn, req["model"])
    conn = conn |> put_resp_header("content-type", "audio/mpeg") |> send_chunked(200)

    Enum.reduce(1..int(k, "chunks", 3)//1, conn, fn _, conn ->
      wait(k, "chunk_ms")
      {:ok, conn} = chunk(conn, :binary.copy(<<0xFF>>, 64))
      conn
    end)
  end

  defp transcribe(conn, _body), do: json(conn, 200, %{text: "mock transcript", usage: %{seconds: 1}})

  defp decisions(conn, req) do
    answers =
      Map.new(req["questions"] || %{}, fn {name, q} ->
        {name, %{type: q["type"], probabilities: %{yes: 0.9, no: 0.1}, confidence: 0.9}}
      end)

    json(conn, 200, Map.put(answers, :usage, %{prompt_tokens: est(req), cost: 0.0}))
  end

  # --- async video jobs -------------------------------------------------------------------------------------------

  defp video_submit(conn, req, o) do
    k = knobs(conn, req["model"])
    id = "vid_mock_#{System.unique_integer([:positive])}"

    job = %{
      status: "queued",
      fail: k["video_fail"] == "1",
      hang: k["video_hang"] == "1",
      gone: k["video_gone"] == "1",
      shape: k["video_shape"],
      duration: req["duration"] || 4
    }

    if (status = int(k, "status", 0)) >= 400 do
      error(conn, :oa, status, k)
    else
      Agent.update(o.jobs, &Map.put(&1, id, job))
      json(conn, 202, %{id: id, object: "video", status: "queued", polling_url: "/videos/#{id}"})
    end
  end

  defp video_poll(conn, id, o) do
    job =
      Agent.get_and_update(o.jobs, fn jobs ->
        case jobs[id] do
          nil ->
            {nil, jobs}

          j ->
            j = advance(j)
            {j, Map.put(jobs, id, j)}
        end
      end)

    case job do
      nil ->
        json(conn, 404, %{error: %{message: "no such video"}})

      %{status: "completed", shape: "openrouter"} = j ->
        json(conn, 200, %{
          id: id,
          generation_id: "gen_#{id}",
          status: "completed",
          unsigned_urls: ["/videos/#{id}/content?index=0"],
          usage: %{cost: 0.25, video_seconds: j.duration}
        })

      %{status: "completed", shape: "openai"} = j ->
        json(conn, 200, %{id: id, object: "video", status: "completed", progress: 100, seconds: "#{j.duration}"})

      %{status: "completed"} = j ->
        json(conn, 200, %{
          id: id,
          status: "completed",
          progress: 100,
          outputs: [%{index: 0, mime: "video/mp4", url: "/videos/#{id}/content"}],
          usage: %{video_seconds: j.duration, cost: 0.1}
        })

      %{status: "failed"} ->
        json(conn, 200, %{
          id: id,
          status: "failed",
          error: %{code: "mock_failure", message: "mock video failed"}
        })

      j ->
        json(conn, 200, %{id: id, status: j.status, progress: if(j.status == "queued", do: 0, else: 50)})
    end
  end

  defp advance(%{status: "queued"} = j), do: %{j | status: "in_progress"}
  defp advance(%{status: "in_progress", hang: true} = j), do: j
  defp advance(%{status: "in_progress", fail: true} = j), do: %{j | status: "failed"}
  defp advance(%{status: "in_progress"} = j), do: %{j | status: "completed"}
  defp advance(j), do: j

  # a 64-byte MP4-looking payload (`ftyp` box, then filler), served with single-range support
  @video <<0, 0, 0, 24, "ftypmp42", 0, 0, 0, 0>> <> :binary.copy("v", 48)

  @doc "The bytes `GET …/videos/<id>/content` serves."
  def video_bytes, do: @video

  defp video_content(conn, id, o) do
    case Agent.get(o.jobs, & &1[id]) do
      %{status: "completed", gone: true} ->
        json(conn, 410, %{error: %{message: "content expired"}})

      %{status: "completed"} ->
        conn = conn |> put_resp_header("content-type", "video/mp4") |> put_resp_header("accept-ranges", "bytes")
        size = byte_size(@video)

        with ["bytes=" <> spec] <- get_req_header(conn, "range"),
             [a, b] <- String.split(spec, "-", parts: 2),
             {from, ""} <- Integer.parse(a),
             to = (case Integer.parse(b) do
                     {t, ""} -> min(t, size - 1)
                     _ -> size - 1
                   end),
             true <- from <= to do
          conn
          |> put_resp_header("content-range", "bytes #{from}-#{to}/#{size}")
          |> send_resp(206, binary_part(@video, from, to - from + 1))
        else
          _ -> send_resp(conn, 200, @video)
        end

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
