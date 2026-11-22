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
  """
  alias Ket.AI.{Attempt, Probe, Provider}
  alias Ket.Error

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
    openai: Ket.AI.Adapter.OpenAI,
    openrouter: Ket.AI.Adapter.OpenRouter,
    anthropic: Ket.AI.Adapter.Anthropic,
    google: Ket.AI.Adapter.Google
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
      {:ok, m} ->
        case m.formats(p, kind, model) do
          [] when kind == :rerank and p.api_type == :openai ->
            if "supports_rerank" in ((data || %{})["capabilities"] || []), do: [:rerank], else: []

          fs ->
            fs
        end

      :error ->
        []
    end
  end

  @doc """
  The client-shaped body of a translated non-chat answer (`egress` the upstream format): `{body, exact_usage?}`.
  `ctx`: `model` (the upstream model), `est_input_tokens`.
  """
  @spec translate_response(atom(), binary(), map()) :: {binary(), boolean()}
  def translate_response(:gm_embed, body, ctx),
    do: Ket.AI.Adapter.Google.embeddings_response(body, ctx)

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
      status == 429 and ra != nil and ra <= 2_000 -> {:retry, :rate_limited, ra}
      status == 429 -> {:fallback, :rate_limited, ra}
      status in [408, 409, 425, 529] or status >= 500 -> {:fallback, :upstream_error, ra}
      status in [400, 413] and context_length?(body) -> {:fallback, :context_length_exceeded, nil}
      true -> {:fatal, :upstream_error, nil}
    end
  end

  @context [
    "context_length_exceeded",
    "context length",
    "prompt is too long",
    "maximum context",
    "exceeds the maximum number of tokens",
    "input token count"
  ]

  defp context_length?(body), do: :binary.match(String.downcase(body), @context) != :nomatch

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
