defmodule Ket.AI.Adapter.Google do
  @moduledoc """
  apiType `google` (04 §4.2): the native Gemini API (not its OpenAI-compatible endpoint, so thought signatures and
  cache control survive), `x-goog-api-key` auth. `base_url` is the host root
  (`https://generativelanguage.googleapis.com`; `/v1beta` is added unless the base ends with `/v1beta` or `/v1`).
  Chat is `gm_gen`: `…/models/<model>:generateContent`, streams `:streamGenerateContent?alt=sse`. The client's bytes
  are forwarded unchanged (the model is in the path, lever L1 of §19). Other kinds per §24.1: embeddings through
  `:batchEmbedContents`, images and STT through `:generateContent`, TTS through the Interactions API **[verify]**.
  Kind `realtime` is Gemini Live (`gm_live`, §25.7): the WebSocket
  `<host>/ws/google.ai.generativelanguage.<v1beta|v1alpha>.GenerativeService.BidiGenerateContent`.
  """
  @behaviour Ket.AI.Adapter

  alias Ket.AI.{Adapter, Usage}
  alias Ket.AI.Adapter.Google.CacheManager

  @impl true
  def api_type, do: :google

  @impl true
  def formats(_p, kind, _model) do
    case kind do
      :chat -> [:gm_gen, :gm_int]
      :embedding -> [:gm_embed]
      :image -> [:gm_image]
      :tts -> [:gm_tts]
      :stt -> [:gm_stt]
      :realtime -> [:gm_live]
      _ -> []
    end
  end

  @impl true
  def build(p, a, raw) do
    case action(a) do
      nil ->
        {:error, Ket.Error.new(:unsupported_feature, "#{p.slug} does not serve #{a.format}")}

      action ->
        base = if Adapter.versioned?(p.base_url, ["/v1beta", "/v1"]), do: "", else: "/v1beta"

        # the Interactions API takes the model in the body (04 §24.5) **[verify]**
        path =
          if a.format in [:gm_tts, :gm_int],
            do: base <> "/interactions",
            else: base <> "/models/" <> URI.encode(a.upstream_model) <> action

        with {:ok, body} <- body(a, raw),
             do: Adapter.post(p, Adapter.join(p.base_url, path), [], body, a.stream)
    end
  end

  defp action(%{format: :gm_gen, op: :count_tokens}), do: ":countTokens"
  defp action(%{format: :gm_gen, stream: true}), do: ":streamGenerateContent?alt=sse"
  defp action(%{format: f}) when f in [:gm_gen, :gm_image, :gm_stt], do: ":generateContent"
  defp action(%{format: :gm_embed}), do: ":batchEmbedContents"
  defp action(%{format: f}) when f in [:gm_tts, :gm_int], do: ":interactions"
  defp action(_), do: nil

  # Gemini chat bodies are forwarded as they came; embeddings are translated from the OpenAI shape (04 §24.2)
  defp body(%{format: :gm_embed, body: b, upstream_model: m}, _raw), do: embed_request(b, m)
  defp body(%{format: :gm_image, body: b, op: op}, _raw), do: {:ok, image_request(b, op)}
  # Interactions ingress (04 §25.6): the client's body with the upstream model
  defp body(%{format: :gm_int, body: b} = a, _raw) when is_map(b),
    do: {:ok, Adapter.with_model(b, a)}

  defp body(%{format: :gm_stt, body: b, op: :translate}, _raw),
    do: {:ok, transcription_request(b, :translate)}

  defp body(%{format: :gm_tts} = a, _raw),
    do: {:ok, speech_request(a.body, a.upstream_model, a.stream)}

  defp body(%{format: :gm_stt, body: b}, _raw), do: {:ok, transcription_request(b, :transcribe)}
  defp body(%{body: body}, _raw) when is_map(body), do: {:ok, body}
  defp body(_a, raw), do: {:ok, raw}

  # Voyage-style `input_type` maps to Gemini's task type
  @task_types %{"query" => "RETRIEVAL_QUERY", "document" => "RETRIEVAL_DOCUMENT"}

  @google_batch_max 100

  defp embed_request(b, model) do
    input = b["input"]

    cond do
      b["encoding_format"] == "base64" ->
        unsupported("encoding_format base64 is not served by Google embeddings")

      not (is_binary(input) or (is_list(input) and Enum.all?(input, &is_binary/1))) ->
        unsupported("token-array input is not served by Google embeddings")

      # shortcut: Gemini's batchEmbedContents takes at most 100 requests; chunk across calls if clients need more
      is_list(input) and length(input) > @google_batch_max ->
        {:error,
         Ket.Error.new(
           :invalid_input,
           "Google embeddings take at most #{@google_batch_max} inputs"
         )}

      true ->
        req =
          %{"model" => "models/" <> model}
          |> put_opt("outputDimensionality", b["dimensions"])
          |> put_opt("taskType", Map.get(@task_types, b["input_type"]))

        {:ok,
         %{
           "requests" =>
             for(
               t <- List.wrap(input),
               do: Map.put(req, "content", %{"parts" => [%{"text" => t}]})
             )
         }}
    end
  end

  defp put_opt(m, _k, nil), do: m
  defp put_opt(m, k, v), do: Map.put(m, k, v)

  defp unsupported(msg), do: {:error, Ket.Error.new(:unsupported_feature, msg)}

  @doc """
  A `batchEmbedContents` answer as an OpenAI embeddings list (04 §24.2): `data[i].embedding = embeddings[i].values`,
  `model` the upstream model, usage from `usageMetadata.promptTokenCount` when Google reports it (exact), else the
  request estimate (`est_input_tokens`, input bytes / 4). A body of another shape is returned unchanged.
  """
  @spec embeddings_response(binary(), map()) :: {binary(), boolean()}
  def embeddings_response(body, %{model: model, est_input_tokens: est}) do
    case Usage.decode(body) do
      %{"embeddings" => list} = doc when is_list(list) ->
        data =
          for {e, i} <- Enum.with_index(list),
              do: %{"object" => "embedding", "index" => i, "embedding" => values(e)}

        {exact, n} =
          case doc["usageMetadata"] do
            %{"promptTokenCount" => n} when is_integer(n) and n >= 0 -> {true, n}
            _ -> {false, est}
          end

        out = %{
          "object" => "list",
          "data" => data,
          "model" => model,
          "usage" => %{"prompt_tokens" => n, "total_tokens" => n}
        }

        {IO.iodata_to_binary(:json.encode(out)), exact}

      _ ->
        {body, false}
    end
  end

  defp values(%{"values" => v}) when is_list(v), do: v
  defp values(_), do: []

  # the Live endpoint sits at the host root, next to the versioned REST paths
  @impl true
  def realtime(p, a) do
    root = String.replace(String.trim_trailing(p.base_url, "/"), ~r"/v1(beta|alpha)?\z", "")
    version = if a.api_version in ["v1alpha", "v1beta"], do: a.api_version, else: "v1beta"
    path = "/ws/google.ai.generativelanguage.#{version}.GenerativeService.BidiGenerateContent"
    Adapter.ws(p, root <> path, [])
  end

  # 04 §24.3: one `generateContent` call asking for an image part; the proxy repeats it for `n > 1`
  # **[verify]** `imageConfig` and the modalities against the live smoke
  # edits and variations (04 §25.6) put the input images as `inlineData` parts after the instruction
  defp image_request(b, op) do
    text = if op in [:edit, :variation], do: Adapter.image_prompt(b, op), else: b["prompt"]

    images =
      if op in [:edit, :variation],
        do:
          for(
            i <- List.wrap(b["image"]),
            do: %{
              "inlineData" => %{
                "mimeType" => i["content_type"],
                "data" => Base.encode64(i["data"])
              }
            }
          ),
        else: []

    config =
      case Adapter.aspect_ratio(b["size"]) do
        nil -> %{"responseModalities" => ["TEXT", "IMAGE"]}
        r -> %{"responseModalities" => ["TEXT", "IMAGE"], "imageConfig" => %{"aspectRatio" => r}}
      end

    %{
      "contents" => [%{"role" => "user", "parts" => [%{"text" => text} | images]}],
      "generationConfig" => config
    }
  end

  @doc """
  `generateContent` answers (one per call) as one OpenAI images answer (04 §24.3): every `inlineData` part becomes
  `{b64_json}` (the call's text parts as `revised_prompt`), usage is summed from `usageMetadata` (exact only when
  every call reported it).
  """
  @spec images_response([binary()], map()) :: {binary(), boolean()}
  def images_response(bodies, ctx) do
    results =
      for body <- bodies do
        doc =
          case Usage.decode(body) do
            %{} = d -> d
            _ -> %{}
          end

        parts =
          case doc do
            %{"candidates" => [%{"content" => %{"parts" => ps}} | _]} when is_list(ps) -> ps
            _ -> []
          end

        images =
          for %{"inlineData" => %{"data" => d} = i} <- parts,
              is_binary(d),
              do: {i["mimeType"] || "image/png", d}

        text = for(%{"text" => t} <- parts, is_binary(t), do: t) |> Enum.join("")

        usage =
          case doc["usageMetadata"] do
            %{} = u -> {u["promptTokenCount"], u["candidatesTokenCount"], nil}
            _ -> nil
          end

        %{images: images, text: text, usage: usage}
      end

    Adapter.images_body(results, ctx)
  end

  # --- speech (04 §24.5) **[verify]** the Interactions request and event shapes against the live API -------------

  # `voice` may be OpenAI's `{id}` object; `instructions` become the system instruction
  defp speech_request(b, model, stream) do
    voice = if is_map(b["voice"]), do: b["voice"]["id"], else: b["voice"]

    %{
      "model" => model,
      "input" => b["input"],
      "response_format" => %{"type" => "audio"},
      "stream" => stream,
      "generation_config" => %{"speech_config" => %{"voice" => voice}}
    }
    |> put_opt("system_instruction", if(is_binary(b["instructions"]), do: b["instructions"]))
  end

  @doc """
  A unary Interactions answer: `{:ok, audio_bytes, mime, usage_or_nil}` from the first `outputs[]` entry with
  base64 `data` (WAV, 24 kHz mono), else `:error`.
  """
  @spec speech_response(binary()) :: {:ok, binary(), String.t(), map() | nil} | :error
  def speech_response(body) do
    with %{"outputs" => outs} = doc when is_list(outs) <- Usage.decode(body),
         %{"data" => b64} = out <- Enum.find(outs, &(is_map(&1) and is_binary(&1["data"]))),
         {:ok, bytes} <- Base.decode64(b64, ignore: :whitespace) do
      mime = if is_binary(out["mime_type"]), do: out["mime_type"], else: "audio/wav"
      {:ok, bytes, mime, usage_of(doc)}
    else
      _ -> :error
    end
  end

  @doc """
  Feeds streamed Interactions bytes (SSE): `{state, pcm_chunks, usage_or_nil}`. Audio comes from each event's
  `delta.data` (base64 headerless 24 kHz 16-bit mono PCM), usage from an event's `usage` or `interaction.usage`.
  Start with `""`.
  """
  @spec speech_stream_feed(binary(), binary()) :: {binary(), [binary()], map() | nil}
  def speech_stream_feed(buf, bin) do
    frames = String.split(String.replace(buf <> bin, "\r\n", "\n"), "\n\n")
    {done, [rest]} = Enum.split(frames, -1)

    Enum.reduce(done, {rest, [], nil}, fn frame, {r, chunks, usage} ->
      case frame |> data_lines() |> Usage.decode() do
        %{} = ev ->
          chunks =
            case ev["delta"] do
              %{"data" => b64} when is_binary(b64) ->
                case Base.decode64(b64, ignore: :whitespace) do
                  {:ok, pcm} -> chunks ++ [pcm]
                  :error -> chunks
                end

              _ ->
                chunks
            end

          {r, chunks, usage_of(ev) || usage}

        _ ->
          {r, chunks, usage}
      end
    end)
  end

  defp data_lines(frame) do
    frame
    |> String.split("\n")
    |> Enum.flat_map(fn
      "data:" <> d -> [String.trim_leading(d)]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp usage_of(%{"usage" => %{} = u}), do: u
  defp usage_of(%{"interaction" => %{"usage" => %{} = u}}), do: u
  defp usage_of(_), do: nil

  # --- transcription (04 §24.6) ------------------------------------------------------------------------------------

  # `:translate` (audio/translations, 04 §25.6) asks for an English translation instead of a transcript
  defp transcription_request(b, mode) do
    file = b["file"]

    task =
      if mode == :translate,
        do: "Translate this audio into English. Answer with the English translation text only.",
        else: "Transcribe this audio verbatim. Answer with the transcript text only."

    instruction =
      Enum.join(
        [
          task,
          if(is_binary(b["language"]), do: "The audio is in language #{b["language"]}."),
          if(is_binary(b["prompt"]), do: "Context and spelling hints: #{b["prompt"]}")
        ]
        |> Enum.reject(&is_nil/1),
        " "
      )

    %{
      "contents" => [
        %{
          "role" => "user",
          "parts" => [
            %{"text" => instruction},
            %{
              "inlineData" => %{
                "mimeType" => file["content_type"],
                "data" => Base.encode64(file["data"])
              }
            }
          ]
        }
      ]
    }
    |> put_opt(
      "generationConfig",
      if(is_number(b["temperature"]), do: %{"temperature" => b["temperature"]})
    )
  end

  @doc """
  A `generateContent` transcription as the OpenAI shape (04 §24.6): `{text, usage: {type: "tokens", …}}`, or the
  plain text for `response_format: text`. Usage from `usageMetadata` (exact); a body of another shape is returned
  unchanged.
  """
  @spec transcription_response(binary(), map()) :: {binary(), boolean(), map()}
  def transcription_response(body, ctx) do
    case Usage.decode(body) do
      %{"candidates" => [%{"content" => %{"parts" => parts}} | _]} = doc when is_list(parts) ->
        text =
          parts
          |> Enum.map(&(is_map(&1) && is_binary(&1["text"]) && &1["text"]))
          |> Enum.filter(& &1)

        text = text |> Enum.join() |> String.trim()
        m = doc["usageMetadata"]

        usage =
          if is_map(m),
            do: %{
              "type" => "tokens",
              "input_tokens" => int(m["promptTokenCount"]),
              "output_tokens" => int(m["candidatesTokenCount"]),
              "total_tokens" => int(m["totalTokenCount"])
            }

        if get_in(ctx, [:body, "response_format"]) == "text" do
          {text, usage != nil, %{content_type: "text/plain; charset=utf-8", usage: usage}}
        else
          out = if usage, do: %{"text" => text, "usage" => usage}, else: %{"text" => text}

          {IO.iodata_to_binary(:json.encode(out)), usage != nil,
           %{content_type: "application/json"}}
        end

      _ ->
        {body, false, %{}}
    end
  end

  defp int(n) when is_integer(n) and n >= 0, do: n
  defp int(_), do: 0

  @impl true
  def classify_error(status, headers, body), do: Adapter.classify(status, headers, body)

  # implicit caching on 2.5+; explicit `cachedContents` resources for listed models (04 §8.6, CacheManager)
  @impl true
  def cache_profile(p, model),
    do: %{
      mode: if(CacheManager.explicit?(p, model), do: :explicit, else: :implicit),
      markers: false,
      explicit_resource: true,
      cache_min_tokens: CacheManager.min_tokens(p),
      prompt_cache_key: false
    }

  @impl true
  def health_probe(p), do: Adapter.probe(p)
end
