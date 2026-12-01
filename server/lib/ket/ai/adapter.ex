defmodule Ket.AI.Adapter do
  @moduledoc """
  One adapter per built-in apiType (04 §4.2): `Ket.AI.Adapter.{OpenAI, OpenRouter, Anthropic, Google}`. An adapter
  says which wire formats a provider serves natively per model kind (`formats/3`, the §24.1 table), builds the
  upstream request (`build/3`), classifies upstream errors (`classify_error/3`, §7.7), describes the provider's prompt
  cache (`cache_profile/2`, read by #77) and runs the half-open probe (`health_probe/1`).

  As built (Milestone D): `build/3` returns a plain `t:request/0` map instead of a `%Finch.Request{}`, because the
  relay is `Ket.AI.Relay` on `Mint.HTTP1` (§3.3 step 9). `custom` providers are not in this table: their conversion
  script replaces `build/3` (`Ket.AI.Adapter.Custom`, #139).

  Formats: chat `:oa_chat | :oa_resp | :an_msg | :gm_gen`; other kinds `:oa_embed`, `:gm_embed`, `:rerank`,
  `:oa_image`, `:gm_image`, `:oa_video`, `:oa_speech`, `:gm_tts`, `:oa_transcribe`, `:or_stt`, `:gm_stt`,
  `:or_decision` (their endpoints arrive with #140 to #143); kind `:realtime` (04 §25.7, #169) is `:oa_realtime`
  (OpenAI Realtime) or `:gm_live` (Gemini Live), whose upstream WebSocket the optional `realtime/2` callback builds.

  As built (#140): `formats/4` is what the proxy and the alias checks ask (the adapter's `formats/3` plus `:rerank`
  on an `openai` server whose catalog row has the `supports_rerank` capability); `translate_response/3` converts a
  translated non-chat answer back to the client shape (Google `batchEmbedContents` → OpenAI embeddings).

  As built (#141): images are `:oa_image` passthrough (openai, openrouter), `:gm_image` (Google `generateContent`
  with an image part) and `:or_image` (OpenRouter chat completions with `modalities`, provider setting
  `image_route: "chat"`); the translated two make one call per image (`calls/2`) and come back through
  `translate_response/3`.

  As built (#143): transcriptions go to `openai` as multipart (`multipart/1`), to `openrouter` as JSON
  (`transcription_json/1`) and to `google` as `generateContent` (`translate_response(:gm_stt, …)` back to `{text}`);
  speech to `openai`/`openrouter` is passthrough, to `google` the Interactions API (`Ket.AI.Adapter.Google`).
  """
  alias Ket.AI.Adapter.{Anthropic, Google, OpenAI, OpenRouter}
  alias Ket.AI.{Attempt, Audio, ParamCorrections, Probe, Provider, Usage}
  alias Ket.Error
  alias Ket.Scripts.Observe.Redact
  require Logger

  @type kind ::
          :chat | :embedding | :rerank | :image | :video | :tts | :stt | :decision | :realtime
  @type request :: %{
          method: String.t(),
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: iodata()
        }
  @type verdict :: {:retry | :fallback | :fatal, atom(), non_neg_integer() | nil}

  @callback api_type() :: :openrouter | :anthropic | :google | :openai
  @callback formats(Provider.t(), kind(), upstream_model :: String.t()) :: [atom()]
  @callback build(Provider.t(), Attempt.t(), raw :: binary()) ::
              {:ok, request()} | {:error, Error.t()}
  @callback classify_error(status :: pos_integer(), headers :: list(), body :: binary()) ::
              verdict()
  @callback cache_profile(Provider.t(), upstream_model :: String.t()) :: map()
  @callback health_probe(Provider.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  @doc "The upstream WebSocket upgrade (`method` GET, an `http(s)` URL, headers) of a realtime session."
  @callback realtime(Provider.t(), Attempt.t()) :: {:ok, request()} | {:error, Error.t()}
  @optional_callbacks realtime: 2

  @adapters %{
    openai: OpenAI,
    openrouter: OpenRouter,
    anthropic: Anthropic,
    google: Google
  }

  @kinds [:chat, :embedding, :rerank, :image, :video, :tts, :stt, :decision, :realtime]
  @retry_cap_ms 60_000

  @doc "The model kinds of 04 §24.1."
  def kinds, do: @kinds

  @doc "The adapter module of `provider`'s apiType, or `:error` (`custom`)."
  @spec module(Provider.t()) :: {:ok, module()} | :error
  def module(%Provider{api_type: t}), do: Map.fetch(@adapters, t)

  @doc """
  The formats `p` serves for `kind` and `model` (04 §24.1): the adapter's `formats/3`, plus `:rerank` for an `openai`
  server whose catalog `data` lists `supports_rerank`. `[]` for a `custom` provider (its script decides, #139).
  """
  @spec formats(Provider.t(), kind(), String.t(), map() | nil) :: [atom()]
  def formats(p, kind, model, data) do
    case module(p) do
      {:ok, m} -> rerank_capability(m.formats(p, kind, model), p, kind, data)
      :error -> []
    end
  end

  @doc """
  The chat `formats` narrowed for one request's `ingress` format and client `body`
  (`Ket.AI.Adapter.OpenAI.request_formats/4`: tools with reasoning go to OpenAI as Responses).
  """
  @spec request_formats(Provider.t(), atom(), term(), [atom()]) :: [atom()]
  def request_formats(%{api_type: :openai} = p, ingress, body, formats),
    do: OpenAI.request_formats(p, ingress, body, formats)

  def request_formats(_p, _ingress, _body, formats), do: formats

  defp rerank_capability([], %{api_type: :openai}, :rerank, data),
    do: if("supports_rerank" in ((data || %{})["capabilities"] || []), do: [:rerank], else: [])

  defp rerank_capability(fs, _p, _kind, _data), do: fs

  @doc """
  The client-shaped body of a translated non-chat answer (`egress` the upstream format):
  `{body, exact_usage?, extra}`, `extra` optionally carrying the client `content_type` and the raw `usage` object
  (when the client body has none, e.g. a `text` transcript). `ctx`: `model` (the upstream model),
  `est_input_tokens`, `body` (the attempt's body).
  """
  @spec translate_response(atom(), binary() | [binary()], map()) :: {binary(), boolean(), map()}
  def translate_response(:gm_embed, body, ctx) do
    {b, exact} = Google.embeddings_response(body, ctx)
    {b, exact, %{}}
  end

  def translate_response(:gm_stt, body, ctx),
    do: Google.transcription_response(body, ctx)

  # OpenRouter answers a JSON transcription in the OpenAI shape
  def translate_response(:or_stt, body, _ctx), do: {body, true, %{}}

  # images: one body per sequential call (`calls/2`)
  def translate_response(:gm_image, bodies, ctx) do
    {b, exact} = Google.images_response(List.wrap(bodies), ctx)
    {b, exact, %{}}
  end

  def translate_response(:or_image, bodies, ctx) do
    {b, exact} = OpenRouter.images_response(List.wrap(bodies), ctx)
    {b, exact, %{}}
  end

  @doc "A unary translated speech answer: `{:ok, audio, mime, raw_usage | nil}` or `:error` (Google WAV)."
  @spec speech_response(atom(), binary()) :: {:ok, binary(), String.t(), map() | nil} | :error
  def speech_response(:gm_tts, body), do: Google.speech_response(body)

  @doc """
  Feeds a translated speech stream: `{buffer, audio_chunks, raw_usage | nil}` (Google SSE events to PCM; start
  with `""`).
  """
  @spec speech_stream_feed(atom(), binary(), binary()) :: {binary(), [binary()], map() | nil}
  def speech_stream_feed(:gm_tts, buf, bin),
    do: Google.speech_stream_feed(buf, bin)

  @doc """
  A form body (`Ket.AI.Formats` `:oa_transcribe` with `file`, or an image edit with `image` and `mask`) as
  `multipart/form-data` for an OpenAI server: `{content_type, iodata}`. File values (`%{"data", "filename",
  "content_type"}`) become file parts after the plain fields (a list of several as `name[]`); lists go as repeated
  `name[]` fields, numbers and booleans as text; other values are skipped.
  """
  @spec multipart(map()) :: {String.t(), iodata()}
  def multipart(body) do
    boundary = "ket-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    {files, fields} = body |> Enum.sort() |> Enum.split_with(fn {_k, v} -> file_value?(v) end)

    parts =
      for {k, v} <- fields, {name, value} <- form_field(k, v) do
        [
          "--",
          boundary,
          "\r\ncontent-disposition: form-data; name=\"",
          safe_name(name),
          "\"\r\n\r\n",
          value,
          "\r\n"
        ]
      end

    file_parts =
      for {k, v} <- files,
          {name, file} <- file_fields(k, v) do
        [
          "--",
          boundary,
          "\r\ncontent-disposition: form-data; name=\"",
          safe_name(name),
          "\"; filename=\"",
          safe_name(file["filename"]),
          "\"\r\ncontent-type: ",
          safe_type(file["content_type"], file["data"]),
          "\r\n\r\n",
          file["data"],
          "\r\n"
        ]
      end

    {"multipart/form-data; boundary=" <> boundary, [parts, file_parts, "--", boundary, "--\r\n"]}
  end

  defp file_value?(%{"data" => d}) when is_binary(d), do: true
  defp file_value?([%{"data" => d} | _]) when is_binary(d), do: true
  defp file_value?(_), do: false

  defp file_fields(k, [f]), do: [{k, f}]
  defp file_fields(k, l) when is_list(l), do: Enum.map(l, &{k <> "[]", &1})
  defp file_fields(k, f), do: [{k, f}]

  defp form_field(k, l) when is_list(l), do: Enum.flat_map(l, &form_field(k <> "[]", &1))
  defp form_field(k, v) when is_binary(v), do: [{k, v}]
  defp form_field(k, v) when is_integer(v), do: [{k, Integer.to_string(v)}]
  defp form_field(k, v) when is_float(v), do: [{k, Float.to_string(v)}]
  defp form_field(k, v) when is_boolean(v), do: [{k, Atom.to_string(v)}]
  defp form_field(_k, _v), do: []

  # a filename inside a quoted header parameter
  defp safe_name(n) when is_binary(n), do: String.replace(n, ["\"", "\r", "\n", "\\"], "_")
  defp safe_name(_), do: "upload"

  # the client's part content-type goes upstream as a header: only a bare `type/subtype`, else from the bytes
  defp safe_type(ct, data) do
    t = if is_binary(ct), do: ct |> String.split(";") |> hd() |> String.trim(), else: ""
    if t =~ ~r{\A[\w.+-]+/[\w.+-]+\z}, do: t, else: Audio.mime(Audio.detect(data))
  end

  @doc """
  A transcription body as OpenRouter's JSON form (04 §24.6): the file base64-encoded into
  `input_audio: {data, format}`, the other fields unchanged.
  """
  @spec transcription_json(map()) :: map()
  def transcription_json(body) do
    {file, rest} = Map.pop(body, "file")

    Map.put(rest, "input_audio", %{
      "data" => Base.encode64(file["data"]),
      "format" => file["format"]
    })
  end

  @doc "`req` with header `name` (lowercase) set to `value`, replacing any earlier value."
  @spec put_header(request(), String.t(), String.t()) :: request()
  def put_header(req, name, value),
    do: %{req | headers: [{name, value} | List.keydelete(req.headers, name, 0)]}

  @max_image_calls 4

  @doc """
  How many upstream calls one request makes (04 §24.3): a translated image request asks for one image per call, so
  `n > 1` becomes `n` sequential calls, capped at #{@max_image_calls}; everything else is one call.
  """
  @spec calls(atom(), map() | nil) :: pos_integer()
  def calls(format, %{"n" => n})
      when format in [:gm_image, :or_image] and is_integer(n) and n > 1,
      do: min(n, @max_image_calls)

  def calls(_format, _body), do: 1

  @ratios [{1, 1}, {2, 3}, {3, 2}, {3, 4}, {4, 3}, {4, 5}, {5, 4}, {9, 16}, {16, 9}, {21, 9}]

  @doc """
  The aspect ratio (`"16:9"`) closest to an OpenAI `size` (`"1792x1024"`), among the ratios Gemini and OpenRouter
  accept; nil for `auto`, a missing or a malformed size.
  """
  @spec aspect_ratio(term()) :: String.t() | nil
  def aspect_ratio(size) when is_binary(size) do
    with [w, h] <- String.split(size, "x", parts: 2),
         {w, ""} when w > 0 <- Integer.parse(w),
         {h, ""} when h > 0 <- Integer.parse(h) do
      r = :math.log(w / h)
      {a, b} = Enum.min_by(@ratios, fn {a, b} -> abs(:math.log(a / b) - r) end)
      "#{a}:#{b}"
    else
      _ -> nil
    end
  end

  def aspect_ratio(_), do: nil

  @doc """
  The text instruction a translated image edit or variation sends next to its input images (04 §25.6): the edit's
  prompt, or a fixed "variation" instruction.
  """
  @spec image_prompt(map(), atom()) :: String.t()
  def image_prompt(_b, :variation),
    do: "Create a new variation of this image, keeping its subject, style and composition."

  def image_prompt(b, _edit), do: b["prompt"]

  @doc """
  The OpenAI images answer of translated calls: `results` are `%{images: [{mime, base64}], text, usage}` per call,
  `usage` `{input_tokens, output_tokens, cost_usd}` or nil. Returns `{body, exact_usage?}` (exact when every call
  reported its usage); `usage.cost` is the summed upstream cost when any call reported one.
  """
  @spec images_body([map()], map()) :: {binary(), boolean()}
  def images_body(results, _ctx) do
    data =
      for %{images: images, text: text} <- results,
          {_mime, b64} <- images,
          do:
            if(text != "",
              do: %{"b64_json" => b64, "revised_prompt" => text},
              else: %{"b64_json" => b64}
            )

    reported = for %{usage: {i, o, c}} <- results, do: {nonneg(i), nonneg(o), c}
    input = reported |> Enum.map(&elem(&1, 0)) |> Enum.sum()
    output = reported |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    costs = for {_, _, c} <- reported, is_number(c) and c >= 0, do: c

    usage = %{
      "input_tokens" => input,
      "output_tokens" => output,
      "total_tokens" => input + output
    }

    usage = if costs == [], do: usage, else: Map.put(usage, "cost", Enum.sum(costs))

    body = %{"created" => System.os_time(:second), "data" => data, "usage" => usage}

    {IO.iodata_to_binary(:json.encode(body)),
     reported != [] and length(reported) == length(results)}
  end

  defp nonneg(n) when is_integer(n) and n >= 0, do: n
  defp nonneg(_), do: 0

  # --- shared by the adapters -------------------------------------------------------------------------------------

  @doc "`base` (trailing `/` dropped) joined with `path`."
  @spec join(String.t(), String.t()) :: String.t()
  def join(base, path), do: String.trim_trailing(base, "/") <> path

  @doc "Whether `base`'s path already ends with one of `versions` (e.g. `/v1`), so the adapter must not add it."
  @spec versioned?(String.t(), [String.t()]) :: boolean()
  def versioned?(base, versions) do
    path = (URI.parse(base).path || "") |> String.trim_trailing("/")
    Enum.any?(versions, &String.ends_with?(path, &1))
  end

  @doc """
  A JSON POST: the provider's auth headers (`Ket.AI.Provider.headers/1`), `extra` client headers the adapter
  forwards, and `body` (a map, encoded, or raw bytes).
  """
  @spec post(Provider.t(), String.t(), [{String.t(), String.t()}], map() | binary(), boolean()) ::
          {:ok, request()}
  def post(p, url, extra, body, stream) do
    accept = if stream, do: "text/event-stream", else: "application/json"

    {:ok,
     %{
       method: "POST",
       url: url,
       headers: [{"content-type", "application/json"}, {"accept", accept} | headers(p, extra)],
       body: if(is_map(body), do: :json.encode(body), else: body)
     }}
  end

  @doc "A WebSocket upgrade GET to `url` (an `http(s)` URL) with the provider's headers and `extra` client headers."
  @spec ws(Provider.t(), String.t(), [{String.t(), String.t()}]) :: {:ok, request()}
  def ws(p, url, extra),
    do: {:ok, %{method: "GET", url: url, headers: headers(p, extra), body: ""}}

  # client headers never replace the provider's own (its auth, or a static header)
  defp headers(p, extra) do
    base = Provider.headers(p)
    names = MapSet.new(base, &elem(&1, 0))
    base ++ Enum.reject(extra, fn {k, _} -> MapSet.member?(names, k) end)
  end

  @doc "The body with `model` set to the attempt's upstream model."
  @spec with_model(map(), Attempt.t()) :: map()
  def with_model(body, %Attempt{upstream_model: m}), do: Map.put(body, "model", m)

  @doc "The auto `prompt_cache_key` (04 §8.3) on OA chat bodies whose client set none."
  @spec cache_key(map(), Attempt.t()) :: map()
  def cache_key(body, %Attempt{format: f, prompt_cache_key: k})
      when f in [:oa_chat, :oa_resp] and is_binary(k),
      do: Map.put_new(body, "prompt_cache_key", k)

  def cache_key(body, _attempt), do: body

  @doc """
  OpenAI Chat streams always ask for usage (04 §3.4: `stream_options.include_usage = true`, as OpenRouter does).
  """
  @spec include_usage(map(), Attempt.t()) :: map()
  def include_usage(body, %Attempt{format: :oa_chat, stream: true}) do
    opts = if is_map(body["stream_options"]), do: body["stream_options"], else: %{}
    Map.put(body, "stream_options", Map.put(opts, "include_usage", true))
  end

  def include_usage(body, _attempt), do: body

  @doc """
  The default error classification (04 §7.7): `401/403` → fatal `provider_auth_failed`; `429` → `retry` when
  `retry-after` ≤ 2 s, else `fallback`; connect-like statuses (`408`, `5xx`, `529`) → `fallback`; a `400` saying the
  context is too long → `fallback` with `context_length_exceeded`; any other `4xx` → fatal (passed through).
  """
  @spec classify(pos_integer(), list(), binary()) :: verdict()
  def classify(status, headers, body) do
    ra = retry_after_ms(headers)

    cond do
      status in [401, 403] -> {:fatal, :provider_auth_failed, nil}
      status == 429 -> rate_limited(ra)
      status in [408, 409, 425, 529] or status >= 500 -> {:fallback, :upstream_error, ra}
      status in [400, 413] and context_length?(body) -> {:fallback, :context_length_exceeded, nil}
      true -> {:fatal, :upstream_error, nil}
    end
  end

  defp rate_limited(ra) when ra != nil and ra <= 2_000, do: {:retry, :rate_limited, ra}
  defp rate_limited(ra), do: {:fallback, :rate_limited, ra}

  @context [
    "context_length_exceeded",
    "context length",
    "prompt is too long",
    "maximum context",
    "exceeds the maximum number of tokens",
    "input token count"
  ]

  defp context_length?(body), do: :binary.match(String.downcase(body), @context) != :nomatch

  @type upstream_error :: %{
          message: String.t() | nil,
          code: String.t() | nil,
          param: String.t() | nil,
          type: String.t() | nil
        }

  @doc """
  The provider's own error in an upstream error body: `message`, `code`, `param`, `type` from the OpenAI
  (`error{message, type, param, code}`), Anthropic (`error{type, message}`), Gemini (`error{code, message, status}`)
  or a bare `{message}` envelope, secret-looking values scrubbed, the message capped at 500 characters. nil when the
  body names neither a message nor a code.
  """
  @spec upstream_error(binary() | nil) :: upstream_error() | nil
  def upstream_error(body) when is_binary(body) do
    case Usage.decode(body) do
      %{"error" => %{} = e} -> error_detail(e)
      %{"error" => m} when is_binary(m) -> error_detail(%{"message" => m})
      %{"message" => _} = e -> error_detail(e)
      _ -> nil
    end
  end

  def upstream_error(_body), do: nil

  defp error_detail(e) do
    d = %{
      message: err_text(e["message"], 500),
      code: err_text(e["code"], 64) || err_text(e["status"], 64),
      param: err_text(e["param"], 64),
      type: err_text(e["type"], 64)
    }

    if d.message || d.code, do: d
  end

  defp err_text(v, max) when is_binary(v) and v != "",
    do: v |> Redact.scrub() |> String.slice(0, max)

  defp err_text(v, max) when is_integer(v), do: err_text(Integer.to_string(v), max)
  defp err_text(_v, _max), do: nil

  @doc """
  The Ket error of an upstream answer with status `status` and body `body` from provider `p`: `upstream_error` (or
  `rate_limited` for a 429) whose message is the provider's own (`OpenAI: Unsupported parameter: …`) and whose
  details hold `upstream_status`, `provider` and the provider's `upstream_message` / `upstream_code` /
  `upstream_param` / `upstream_type`; `fallback` is the message when the body names nothing.
  """
  @spec upstream_failure(map(), pos_integer(), binary() | nil, String.t()) :: Error.t()
  def upstream_failure(p, status, body, fallback) do
    code = if status == 429, do: :rate_limited, else: :upstream_error
    base = %{upstream_status: status, provider: p.slug}

    case upstream_error(body) do
      %{} = d ->
        msg = "#{p.name || p.slug}: #{d.message || d.code}"

        details =
          %{
            upstream_message: d.message,
            upstream_code: d.code,
            upstream_param: d.param,
            upstream_type: d.type
          }
          |> Map.reject(fn {_, v} -> is_nil(v) end)
          |> Map.merge(base)

        Error.new(code, msg, details)

      nil ->
        Error.new(code, fallback, base)
    end
  end

  @doc "The one-shot param self-heal of 04 §5.3 (`Ket.AI.Adapter.OpenAI.heal/4`; other apiTypes never heal)."
  @spec heal(map(), Attempt.t(), pos_integer(), binary()) ::
          {:ok, Attempt.t(), String.t()} | :error
  defdelegate heal(p, a, status, body), to: OpenAI

  @doc """
  After a healed attempt succeeded: saves its correction on the provider (`Ket.AI.ParamCorrections.save/4`).
  A no-op for an attempt the self-heal did not change.
  """
  @spec healed(map(), Attempt.t()) :: :ok
  def healed(p, %Attempt{correction: {correction, warning}, upstream_model: m}) do
    ParamCorrections.save(p, m, correction, warning)
  rescue
    # the upstream answered (and is billed); a failed save must not turn that into an error
    e ->
      Logger.warning("ai: saving the auto-correction failed: #{Exception.message(e)}")
      :ok
  end

  def healed(_p, _a), do: :ok

  @doc "The upstream's `retry-after-ms` / `retry-after` (seconds) in ms, capped at 60 s; nil when absent."
  @spec retry_after_ms(list()) :: non_neg_integer() | nil
  def retry_after_ms(headers) do
    ms = header_int(headers, "retry-after-ms")
    s = header_int(headers, "retry-after")

    cond do
      ms -> min(ms, @retry_cap_ms)
      s -> min(s * 1000, @retry_cap_ms)
      true -> nil
    end
  end

  defp header_int(headers, name) do
    with {_, v} <- List.keyfind(headers, name, 0),
         {n, _} when n >= 0 <- Integer.parse(String.trim(v)),
         do: n,
         else: (_ -> nil)
  end

  @doc "The probe of `Ket.AI.Probe` as a `health_probe/1` result."
  @spec probe(Provider.t()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def probe(p) do
    case Probe.run(p, 5_000) do
      %{ok: true, latency_ms: ms} -> {:ok, ms * 1000}
      %{error: e} -> {:error, e}
    end
  end

  @doc "The client header values among `names` (lowercased), to forward on passthrough."
  @spec forward([{String.t(), String.t()}], [String.t()]) :: [{String.t(), String.t()}]
  def forward(client_headers, names), do: Enum.filter(client_headers, fn {k, _} -> k in names end)
end
