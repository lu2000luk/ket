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
    * Gemini explicit cache: `POST …/cachedContents` (stores the prefix size; a later `generateContent` naming it in
      `cachedContent` reports it as `cachedContentTokenCount`)
    * `GET /api.json`: the models.dev catalog from `bench/fixtures/ai/models_dev.json` (the catalog import's source)
    * probes: `GET …/models` (OpenRouter's models list from `bench/fixtures/ai/openrouter_models.json`, or
      `openrouter_models_v2.json` with `?catalog=v2`: the catalog sync's source), `GET …/key`
    * media: `GET …/media/<name>` answers a tiny PNG (`.png`) or PDF (`.pdf`), for URL inlining tests
    * a bespoke wire format for `custom` providers (04 §4.4): `POST …/custom/generate` with
      `{model, input, stream}` → `{text, stop, tokens: {in, out}}`, streamed as SSE `event: token` (`{t}`) per chunk
      and a closing `event: done` (`{stop, tokens}`); errors are `{fault: {code, reason}}`
    * realtime (04 §25.7), WebSocket upgrades: `GET …/realtime?model=…` (OpenAI Realtime, Bearer auth) and
      `GET …/ws/google.ai.generativelanguage.<version>.GenerativeService.BidiGenerateContent` (Gemini Live,
      `x-goog-api-key` or `?key=`). `KetMock.Realtime` replays a recorded session from
      `bench/fixtures/ai/realtime/<session>.jsonl` (default `oa_realtime` / `gm_live`)
    * search providers of the AI `web` plugin (04 §25.2): `POST …/search` (Exa `results[].text`, Tavily
      `results[].content` and Serper `organic[]` in one body), `GET …/search?q=&format=json` (SearXNG) and
      `GET …/res/v1/web/search?q=&count=` (Brave `web.results[]`); three results, the first titled with the query,
      at most the requested count (`numResults`, `max_results`, `num`, `count`)

  Knobs, from `x-mock-<name>` request headers (set them as the provider's static `headers`) or from `;name=value`
  suffixes on the model id (`gpt;chunks=3;ttft=50`, which also works in a Gemini path segment):

    * `ttft` ms before the first byte, `chunks` content chunks (default 5), `chunk_ms` ms between chunks,
      `chunk_bytes` bytes of text per chunk (default 4, `tok `), `ping=1` an SSE comment before the first chunk
    * `status` an error status in the format's native envelope, `retry_after` seconds for it
    * `reject` a comma list of body params (OpenAI formats): a request holding one gets OpenAI's `400`
      `unsupported_parameter` (`unsupported_value` for `temperature` / `top_p`) naming it (04 §5.3 self-heal);
      `reasoning_effort` is refused only next to `tools` (unless `none`; absent counts, the model reasons by
      default), with OpenAI's "use /v1/responses" message, and only on chat completions
    * `max_context` N: a 400 when the request's estimate (JSON bytes / 4, as in `usage`) is over N tokens, so
      message transforms (04 §25.3) can be shown to fit a prompt
    * `fail_after` N: close the connection after N content chunks (mid-stream failure)
    * `cost` OpenRouter `usage.cost` in USD, `no_usage=1` leaves usage out, the video knobs above
    * `think=1` reasoning before the text, in the format's shape (signature `sig-mock`, Responses
      `encrypted_content` `enc-mock`); `tools=1` a `get_weather({"city":"Paris"})` tool call after the text, with the
      format's tool-call stop reason (streamed arguments come in two chunks)
    * `code=1` (Gemini, non-streamed) adds an `executableCode` part, which Ket cannot translate
    * prompt cache (04 §8): `cache=1` remembers each prompt (messages, system, tools, input, contents): the first
      request reports a cache write (Anthropic `cache_creation_input_tokens`, OpenAI-format `cache_write_tokens` when
      the body carries `cache_control` markers), a repeat reports all but one prompt token as cache reads in the
      format's own fields; `cached=N` / `cache_write=N` force the numbers
    * `reply` the text of every content chunk instead of `tok ` (log redaction tests: `gpt;chunks=1;reply=…`)
    * `echo=1`: the reply text is the last user message's text (streams send it as one delta), so tests see what
      Ket sent upstream (redaction, rendered prompts) and can make the model answer JSON
    * structured output (smartDecide, 04 §7.5): a non-streamed request with OpenAI `response_format` json_schema,
      an Anthropic forced tool (`tool_choice.type: "tool"`) or a Gemini `generationConfig.responseSchema` gets
      `{"choice": c, "confidence": conf}` in that format's shape, `c` the `choice` knob (`true`/`false` for a
      boolean schema) or else the schema's first enum value; `confidence` the `confidence` knob (default 0.9).
      Decisions `choice` questions answer probabilities over their `criteria` keys (the `choice` knob gets
      `confidence`). A schema whose properties are question objects with an `answer` (Ket's translated decisions,
      04 §24.7) gets every question answered by type: boolean the `choice` knob (default true), enum the `choice`
      knob or the first value, number 0.5, a box `{0, 0, 0.5, 0.5}`, with `confidence`. A schema with a `satisfaction` property (the
      satisfaction judge, 04 §13.3) gets `{"satisfaction": n, "reasons": ["mock judge"]}`, `n` the `satisfaction`
      knob (default 4)
    * realtime: `session` the fixture name, `status` refuses the upgrade with that HTTP status, `close_after` N
      closes the socket with 1011 after N server frames
    * `cassette` (header only): as `fixture`, from `bench/agent-evals/cassettes/<name>.json` (agent eval replay)
    * `fixture` (header only): answer any route with the `upstream_response` of
      `bench/fixtures/ai/kinds/<fixture>.json`, the golden fixtures of the non-chat kinds (04 §24.2), or with the
      next of its `upstream_responses` list (one per request, the last repeats: re-ask tests): `status` with a JSON
      `body`, raw bytes (`body_base64`, `content_type`), or `sse` (a list of JSON events sent as `data:` frames)
    * `cassette` (header only, 07 §6): answer an OpenAI Chat request with the recorded `response` of
      `bench/agent-evals/cassettes/<cassette>.jsonl` (one JSON object per line: `turn`, `hash`, `response`,
      `cost_micros`) whose `turn` is the request's assistant-message count + 1, or the `"judge"` line when the
      `x-mock-cassette-part: judge` header is set; a missing line answers 404 (the agent eval suite, #114),
      or, for lines in the replay format (`{"turn", "hash", "response": {"status", "body"}}`), with the next line
      (the last repeats); a `{{<call_id>.<path>}}` string in a recorded body becomes that value of the call's JSON
      result in the request's messages, so recorded tool calls name the ids the replayed run created (#112)
    * `content` (header only): the answer text instead of `tok ` tokens (split over `chunks` when streamed)
    * audio (04 §24.5, §24.6): speech honours `response_format` and `stream_format: sse`, `status`, `chunks`,
      `chunk_ms`, `fail_after`; transcriptions answer plain text for `response_format` text/srt/vtt; Gemini
      `POST …/interactions` answers WAV (unary) or `content.delta` PCM events (`stream: true`)
    * `guard=1`: a Llama-Guard-style classifier (04 §14, #167): answers `unsafe` and `S1` on two lines when the last user message holds
      a term of `bench/fixtures/ai/guardrails/mock_terms.json` (`unsafe` or `injection`), else `safe`
    * `embed=bow` (embeddings): a deterministic bag-of-words vector (256 dims, one per `crc32(word) rem 256`,
      L2-normalized), so near-duplicate texts are close in cosine similarity (the semantic cache tests, §8.8)
    * `POST …/moderations` (OpenAI moderation): `flagged` with category scores when an input holds an `unsafe` term

  Every streamed event carries `mock_ts` (µs, `System.os_time/1`) so a client can measure inter-chunk delay.
  With `notify: pid`, each request is sent as `{:mock_request, %{method, path, query, headers, body, conn}}` where
  `conn` is the connection's handler pid (one per keep-alive connection), so tests can see connection reuse; a
  realtime session also sends `{:mock_realtime_in, opcode, frame}` per client frame (decoded JSON) and
  `{:mock_realtime_closed, reason}`.
  """
  @behaviour Plug
  import Plug.Conn

  @fixtures Path.expand("../../fixtures/ai", __DIR__)
  @cassettes Path.expand("../../agent-evals/cassettes", __DIR__)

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

    case cassette(conn, body, opts) || golden(conn, opts) do
      {status, %{"body" => reply}} -> json(conn, status, reply)
      {status, %{"body_base64" => b64} = r} -> raw(conn, status, r["content_type"], Base.decode64!(b64))
      {status, %{"sse" => events}} -> sse(conn, status, events)
      nil -> route(conn, conn.method, Enum.reverse(conn.path_info), body, opts)
    end
  end

  # the JSON results of the request's tool calls by call id (Ket wraps them in <untrusted ...>...</untrusted>)
  defp tool_results(msgs) do
    for %{"role" => "tool", "tool_call_id" => id, "content" => c} <- msgs, is_binary(c), into: %{} do
      inner = c |> String.replace(~r/\A<untrusted[^>]*>/, "") |> String.replace(~r/<\/untrusted>.*\z/s, "")

      case JSON.decode(inner) do
        {:ok, v} -> {id, v}
        _ -> {id, nil}
      end
    end
  end

  # "{{<call_id>.<path>}}" inside a recorded string becomes that value of the call's result in this replay, so a
  # recorded tool call can name ids the replayed run created (a dotted path, numbers index lists)
  defp fill(v, results) when is_map(v), do: Map.new(v, fn {k, x} -> {k, fill(x, results)} end)
  defp fill(v, results) when is_list(v), do: Enum.map(v, &fill(&1, results))

  defp fill(v, results) when is_binary(v) do
    Regex.replace(~r/\{\{([A-Za-z0-9_-]+)\.([A-Za-z0-9_.]+)\}\}/, v, fn whole, id, path ->
      case dig(results[id], String.split(path, ".")) do
        x when is_binary(x) -> x
        x when is_number(x) or is_boolean(x) -> to_string(x)
        _ -> whole
      end
    end)
  end

  defp fill(v, _results), do: v

  defp dig(v, []), do: v
  defp dig(%{} = m, [k | rest]), do: dig(m[k], rest)

  defp dig(l, [k | rest]) when is_list(l) do
    case Integer.parse(k) do
      {i, ""} -> dig(Enum.at(l, i), rest)
      _ -> nil
    end
  end

  defp dig(_v, _path), do: nil

  # `x-mock-fixture: <name>` answers with `upstream_response` of bench/fixtures/ai/kinds/<name>.json (golden tests)
  # `x-mock-cassette: <name>` does the same from bench/agent-evals/cassettes/<name>.json (recorded agent evals, 07 §6)
  defp golden(conn, opts) do
    {name, dir} =
      case get_req_header(conn, "x-mock-cassette") do
        [c] -> {c, @cassettes}
        _ -> {List.first(get_req_header(conn, "x-mock-fixture")), Path.join(@fixtures, "kinds")}
      end

    with true <- is_binary(name) and Regex.match?(~r/\A[a-z0-9_]{1,64}\z/, name),
         {:ok, raw} <- File.read(Path.join(dir, name <> ".json")),
         {:ok, fixture} <- JSON.decode(raw),
         %{"status" => status} = reply <- pick(fixture, name, opts) do
      {status, reply}
    else
      _ -> nil
    end
  end

  # `x-mock-cassette: <case id>`: the recorded answer of this turn of an agent eval case (07 §6). #114 lines (bare
  # `response`) are found by turn; #112 replay lines (`response: {status, body}`) play in order, placeholders filled
  defp cassette(conn, body, opts) do
    # no .jsonl: nil, so golden/2 answers from a #113 `<name>.json` cassette
    with [name] <- get_req_header(conn, "x-mock-cassette"),
         true <- Regex.match?(~r/\A[a-z0-9_-]{1,64}(\/[a-z0-9_-]{1,64}){0,4}\z/, name),
         {:ok, raw} <- File.read(Path.join(@cassettes, name <> ".jsonl")) do
      lines = for l <- String.split(raw, ~r/\r?\n/, trim: true), do: JSON.decode!(l)

      case lines do
        [%{"response" => %{"status" => _, "body" => _}} | _] -> replay(name, lines, body, opts)
        _ -> by_turn(conn, name, lines, body)
      end
    else
      _ -> nil
    end
  end

  defp by_turn(conn, name, lines, body) do
    turn =
      case get_req_header(conn, "x-mock-cassette-part") do
        ["judge"] -> "judge"
        _ -> Enum.count(List.wrap(decode(body)["messages"]), &(&1["role"] == "assistant")) + 1
      end

    case Enum.find(lines, &(&1["turn"] == turn)) do
      %{"response" => r} -> {200, %{"body" => r}}
      nil -> {404, %{"body" => %{"error" => %{"message" => "no cassette line #{name} turn #{turn}", "type" => "not_found"}}}}
    end
  end

  defp replay(name, lines, body, opts) do
    i = Agent.get_and_update(opts.jobs, fn s -> {Map.get(s, {:cassette, name}, 0), Map.update(s, {:cassette, name}, 1, &(&1 + 1))} end)
    %{"response" => %{"status" => status, "body" => reply}} = Enum.at(lines, min(i, length(lines) - 1))

    results =
      case JSON.decode(body) do
        {:ok, %{"messages" => msgs}} when is_list(msgs) -> tool_results(msgs)
        _ -> %{}
      end

    {status, %{"body" => fill(reply, results)}}
  end

  defp pick(%{"upstream_response" => r}, _name, _opts), do: r

  defp pick(%{"upstream_responses" => [_ | _] = rs}, name, opts) do
    i = Agent.get_and_update(opts.jobs, fn s -> {Map.get(s, {:fixture, name}, 0), Map.update(s, {:fixture, name}, 1, &(&1 + 1))} end)
    Enum.at(rs, min(i, length(rs) - 1))
  end

  defp pick(_fixture, _name, _opts), do: nil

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
  defp route(conn, "POST", ["completions", "chat" | _], body, o), do: chat(conn, :oa, decode(body), o)
  defp route(conn, "POST", ["generate", "custom" | _], body, o), do: chat(conn, :ck, decode(body), o)
  defp route(conn, "POST", ["responses" | _], body, o), do: chat(conn, :rs, decode(body), o)
  defp route(conn, "POST", ["count_tokens", "messages" | _], body, _o), do: count(conn, body)
  defp route(conn, "POST", ["messages" | _], body, o), do: chat(conn, :an, decode(body), o)
  defp route(conn, "POST", ["cachedContents" | _], body, o), do: gm_cache_create(conn, decode(body), o)
  defp route(conn, "POST", ["embeddings" | _], body, _o), do: embeddings(conn, decode(body))
  defp route(conn, "POST", ["rerank" | _], body, _o), do: rerank(conn, decode(body))
  defp route(conn, "POST", ["moderations" | _], body, _o), do: moderations(conn, decode(body))
  defp route(conn, "POST", ["generations", "images" | _], body, _o), do: images(conn, decode(body))
  defp route(conn, "POST", ["speech", "audio" | _], body, _o), do: speech(conn, decode(body))
  defp route(conn, "POST", ["transcriptions", "audio" | _], body, _o), do: transcribe(conn, body)
  defp route(conn, "POST", ["decisions" | _], body, _o), do: decisions(conn, decode(body))
  defp route(conn, "POST", ["interactions" | _], body, _o), do: interactions(conn, decode(body))
  defp route(conn, "POST", ["videos" | _], body, o), do: video_submit(conn, decode(body), o)
  defp route(conn, "GET", ["content", id, "videos" | _], _b, o), do: video_content(conn, id, o)
  defp route(conn, "GET", [id, "videos" | _], _b, o), do: video_poll(conn, id, o)
  defp route(conn, "DELETE", [id, "videos" | _], _b, o), do: video_cancel(conn, id, o)
  defp route(conn, "GET", ["realtime" | _], _b, o), do: realtime(conn, :oa, conn.query_params["model"], o)

  defp route(conn, "GET", ["google.ai.generativelanguage." <> _, "ws" | _], _b, o),
    do: realtime(conn, :gm, nil, o)

  defp route(conn, "GET", ["api.json" | _], _b, _o), do: fixture(conn, "models_dev.json")
  defp route(conn, "GET", ["models" | _], _b, _o), do: models(conn)
  defp route(conn, "GET", ["key" | _], _b, _o), do: json(conn, 200, %{data: %{label: "mock"}})

  defp route(conn, "POST", ["search" | _], body, _o) do
    req = decode(body)
    q = req["query"] || req["q"] || ""
    rs = search_results(q, req["numResults"] || req["max_results"] || req["num"])

    json(conn, 200, %{
      results: Enum.map(rs, &%{title: &1.title, url: &1.url, text: &1.snippet, content: &1.snippet}),
      organic: Enum.map(rs, &%{title: &1.title, link: &1.url, snippet: &1.snippet})
    })
  end

  defp route(conn, "GET", ["search", "web" | _], _b, _o) do
    rs = search_results(conn.query_params["q"] || "", count(conn.query_params["count"]))
    json(conn, 200, %{web: %{results: Enum.map(rs, &%{title: &1.title, url: &1.url, description: &1.snippet})}})
  end

  defp route(conn, "GET", ["search" | _], _b, _o) do
    rs = search_results(conn.query_params["q"] || "", nil)
    json(conn, 200, %{results: Enum.map(rs, &%{title: &1.title, url: &1.url, content: &1.snippet})})
  end

  defp route(conn, "GET", [name, "media" | _], _b, _o) do
    {type, bytes} =
      if String.ends_with?(name, ".pdf"),
        do: {"application/pdf", "%PDF-1.4 mock"},
        else: {"image/png", <<137, 80, 78, 71, 13, 10, 26, 10, "mock">>}

    conn |> put_resp_header("content-type", type) |> send_resp(200, bytes)
  end

  defp route(conn, "POST", rev, body, o) do
    case gemini(rev) do
      {model, "batchGenerateContent"} -> gm_batch_submit(conn, model, decode(body), o)
      {model, action} -> gm(conn, model, action, decode(body), o)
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

  # a models.dev-shaped `api.json` (the catalog import's source, 04 §6.1)
  defp fixture(conn, name) do
    case File.read(Path.join(@fixtures, name)) do
      {:ok, body} -> conn |> put_resp_content_type("application/json") |> send_resp(200, body)
      {:error, _} -> json(conn, 404, %{error: %{message: "no fixture"}})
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

  defp search_results(q, n) do
    [
      %{title: "Result for " <> q, url: "https://ket.example/docs", snippet: "Ket is a self-hosted platform."},
      %{title: "Mock two", url: "https://mock.example/two", snippet: "The second mock result."},
      %{title: "Mock three", url: "https://mock.example/three", snippet: "The third mock result."}
    ]
    |> Enum.take(if(is_integer(n) and n > 0, do: n, else: 3))
  end

  defp count(nil), do: nil
  defp count(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> nil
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

  defp chat(conn, :oa, %{"modalities" => ms} = req, o) when is_list(ms) do
    if "image" in ms, do: or_image(conn, knobs(conn, req["model"]), req), else: chat(conn, :oa, Map.delete(req, "modalities"), o)
  end

  defp chat(conn, fmt, req, o) do
    model = req["model"]
    k = conn |> knobs(model) |> cache(fmt, req, o)
    # a `mock_status` body field fails one request of a batch (04 §25.6)
    k = if s = req["mock_status"], do: Map.put(k, "status", to_string(s)), else: k
    stream = req["stream"] == true

    case rejected(fmt, k, req) do
      nil -> chat_reply(conn, fmt, model, k, stream, req)
      param -> unsupported_param(conn, param)
    end
  end

  # `reject=max_tokens,temperature`: an OpenAI-format body holding one of them gets OpenAI's own 400
  defp rejected(:oa, %{"reject" => list}, req),
    do: list |> String.split(",", trim: true) |> Enum.find(&rejects?(&1, req))

  defp rejected(_fmt, _k, _req), do: nil

  # OpenAI refuses function tools with a reasoning effort on chat completions (not `none`, not without tools); no
  # reasoning_effort is the model's default effort, refused too
  defp rejects?("reasoning_effort", req),
    do: match?([_ | _], req["tools"]) and req["reasoning_effort"] != "none"

  defp rejects?(param, req), do: Map.has_key?(req, param)

  defp unsupported_param(conn, "reasoning_effort" = param) do
    message =
      "Function tools with reasoning_effort are not supported for this model in /v1/chat/completions. " <>
        "To use function tools, use /v1/responses or set reasoning_effort to 'none'."

    json(conn, 400, %{error: %{message: message, type: "invalid_request_error", param: param, code: nil}})
  end

  defp unsupported_param(conn, param) do
    {code, message} =
      if param in ["temperature", "top_p"],
        do:
          {"unsupported_value",
           "Unsupported value: '#{param}' does not support 0 with this model. Only the default (1) value is supported."},
        else:
          {"unsupported_parameter",
           "Unsupported parameter: '#{param}' is not supported with this model." <>
             if(param == "max_tokens", do: " Use 'max_completion_tokens' instead.", else: "")}

    json(conn, 400, %{error: %{message: message, type: "invalid_request_error", param: param, code: code}})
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

  defp gm(conn, model, action, req, o) do
    k = conn |> knobs(model) |> cache(:gm, req, o)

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
      (max = int(k, "max_context", 0)) > 0 and est(req) > max -> error(conn, fmt, 400, k)
      stream -> stream_reply(conn, fmt, model, k, req)
      true -> json(conn, 200, whole(fmt, model, k, req))
    end
  end

  # --- prompt cache ---------------------------------------------------------------------------------------------

  # `_cache` = {read, write} prompt tokens, computed once per request
  defp cache(k, fmt, req, o) do
    input = est(req)

    stored =
      case req["cachedContent"] do
        name when is_binary(name) -> Agent.get(o.jobs, &Map.get(&1, {:gm_cache, name}, 0))
        _ -> 0
      end

    {read, write} =
      if k["cache"] == "1" do
        prompt = Map.take(req, ~w(messages system tools input instructions contents systemInstruction))
        h = :erlang.phash2(prompt)
        seen = Agent.get_and_update(o.jobs, &{Map.has_key?(&1, {:seen, h}), Map.put(&1, {:seen, h}, true)})
        marked = String.contains?(JSON.encode!(req), "cache_control")

        cond do
          seen -> {max(input - 1, 0), 0}
          fmt == :an or marked -> {0, max(input - 1, 0)}
          true -> {0, 0}
        end
      else
        {0, 0}
      end

    Map.put(k, "_cache", {int(k, "cached", read) + stored, int(k, "cache_write", write), stored})
  end

  defp gm_cache_create(conn, req, o) do
    name = "cachedContents/mock-#{System.unique_integer([:positive])}"
    tokens = est(Map.drop(req, ["model", "ttl"]))
    Agent.update(o.jobs, &Map.put(&1, {:gm_cache, name}, tokens))
    json(conn, 200, %{name: name, model: req["model"], usageMetadata: %{totalTokenCount: tokens}})
  end


  # the text of the last user turn in each format (string content or text parts)
  defp last_user(:gm, req) do
    case req["contents"] do
      [_ | _] = cs -> parts_text(List.last(cs)["parts"])
      _ -> ""
    end
  end

  defp last_user(:rs, %{"input" => s}) when is_binary(s), do: s
  defp last_user(:rs, %{"input" => [_ | _] = items}), do: content_text(List.last(items)["content"])

  defp last_user(_fmt, %{"messages" => [_ | _] = ms}) do
    case ms |> Enum.filter(&(&1["role"] == "user")) |> List.last() do
      nil -> ""
      m -> content_text(m["content"])
    end
  end

  defp last_user(_fmt, _req), do: ""

  defp content_text(s) when is_binary(s), do: s
  defp content_text(parts) when is_list(parts), do: parts_text(parts)
  defp content_text(_), do: ""

  defp parts_text(parts) when is_list(parts), do: for(%{"text" => t} <- parts, is_binary(t), into: "", do: t)
  defp parts_text(_), do: ""

  defp text(%{"reply" => r}), do: r
  defp text(k), do: binary_part(String.duplicate("tok ", 64), 0, min(int(k, "chunk_bytes", 4), 256))

  defp usage(fmt, k, req) do
    {read, write, stored} = Map.get(k, "_cache", {0, 0, 0})
    input = est(req) + stored
    output = int(k, "chunks", 5)

    case fmt do
      :oa ->
        u = %{prompt_tokens: input, completion_tokens: output, total_tokens: input + output}
        u = if read + write > 0, do: Map.put(u, :prompt_tokens_details, %{cached_tokens: read, cache_write_tokens: write}), else: u
        if c = k["cost"], do: Map.put(u, :cost, elem(Float.parse(c), 0)), else: u

      :rs ->
        u = %{input_tokens: input, output_tokens: output, total_tokens: input + output}
        if read > 0, do: Map.put(u, :input_tokens_details, %{cached_tokens: read}), else: u

      :an ->
        u = %{input_tokens: max(input - read - write, 0), output_tokens: output}
        if read + write > 0, do: Map.merge(u, %{cache_read_input_tokens: read, cache_creation_input_tokens: write}), else: u

      :gm ->
        u = %{promptTokenCount: input, candidatesTokenCount: output, totalTokenCount: input + output}
        if read > 0, do: Map.put(u, :cachedContentTokenCount, read), else: u

      :ck ->
        %{in: input, out: output}
    end
  end

  defp est(req), do: max(div(byte_size(JSON.encode!(req)), 4), 1)

  @thought "mock thought"
  @tool_args ~s({"city":"Paris"})

  defp whole(fmt, model, k, req) do
    case decision(fmt, k, req) do
      nil -> plain(fmt, model, k, req)
      answer -> structured(fmt, model, k, req, answer)
    end
  end

  # the {choice, confidence} a structured-output request asked for, or nil
  defp decision(fmt, k, req) do
    schema =
      case fmt do
        :oa -> get_in(req, ["response_format", "json_schema", "schema"])
        :an -> if get_in(req, ["tool_choice", "type"]) == "tool", do: get_in(req, ["tools", Access.at(0), "input_schema"])
        :gm -> get_in(req, ["generationConfig", "responseSchema"])
        _ -> nil
      end

    case schema do
      # the satisfaction judge (04 §13.3): `satisfaction` knob, default 4
      %{"properties" => %{"satisfaction" => _}} ->
        %{"satisfaction" => String.to_integer(Map.get(k, "satisfaction", "4")), "reasons" => ["mock judge"]}

      %{"properties" => %{"choice" => c}} -> choice_answer(c, k)
      %{"properties" => %{} = qs} when map_size(qs) > 0 -> question_answers(qs, k)
      _ -> nil
    end
  end

  # Ket's translated decisions (04 §24.7): every question object gets an `answer` of its schema type
  defp question_answers(qs, k) do
    if Enum.all?(qs, fn {_, q} -> is_map(q["properties"]) and is_map(q["properties"]["answer"]) end) do
      {conf, _} = Float.parse(Map.get(k, "confidence", "0.9"))

      Map.new(qs, fn {name, q} ->
        a = q["properties"]["answer"]

        answer =
          case String.downcase(a["type"] || "") do
            "boolean" -> Map.get(k, "choice", "true") == "true"
            "number" -> 0.5
            "object" -> %{"x_min" => 0.0, "y_min" => 0.0, "x_max" => 0.5, "y_max" => 0.5}
            _ -> if k["choice"] in (a["enum"] || []), do: k["choice"], else: hd(a["enum"] || ["mock"])
          end

        {name, %{"answer" => answer, "confidence" => conf}}
      end)
    end
  end

  defp choice_answer(c, k) do
    {conf, _} = Float.parse(Map.get(k, "confidence", "0.9"))

    choice =
      cond do
        String.downcase(c["type"] || "") == "boolean" -> Map.get(k, "choice", "true") == "true"
        k["choice"] -> k["choice"]
        true -> hd(c["enum"] || ["none"])
      end

    %{"choice" => choice, "confidence" => conf}
  end

  defp structured(fmt, model, k, req, answer) do
    u = if k["no_usage"] == "1", do: nil, else: usage(fmt, k, req)
    text = JSON.encode!(answer)

    case fmt do
      :oa ->
        %{id: "chatcmpl-mock", object: "chat.completion", created: 0, model: model,
          choices: [%{index: 0, message: %{role: "assistant", content: text}, finish_reason: "stop"}], usage: u}

      :an ->
        %{id: "msg_mock", type: "message", role: "assistant", model: model, stop_reason: "tool_use", usage: u,
          content: [%{type: "tool_use", id: "toolu_mock", name: get_in(req, ["tool_choice", "name"]), input: answer}]}

      :gm ->
        %{candidates: [%{content: %{role: "model", parts: [%{text: text}]}, finishReason: "STOP", index: 0}],
          usageMetadata: u, modelVersion: model}
    end
  end

  defp plain(fmt, model, k, req) do
    body = fmt |> whole_base(model, k, req) |> whole_extras(fmt, k["think"] == "1", k["tools"] == "1")

    if fmt == :gm and k["code"] == "1",
      do: update_in(body, [:candidates, Access.at(0), :content, :parts], &(&1 ++ [%{executableCode: %{language: "PYTHON", code: "1"}}])),
      else: body
  end

  defp whole_extras(body, _fmt, false, false), do: body

  defp whole_extras(body, :oa, think, tools) do
    update_in(body, [:choices, Access.at(0)], fn c ->
      msg = c.message

      msg =
        if think,
          do:
            Map.merge(msg, %{
              reasoning: @thought,
              reasoning_details: [%{type: "reasoning.text", text: @thought, signature: "sig-mock", format: "unknown", index: 0}]
            }),
          else: msg

      msg =
        if tools,
          do:
            Map.put(msg, :tool_calls, [
              %{id: "call_mock", type: "function", function: %{name: "get_weather", arguments: @tool_args}}
            ]),
          else: msg

      %{c | message: msg, finish_reason: if(tools, do: "tool_calls", else: c.finish_reason)}
    end)
  end

  defp whole_extras(body, :rs, think, tools) do
    pre = if think, do: [%{type: "reasoning", id: "rs_mock", summary: [%{type: "summary_text", text: @thought}], encrypted_content: "enc-mock"}], else: []

    post =
      if tools,
        do: [%{type: "function_call", id: "fc_mock", call_id: "call_mock", name: "get_weather", arguments: @tool_args, status: "completed"}],
        else: []

    %{body | output: pre ++ body.output ++ post}
  end

  defp whole_extras(body, :an, think, tools) do
    pre = if think, do: [%{type: "thinking", thinking: @thought, signature: "sig-mock"}], else: []
    post = if tools, do: [%{type: "tool_use", id: "toolu_mock", name: "get_weather", input: %{city: "Paris"}}], else: []
    %{body | content: pre ++ body.content ++ post, stop_reason: if(tools, do: "tool_use", else: body.stop_reason)}
  end

  defp whole_extras(body, :gm, think, tools) do
    update_in(body, [:candidates, Access.at(0), :content, :parts], fn parts ->
      pre = if think, do: [%{text: @thought, thought: true}], else: []

      post =
        if tools,
          do: [%{functionCall: %{name: "get_weather", args: %{city: "Paris"}}, thoughtSignature: "sig-mock"}],
          else: []

      pre ++ parts ++ post
    end)
  end

  # the `content` knob, split into `chunks` pieces for a stream
  defp pieces(k) do
    n = int(k, "chunks", 5)

    case k["content"] do
      nil ->
        List.duplicate(text(k), n)

      c ->
        size = max(div(String.length(c) + n - 1, n), 1)
        c |> String.graphemes() |> Enum.chunk_every(size) |> Enum.map(&Enum.join/1)
    end
  end

  defp whole_base(fmt, model, k, req) do
    content =
      cond do
        k["guard"] == "1" -> guard(last_user(fmt, req))
        k["echo"] == "1" -> last_user(fmt, req)
        k["content"] -> k["content"]
        true -> String.duplicate(text(k), int(k, "chunks", 5))
      end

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
    # echo=1: the last user message's text as one delta
    k = if k["echo"] == "1", do: Map.merge(k, %{"content" => last_user(fmt, req), "chunks" => "1"}), else: k
    fail_after = int(k, "fail_after", -1)
    u = if k["no_usage"] == "1", do: nil, else: usage(fmt, k, req)
    include_usage = fmt != :oa or get_in(req, ["stream_options", "include_usage"]) == true

    think = k["think"] == "1"
    tools = k["tools"] == "1"

    {:ok, conn} = send_events(conn, start_events(fmt, model, u, think))
    {:ok, conn} = send_events(conn, think_events(fmt, model, think))
    {:ok, conn} = send_events(conn, text_open(fmt, think))

    k
    |> pieces()
    |> Enum.with_index(1)
    |> Enum.each(fn {piece, i} ->
      if i > 1, do: wait(k, "chunk_ms")
      if fail_after >= 0 and i > fail_after, do: die()
      send_events(conn, delta_events(fmt, model, piece, think))
    end)

    if fail_after >= 0, do: die()

    {:ok, conn} = send_events(conn, tool_events(fmt, model, tools, think))
    {:ok, conn} = send_events(conn, end_events(fmt, model, u, include_usage, tools, think))
    conn
  end

  # the handler process owns the socket: killing it drops the connection without the closing chunk
  defp die, do: Process.exit(self(), :kill)

  # the client (Ket) went away, e.g. a cancelled abort: stop quietly instead of crashing the handler
  defp chunk!(conn, data) do
    case chunk(conn, data) do
      {:ok, conn} -> {:ok, conn}
      {:error, _} -> die()
    end
  end

  # `:done` is OpenAI's `data: [DONE]` tail
  defp send_events(conn, events) do
    Enum.reduce(events, {:ok, conn}, fn
      :done, {:ok, conn} ->
        chunk!(conn, "data: [DONE]\n\n")

      {event, data}, {:ok, conn} ->
        data = data |> Map.put(:mock_ts, System.os_time(:microsecond)) |> JSON.encode!()

        frame =
          if event,
            do: ["event: ", event, "\ndata: ", data, "\n\n"],
            else: ["data: ", data, "\n\n"]

        chunk!(conn, frame)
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

  defp start_events(:oa, model, _u, _think), do: [{nil, oa_chunk(model, %{role: "assistant", content: ""}, nil)}]

  defp start_events(:rs, model, _u, _think),
    do: [{"response.created", %{type: "response.created", response: %{id: "resp_mock", model: model, status: "in_progress"}}}]

  defp start_events(:an, model, u, _think) do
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
           usage: %{
             input_tokens: input,
             output_tokens: 1,
             cache_read_input_tokens: (u && u[:cache_read_input_tokens]) || 0,
             cache_creation_input_tokens: (u && u[:cache_creation_input_tokens]) || 0
           }
         }
       }},
      {"ping", %{type: "ping"}}
    ]
  end

  defp start_events(:gm, _model, _u, _think), do: []
  defp start_events(:ck, _model, _u, _think), do: []

  # Anthropic content-block index of the text block (the thinking block is 0 when present)
  defp ti(think), do: if(think, do: 1, else: 0)

  defp text_open(:an, think),
    do: [{"content_block_start", %{type: "content_block_start", index: ti(think), content_block: %{type: "text", text: ""}}}]

  defp text_open(_fmt, _think), do: []

  defp think_events(_fmt, _model, false), do: []
  defp think_events(:oa, model, true), do: [{nil, oa_chunk(model, %{reasoning: @thought}, nil)}]

  defp think_events(:rs, _model, true),
    do: [
      {"response.output_item.added", %{type: "response.output_item.added", output_index: 0, item: %{type: "reasoning", id: "rs_mock", summary: []}}},
      {"response.reasoning_summary_text.delta",
       %{type: "response.reasoning_summary_text.delta", item_id: "rs_mock", output_index: 0, summary_index: 0, delta: @thought}},
      {"response.output_item.done",
       %{
         type: "response.output_item.done",
         output_index: 0,
         item: %{type: "reasoning", id: "rs_mock", summary: [%{type: "summary_text", text: @thought}], encrypted_content: "enc-mock"}
       }}
    ]

  defp think_events(:an, _model, true),
    do: [
      {"content_block_start", %{type: "content_block_start", index: 0, content_block: %{type: "thinking", thinking: "", signature: ""}}},
      {"content_block_delta", %{type: "content_block_delta", index: 0, delta: %{type: "thinking_delta", thinking: @thought}}},
      {"content_block_delta", %{type: "content_block_delta", index: 0, delta: %{type: "signature_delta", signature: "sig-mock"}}},
      {"content_block_stop", %{type: "content_block_stop", index: 0}}
    ]

  defp think_events(:gm, model, true),
    do: [{nil, %{candidates: [%{content: %{role: "model", parts: [%{text: @thought, thought: true}]}, index: 0}], modelVersion: model}}]

  defp tool_events(_fmt, _model, false, _think), do: []

  defp tool_events(:oa, model, true, _think) do
    start = %{index: 0, id: "call_mock", type: "function", function: %{name: "get_weather", arguments: ""}}

    [
      {nil, oa_chunk(model, %{tool_calls: [start]}, nil)},
      {nil, oa_chunk(model, %{tool_calls: [%{index: 0, function: %{arguments: ~s({"city":)}}]}, nil)},
      {nil, oa_chunk(model, %{tool_calls: [%{index: 0, function: %{arguments: ~s("Paris"})}}]}, nil)}
    ]
  end

  defp tool_events(:rs, _model, true, think) do
    i = if think, do: 2, else: 1
    item = %{type: "function_call", id: "fc_mock", call_id: "call_mock", name: "get_weather", arguments: ""}

    [
      {"response.output_item.added", %{type: "response.output_item.added", output_index: i, item: Map.put(item, :status, "in_progress")}},
      {"response.function_call_arguments.delta",
       %{type: "response.function_call_arguments.delta", item_id: "fc_mock", output_index: i, delta: ~s({"city":)}},
      {"response.function_call_arguments.delta",
       %{type: "response.function_call_arguments.delta", item_id: "fc_mock", output_index: i, delta: ~s("Paris"})}},
      {"response.output_item.done",
       %{type: "response.output_item.done", output_index: i, item: %{item | arguments: @tool_args} |> Map.put(:status, "completed")}}
    ]
  end

  defp tool_events(:an, _model, true, think) do
    i = ti(think) + 1

    [
      {"content_block_start",
       %{type: "content_block_start", index: i, content_block: %{type: "tool_use", id: "toolu_mock", name: "get_weather", input: %{}}}},
      {"content_block_delta", %{type: "content_block_delta", index: i, delta: %{type: "input_json_delta", partial_json: ~s({"city":)}}},
      {"content_block_delta", %{type: "content_block_delta", index: i, delta: %{type: "input_json_delta", partial_json: ~s("Paris"})}}},
      {"content_block_stop", %{type: "content_block_stop", index: i}}
    ]
  end

  defp tool_events(:gm, model, true, _think),
    do: [
      {nil,
       %{
         candidates: [
           %{
             content: %{role: "model", parts: [%{functionCall: %{name: "get_weather", args: %{city: "Paris"}}, thoughtSignature: "sig-mock"}]},
             index: 0
           }
         ],
         modelVersion: model
       }}
    ]

  defp delta_events(:oa, model, t, _think), do: [{nil, oa_chunk(model, %{content: t}, nil)}]

  defp delta_events(:rs, _model, t, _think),
    do: [{"response.output_text.delta", %{type: "response.output_text.delta", output_index: 0, content_index: 0, delta: t}}]

  defp delta_events(:an, _model, t, think),
    do: [{"content_block_delta", %{type: "content_block_delta", index: ti(think), delta: %{type: "text_delta", text: t}}}]

  defp delta_events(:ck, _model, t, _think), do: [{"token", %{t: t}}]

  defp delta_events(:gm, model, t, _think),
    do: [{nil, %{candidates: [%{content: %{role: "model", parts: [%{text: t}]}, index: 0}], modelVersion: model}}]

  defp end_events(:oa, model, u, include_usage, tools, _think) do
    last = [{nil, oa_chunk(model, %{}, if(tools, do: "tool_calls", else: "stop"))}]
    usage = if u && include_usage, do: [{nil, %{oa_chunk(model, %{}, nil, %{usage: u}) | choices: []}}], else: []
    last ++ usage ++ [:done]
  end

  defp end_events(:rs, model, u, _, _tools, _think),
    do: [
      {"response.completed",
       %{type: "response.completed", response: %{id: "resp_mock", model: model, status: "completed", usage: u}}}
    ]

  defp end_events(:an, _model, u, _, tools, think),
    do: [
      {"content_block_stop", %{type: "content_block_stop", index: ti(think)}},
      {"message_delta",
       %{
         type: "message_delta",
         delta: %{stop_reason: if(tools, do: "tool_use", else: "end_turn")},
         usage: %{output_tokens: (u && u.output_tokens) || 0}
       }},
      {"message_stop", %{type: "message_stop"}}
    ]

  defp end_events(:ck, _model, u, _, _tools, _think), do: [{"done", %{stop: "done", tokens: u}}]

  defp end_events(:gm, model, u, _, _tools, _think),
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
    bow = knobs(conn, req["model"])["embed"] == "bow"

    data =
      inputs
      |> Enum.with_index()
      |> Enum.map(fn {text, i} ->
        %{object: "embedding", index: i, embedding: if(bow, do: bow(text), else: vector(3))}
      end)

    tokens = est(req)
    json(conn, 200, %{object: "list", data: data, model: req["model"], usage: %{prompt_tokens: tokens, total_tokens: tokens}})
  end

  # bag of words: one dimension per crc32(word) rem 256, L2-normalized
  defp bow(text) when is_binary(text) do
    counts =
      text
      |> String.downcase()
      |> String.split(~r/[^a-z0-9]+/, trim: true)
      |> Enum.frequencies_by(&rem(:erlang.crc32(&1), 256))

    norm = counts |> Map.values() |> Enum.map(&(&1 * &1)) |> Enum.sum() |> :math.sqrt()
    for d <- 0..255, do: if(norm == 0, do: 0.0, else: Map.get(counts, d, 0) / norm)
  end

  defp bow(_), do: List.duplicate(0.0, 256)

  defp terms do
    {:ok, raw} = File.read(Path.join([@fixtures, "guardrails", "mock_terms.json"]))
    JSON.decode!(raw)
  end

  defp has_term?(text, kind) do
    t = String.downcase(text)
    Enum.any?(terms()[kind], &String.contains?(t, &1))
  end

  defp guard(text),
    do: if(has_term?(text, "unsafe") or has_term?(text, "injection"), do: "unsafe\nS1", else: "safe")

  defp moderations(conn, req) do
    results =
      for input <- List.wrap(req["input"]) do
        text = if is_binary(input), do: input, else: input["text"] || ""
        flagged = has_term?(text, "unsafe")
        score = if flagged, do: 0.91, else: 0.01
        cats = %{"violence" => score, "harassment" => 0.01, "self-harm" => 0.01}
        %{flagged: flagged, categories: Map.new(cats, fn {c, v} -> {c, v > 0.5} end), category_scores: cats}
      end

    json(conn, 200, %{id: "modr-mock", model: req["model"] || "omni-moderation-latest", results: results})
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
    k = knobs(conn, req["model"])

    answers =
      Map.new(req["questions"] || %{}, fn
        {name, %{"type" => "choice", "criteria" => %{} = criteria} = q} ->
          keys = Map.keys(criteria) |> Enum.sort()
          pick = if k["choice"] in keys, do: k["choice"], else: hd(keys ++ ["none"])
          {conf, _} = Float.parse(Map.get(k, "confidence", "0.9"))
          rest = if length(keys) > 1, do: (1 - conf) / (length(keys) - 1), else: 0.0
          probs = Map.new(keys, &{&1, if(&1 == pick, do: conf, else: rest)})
          {name, %{type: q["type"], probabilities: probs, confidence: conf}}

        {name, q} ->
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

  # --- realtime ---------------------------------------------------------------------------------------------------

  defp realtime(conn, kind, model, o) do
    k = knobs(conn, model)

    authed =
      case kind do
        :oa -> match?(["Bearer " <> _], get_req_header(conn, "authorization"))
        :gm -> get_req_header(conn, "x-goog-api-key") != [] or conn.query_params["key"] != nil
      end

    cond do
      (status = int(k, "status", 0)) >= 400 ->
        json(conn, status, %{error: %{message: "mock refused the session"}})

      not authed ->
        json(conn, 401, %{error: %{message: "missing key"}})

      true ->
        name = Map.get(k, "session", if(kind == :oa, do: "oa_realtime", else: "gm_live"))
        st = %{script: KetMock.Realtime.load(name), notify: o[:notify], close_after: int(k, "close_after", 0), sent: 0}
        upgrade_adapter(conn, :websocket, {KetMock.Realtime, st, [timeout: 60_000, compress: false]})
    end
  end

  defp json(conn, status, body) do
    conn |> put_resp_header("content-type", "application/json") |> send_resp(status, JSON.encode!(body))
  end
end

defmodule KetMock.Realtime do
  @moduledoc """
  The mock's realtime sessions (04 §25.7): replays a fixture of `{"from": "client" | "server", "frame": {...},
  "binary": true?}` lines. Server lines before the first client line go out at connect; each client frame consumes
  the next client line (matched by its `type`, or its top-level keys for Gemini) and answers with the server lines
  up to the next client line. A client frame that does not match gets an `error` frame; frames after the script
  are ignored.
  """
  @behaviour WebSock

  @dir Path.expand("../../fixtures/ai/realtime", __DIR__)

  @doc "The lines of fixture `name` (letters, digits and `_` only)."
  def load(name) do
    if not String.match?(name, ~r/\A[a-z0-9_]{1,64}\z/), do: raise(ArgumentError, "bad session name")

    Path.join(@dir, name <> ".jsonl")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  @impl true
  def init(st) do
    {lead, rest} = Enum.split_while(st.script, &(&1["from"] != "client"))
    push(lead, %{st | script: rest})
  end

  @impl true
  def handle_in({data, opcode: op}, st) do
    frame =
      case JSON.decode(data) do
        {:ok, %{} = m} -> m
        _ -> nil
      end

    if st.notify, do: send(st.notify, {:mock_realtime_in, op, frame})

    case st.script do
      [%{"from" => "client", "frame" => want} | rest] ->
        if key(want) == key(frame) do
          {replies, rest} = Enum.split_while(rest, &(&1["from"] != "client"))
          push(replies, %{st | script: rest})
        else
          msg = "expected #{inspect(key(want))}, got #{inspect(key(frame))}"
          {:push, [{:text, JSON.encode!(%{type: "error", error: %{type: "mock", message: msg}})}], st}
        end

      _ ->
        {:ok, st}
    end
  end

  @impl true
  def handle_control(_frame, st), do: {:ok, st}

  @impl true
  def handle_info(_msg, st), do: {:ok, st}

  @impl true
  def terminate(reason, st) do
    if st.notify, do: send(st.notify, {:mock_realtime_closed, reason})
    :ok
  end

  defp key(%{"type" => t}), do: t
  defp key(%{} = m), do: m |> Map.keys() |> Enum.sort()
  defp key(_), do: nil

  defp push(lines, st) do
    frames = Enum.map(lines, &{if(&1["binary"], do: :binary, else: :text), JSON.encode!(&1["frame"])})
    left = if st.close_after > 0, do: st.close_after - st.sent, else: nil

    cond do
      left != nil and length(frames) >= left ->
        {:stop, :normal, {1011, "mock failure"}, Enum.take(frames, left), %{st | sent: st.close_after}}

      frames == [] ->
        {:ok, st}

      true ->
        {:push, frames, %{st | sent: st.sent + length(frames)}}
    end
  end
end
