defmodule Ket.AI.Formats do
  @moduledoc """
  Ingress formats (04 §2.1, §3.2 step 3): `:oa_chat` (OpenAI Chat Completions), `:oa_resp` (OpenAI Responses),
  `:an_msg` (Anthropic Messages) and `:gm_gen` (Gemini generateContent). `parse/3` builds the request the proxy
  routes; `error/3` and `stream_error/2` render a `Ket.Error` in the format's native envelope (§2.4, §3.5) so SDKs
  parse it.

  Gemini bodies are not decoded (lever L1 of §19: the model is in the path and passthrough forwards the bytes).

  Other kinds (04 §24.2, #140): `:oa_embed` (OpenAI embeddings: `input` a string, strings, a token array or token
  arrays, at most 2048 entries; `dimensions` a positive integer; `encoding_format` `float` or `base64`;
  Voyage-style `input_type` passes through) and `:rerank` (`query`, `documents` of strings or `{text?, image?}`, at
  most 10 000; `top_n` a positive integer; `return_documents` a boolean). Both are never streamed and answer errors
  in the OpenAI envelope. `kind` is the request's model kind, `items` the input or document count and `est_units`
  the units Ket estimates when the provider reports none (rerank: `ceil(documents / 100)` search units).

  Images (04 §24.3, #141): `:oa_image` (OpenAI images/generations: `prompt` a non-empty string, `n` 1 to 10,
  `size`, `quality`, `background`, `output_format`, `style` and `user` strings, `response_format` `b64_json` or
  `url`, `output_compression` 0 to 100; `stream: true` is refused, partial-image streams are not served). `items`
  is `n`, the estimate is the prompt's bytes / 4 and `n` images.

  Audio (04 §24.5, §24.6, #143): `:oa_speech` (`input` a non-empty string, `voice` a non-empty string or `{id}`,
  `response_format` `mp3|opus|aac|flac|wav|pcm`, `speed` 0.25 to 4, `instructions` a string, `stream_format`
  `audio|sse`; always relayed as a stream; `est_units.input_chars` the input's characters) and `:oa_transcribe`
  (multipart through `parse/3` with `{:form, params}`, or JSON with `input_audio: {data (base64), format}`; both
  become one body with `file: %{"data", "filename", "content_type", "format"}`; `response_format`
  `json|text|verbose_json|srt|vtt`, `temperature` 0 to 1, `timestamp_granularities` of `word|segment`, `language`
  and `prompt` strings; `stream: true` is `unsupported_feature`; `est_units.audio_seconds_in` from the container
  header).

  Decisions (04 §24.7, #144): `:or_decision` (OpenRouter Decisions: `state`, `questions`, `assets?`, checked by
  `Ket.AI.Decisions.validate/1`), kind `decision`, never streamed, errors in the OpenAI envelope; `items` is the
  question count and the input estimate the body bytes / 4.

  Videos (04 §24.4, #142): `:oa_video` (OpenRouter's videos shape: `prompt` a non-empty string, `duration` a
  number of seconds above 0 and at most 600, `resolution`, `aspect_ratio`, `size`, `seconds` and `user` strings,
  `generate_audio` a boolean, `image` a string (URL or data URL) or an object, `callback_url` an http(s) URL of at
  most 2048 bytes). The estimate is the prompt's bytes / 4 and `duration` (default 8) seconds of video.

  Added (#166, 04 §25.6): `:oa_image` with `op: :edit` (OpenAI `images/edits`: multipart `image` or `image[]`, 1 to
  16 files, an optional `mask` file, a non-empty `prompt`, the generation fields; `n` and `output_compression`
  parsed from their strings) or `op: :variation` (`images/variations`: exactly one `image`, no prompt);
  `:oa_transcribe` with `op: :translate` (`audio/translations`, the transcription fields); `:gm_int` (Gemini
  Interactions API ingress: a JSON object with `model`, `stream` honoured, errors in the Google envelope).
  """
  alias Ket.AI.{Audio, Decisions, Usage}
  alias Ket.Error

  @type format ::
          :oa_chat
          | :oa_resp
          | :an_msg
          | :gm_gen
          | :oa_embed
          | :rerank
          | :oa_image
          | :oa_speech
          | :oa_transcribe
          | :or_decision
          | :oa_video
          | :gm_int
  @type request :: %{
          format: format(),
          kind: atom(),
          items: non_neg_integer(),
          est_units: map(),
          op: :chat | :count_tokens | :edit | :variation | :translate,
          model: String.t() | nil,
          stream: boolean(),
          body: map() | nil,
          raw: binary(),
          est_input_tokens: non_neg_integer()
        }

  @doc """
  Parses an ingress body. `opts`: `op` (`:chat` default, `:count_tokens`), and for `:gm_gen` the path's `model`
  and `stream`.
  """
  @spec parse(format(), binary(), keyword()) :: {:ok, request()} | {:error, Error.t()}
  def parse(:gm_gen, raw, opts) do
    {:ok,
     %{
       format: :gm_gen,
       kind: :chat,
       items: 0,
       est_units: %{},
       op: Keyword.get(opts, :op, :chat),
       model: opts[:model],
       stream: Keyword.get(opts, :stream, false),
       body: nil,
       raw: raw,
       est_input_tokens: div(byte_size(raw), 4)
     }}
  end

  # a multipart transcription or image edit form (the proxy parsed it and read the file parts)
  def parse(format, {:form, params}, opts)
      when format in [:oa_transcribe, :oa_image] and is_map(params),
      do: parse_body(format, Map.put(params, :form, true), "", opts)

  def parse(format, raw, opts), do: parse_body(format, Usage.decode(raw), raw, opts)

  defp parse_body(format, decoded, raw, opts) do
    op = Keyword.get(opts, :op, :chat)

    with %{} = body <- decoded || :not_json,
         :ok <- model_field(body["model"]),
         :ok <- stateless(format, body),
         {:ok, est} <- kind_body(format, op, body, raw) do
      {:ok,
       Map.merge(
         %{
           format: format,
           kind: kind(format),
           items: 0,
           est_units: %{},
           op: op,
           model: if(is_binary(body["model"]), do: body["model"]),
           stream: op == :chat and kind(format) == :chat and body["stream"] == true,
           body: body,
           raw: raw
         },
         est
       )}
    else
      {:error, _} = e -> e
      _not_object -> {:error, Error.new(:invalid_input, "the body is not a JSON object")}
    end
  end

  defp model_field(m) when is_binary(m) and byte_size(m) <= 512, do: :ok
  defp model_field(m) when m in [nil, :null], do: :ok

  defp model_field(_),
    do: {:error, Error.new(:invalid_input, "model is a string of at most 512 bytes")}

  # 04 §2.1: the Responses ingress is the stateless subset
  defp stateless(:oa_resp, %{"store" => true}),
    do:
      {:error, Error.new(:unsupported_feature, "store: true is not supported (Ket is stateless)")}

  defp stateless(:oa_resp, %{"previous_response_id" => id}) when is_binary(id),
    do: {:error, Error.new(:unsupported_feature, "previous_response_id needs server state")}

  defp stateless(_, _), do: :ok

  @doc "The model kind an ingress format serves (04 §24.1)."
  @spec kind(format()) :: atom()
  def kind(:oa_embed), do: :embedding
  def kind(:rerank), do: :rerank
  def kind(:oa_image), do: :image
  def kind(:oa_speech), do: :tts
  def kind(:oa_transcribe), do: :stt
  def kind(:or_decision), do: :decision
  def kind(:oa_video), do: :video
  def kind(:gm_int), do: :chat
  def kind(_), do: :chat

  @max_inputs 2048
  @max_documents 10_000
  @speech_formats ~w(mp3 opus aac flac wav pcm)
  @transcript_formats ~w(json text verbose_json srt vtt)

  # image edits and variations are multipart forms with image files (04 §25.6)
  defp kind_body(:oa_image, op, b, _raw) when op in [:edit, :variation], do: image_edit(op, b)

  defp kind_body(:oa_image, _op, %{form: true}, _raw),
    do: bad_input("images/generations takes a JSON body")

  defp kind_body(format, _op, b, raw), do: kind_body(format, b, raw)

  # validates a non-chat body; the estimates of 04 §24.1 (input bytes / 4, rounded up)
  defp kind_body(:oa_embed, b, _raw) do
    with {:ok, n, est} <- embed_input(b["input"]),
         :ok <- pos_int(b, "dimensions"),
         :ok <- one_of(b, "encoding_format", ["float", "base64"]),
         :ok <- string(b, "input_type") do
      {:ok, %{items: n, est_input_tokens: est}}
    end
  end

  defp kind_body(:rerank, b, _raw) do
    with {:ok, q} <- query(b["query"]),
         {:ok, docs} <- documents(b["documents"]),
         :ok <- pos_int(b, "top_n"),
         :ok <- bool(b, "return_documents") do
      n = length(docs)
      bytes = Enum.reduce(docs, byte_size(q), &(&2 + doc_bytes(&1)))

      {:ok,
       %{
         items: n,
         est_input_tokens: div(bytes + 3, 4),
         est_units: %{search_units: div(n + 99, 100)}
       }}
    end
  end

  defp kind_body(:oa_image, b, _raw) do
    with {:ok, prompt} <- prompt(b["prompt"]),
         :ok <- n_images(b["n"]),
         :ok <- one_of(b, "response_format", ["b64_json", "url"]),
         :ok <- strings(b, ~w(size quality background output_format style user)),
         :ok <- compression(b["output_compression"]),
         :ok <- no_stream(b["stream"]) do
      n = if is_integer(b["n"]), do: b["n"], else: 1

      {:ok,
       %{
         items: n,
         est_input_tokens: div(byte_size(prompt) + 3, 4),
         est_units: %{images_out: n}
       }}
    end
  end

  defp kind_body(:oa_speech, b, _raw) do
    with {:ok, input} <- text_input(b["input"]),
         :ok <- voice(b["voice"]),
         :ok <- one_of(b, "response_format", @speech_formats),
         :ok <- range(b, "speed", 0.25, 4.0),
         :ok <- string(b, "instructions"),
         :ok <- one_of(b, "stream_format", ["audio", "sse"]) do
      {:ok,
       %{
         items: 1,
         stream: true,
         est_input_tokens: div(byte_size(input) + 3, 4),
         est_units: %{input_chars: input |> String.codepoints() |> length()}
       }}
    end
  end

  defp kind_body(:oa_transcribe, b, _raw) do
    form? = Map.get(b, :form, false)
    b = Map.delete(b, :form)

    with {:ok, b} <- form_values(b, form?),
         {:ok, file} <- audio_file(b, form?),
         :ok <- one_of(b, "response_format", @transcript_formats),
         :ok <- range(b, "temperature", 0, 1),
         :ok <- string(b, "language"),
         :ok <- string(b, "prompt"),
         :ok <- granularities(b["timestamp_granularities"]),
         :ok <- no_transcribe_stream(b["stream"]) do
      body = b |> Map.drop(["input_audio", "stream"]) |> Map.put("file", file)

      {:ok,
       %{
         body: body,
         items: 1,
         est_input_tokens: 0,
         est_units: %{audio_seconds_in: Audio.billable_seconds(file["data"])}
       }}
    end
  end

  defp kind_body(:or_decision, b, raw) do
    with {:ok, n} <- Decisions.validate(b),
         do: {:ok, %{items: n, est_input_tokens: div(byte_size(raw) + 3, 4)}}
  end

  defp kind_body(:oa_video, b, _raw) do
    with {:ok, prompt} <- prompt(b["prompt"]),
         {:ok, secs} <- duration(b["duration"]),
         :ok <- strings(b, ~w(resolution aspect_ratio size seconds user)),
         :ok <- bool(b, "generate_audio"),
         :ok <- reference_image(b["image"]),
         :ok <- callback_url(b["callback_url"]) do
      {:ok,
       %{
         items: 1,
         est_input_tokens: div(byte_size(prompt) + 3, 4),
         est_units: %{video_seconds: secs}
       }}
    end
  end

  defp kind_body(_chat, _b, raw), do: {:ok, %{est_input_tokens: div(byte_size(raw), 4)}}

  @max_images 10
  @default_video_seconds 8
  @max_video_seconds 600

  @doc "The seconds of video a request without `duration` is estimated at (04 §24.4)."
  def default_video_seconds, do: @default_video_seconds

  defp duration(d) when d in [nil, :null], do: {:ok, @default_video_seconds}

  defp duration(d) when is_number(d) and d > 0 and d <= @max_video_seconds, do: {:ok, d}

  defp duration(_),
    do: bad_input("duration is a number of seconds above 0 and at most #{@max_video_seconds}")

  defp reference_image(i) when i in [nil, :null] or is_binary(i) or is_map(i), do: :ok
  defp reference_image(_), do: bad_input("image is a URL, a data URL or an object")

  defp callback_url(u) when u in [nil, :null], do: :ok

  defp callback_url(u) when is_binary(u) and byte_size(u) <= 2048 do
    case Ket.Egress.parse(u) do
      {:ok, _} -> :ok
      _ -> bad_input("callback_url is an http(s) URL")
    end
  end

  defp callback_url(_), do: bad_input("callback_url is an http(s) URL of at most 2048 bytes")

  defp prompt(p) when is_binary(p) and p != "", do: {:ok, p}
  defp prompt(_), do: bad_input("prompt is a non-empty string")

  defp n_images(n) when n in [nil, :null], do: :ok
  defp n_images(n) when is_integer(n) and n in 1..@max_images, do: :ok
  defp n_images(_), do: bad_input("n is an integer from 1 to #{@max_images}")

  defp strings(b, fields) do
    case Enum.find(fields, &(not (b[&1] in [nil, :null] or is_binary(b[&1])))) do
      nil -> :ok
      f -> bad_input("#{f} is a string")
    end
  end

  defp compression(c) when c in [nil, :null], do: :ok
  defp compression(c) when is_integer(c) and c in 0..100, do: :ok
  defp compression(_), do: bad_input("output_compression is an integer from 0 to 100")

  defp no_stream(s) when s in [nil, :null, false], do: :ok

  defp no_stream(_),
    do: {:error, Error.new(:unsupported_feature, "image generation is not streamed")}

  @max_edit_images 16

  defp image_edit(op, b) do
    form? = Map.get(b, :form, false)
    b = Map.delete(b, :form)

    with true <- form? || bad_input("image #{op}s take a multipart/form-data body"),
         {:ok, b} <- form_values(b, true),
         {:ok, b} <- form_int(b, "n"),
         {:ok, b} <- form_int(b, "output_compression"),
         {:ok, images} <- edit_images(b["image"], op),
         :ok <- mask(b["mask"]),
         {:ok, prompt} <- if(op == :edit, do: prompt(b["prompt"]), else: no_prompt(b["prompt"])),
         :ok <- n_images(b["n"]),
         :ok <- one_of(b, "response_format", ["b64_json", "url"]),
         :ok <- strings(b, ~w(size quality background output_format user input_fidelity)),
         :ok <- compression(b["output_compression"]),
         :ok <- no_stream(b["stream"]) do
      n = if is_integer(b["n"]), do: b["n"], else: 1

      {:ok,
       %{
         body: b |> Map.delete("stream") |> Map.put("image", images),
         items: n,
         est_input_tokens: div(byte_size(prompt) + 3, 4),
         est_units: %{images_out: n}
       }}
    end
  end

  defp edit_images(%{"data" => _} = f, op), do: edit_images([f], op)

  defp edit_images([_ | _] = l, op) do
    max = if op == :edit, do: @max_edit_images, else: 1

    cond do
      length(l) > max -> bad_input("at most #{max} image file(s)")
      Enum.all?(l, &image_file?/1) -> {:ok, Enum.map(l, &image_type/1)}
      true -> bad_input("image is a non-empty image file part")
    end
  end

  defp edit_images(_, _op), do: bad_input("image is a required image file part")

  defp mask(nil), do: :ok
  defp mask(m), do: if(image_file?(m), do: :ok, else: bad_input("mask is an image file part"))

  defp image_file?(%{"data" => d}) when is_binary(d) and d != "", do: true
  defp image_file?(_), do: false

  defp image_type(%{"content_type" => c} = f) when is_binary(c) and c != "", do: f
  defp image_type(f), do: Map.put(f, "content_type", "image/png")

  defp no_prompt(p) when p in [nil, :null, ""], do: {:ok, ""}
  defp no_prompt(_), do: bad_input("variations take no prompt")

  defp form_int(b, f) do
    case b[f] do
      v when is_binary(v) ->
        case Integer.parse(v) do
          {n, ""} -> {:ok, Map.put(b, f, n)}
          _ -> bad_input("#{f} is an integer")
        end

      _ ->
        {:ok, b}
    end
  end

  defp text_input(s) when is_binary(s) and s != "", do: {:ok, s}
  defp text_input(_), do: bad_input("input is a non-empty string")

  defp voice(v) when is_binary(v) and v != "", do: :ok
  defp voice(%{"id" => id}) when is_binary(id) and id != "", do: :ok
  defp voice(_), do: bad_input("voice is a non-empty string or an object with an id")

  defp range(b, f, lo, hi) do
    case b[f] do
      v when v in [nil, :null] -> :ok
      v when is_number(v) and v >= lo and v <= hi -> :ok
      _ -> bad_input("#{f} is a number from #{lo} to #{hi}")
    end
  end

  # multipart fields are strings: temperature becomes a number, a `stream` flag a boolean
  defp form_values(b, false), do: {:ok, b}

  defp form_values(b, true) do
    with {:ok, b} <- form_number(b, "temperature") do
      {:ok, if(is_binary(b["stream"]), do: Map.put(b, "stream", b["stream"] == "true"), else: b)}
    end
  end

  defp form_number(b, f) do
    case b[f] do
      v when is_binary(v) ->
        case Float.parse(v) do
          {n, ""} -> {:ok, Map.put(b, f, n)}
          _ -> bad_input("#{f} is a number")
        end

      _ ->
        {:ok, b}
    end
  end

  # the uploaded file part (the proxy read it), or JSON `input_audio` decoded
  defp audio_file(%{"file" => %{"data" => data} = f}, true) when is_binary(data) and data != "",
    do: {:ok, file(data, f["filename"], f["content_type"], nil)}

  defp audio_file(_b, true), do: bad_input("file is a non-empty audio file part")

  defp audio_file(%{"input_audio" => %{"data" => b64} = a}, false) when is_binary(b64) do
    with true <- a["format"] in [nil, :null] or is_binary(a["format"]),
         {:ok, data} when data != "" <- Base.decode64(b64, ignore: :whitespace) do
      {:ok, file(data, nil, nil, a["format"])}
    else
      _ -> bad_input("input_audio.data is non-empty base64 audio and input_audio.format a string")
    end
  end

  defp audio_file(_b, false),
    do:
      bad_input(
        "input_audio is an object with base64 data and a format (or send multipart with a file)"
      )

  # format: the container's magic bytes first, then the declared format or the file extension
  defp file(data, filename, ctype, format) do
    c = Audio.detect(data)
    fmt = audio_format(c, format, filename)

    %{
      "data" => data,
      "format" => fmt,
      "filename" => present(filename) || "audio." <> fmt,
      "content_type" => present(ctype) || Audio.mime(c)
    }
  end

  defp audio_format(c, _format, _filename) when c != nil, do: Audio.ext(c)

  defp audio_format(nil, format, filename) do
    ext =
      if is_binary(filename),
        do: filename |> Path.extname() |> String.trim_leading(".") |> String.downcase()

    present(format) || present(ext) || "wav"
  end

  defp present(s) when is_binary(s) and s != "", do: s
  defp present(_), do: nil

  defp granularities(v) when v in [nil, :null], do: :ok

  defp granularities(l) when is_list(l) do
    if Enum.all?(l, &(&1 in ["word", "segment"])),
      do: :ok,
      else: bad_input("timestamp_granularities are word and/or segment")
  end

  defp granularities(_), do: bad_input("timestamp_granularities is a list")

  defp no_transcribe_stream(true),
    do:
      {:error,
       Error.new(
         :unsupported_feature,
         "streamed transcriptions are not supported; send stream: false"
       )}

  defp no_transcribe_stream(_), do: :ok

  defp embed_input(s) when is_binary(s), do: {:ok, 1, div(byte_size(s) + 3, 4)}

  # one flat token array is one input, bounded only by the body cap
  defp embed_input([t | _] = l) when is_integer(t) do
    if Enum.all?(l, &token?/1), do: {:ok, 1, length(l)}, else: embed_error()
  end

  defp embed_input([_ | _] = l) when length(l) <= @max_inputs do
    cond do
      Enum.all?(l, &is_binary/1) ->
        {:ok, length(l), div(Enum.reduce(l, 0, &(byte_size(&1) + &2)) + 3, 4)}

      Enum.all?(l, &(is_list(&1) and &1 != [] and Enum.all?(&1, fn t -> token?(t) end))) ->
        {:ok, length(l), Enum.reduce(l, 0, &(length(&1) + &2))}

      true ->
        embed_error()
    end
  end

  defp embed_input([_ | _]), do: bad_input("input has at most #{@max_inputs} entries")
  defp embed_input(_), do: embed_error()

  defp embed_error,
    do:
      bad_input(
        "input is a string, a non-empty list of strings, a token array or a list of token arrays"
      )

  defp token?(t), do: is_integer(t) and t >= 0

  defp query(q) when is_binary(q) and q != "", do: {:ok, q}
  defp query(_), do: bad_input("query is a non-empty string")

  defp documents([_ | _] = docs) when length(docs) <= @max_documents do
    if Enum.all?(docs, &document?/1),
      do: {:ok, docs},
      else: bad_input("documents are strings or objects with text and/or image strings")
  end

  defp documents([_ | _]), do: bad_input("at most #{@max_documents} documents")
  defp documents(_), do: bad_input("documents is a non-empty list")

  defp document?(d) when is_binary(d), do: true

  defp document?(%{} = d),
    do:
      (is_binary(d["text"]) or is_binary(d["image"])) and
        Enum.all?(["text", "image"], &(d[&1] in [nil, :null] or is_binary(d[&1])))

  defp document?(_), do: false

  defp doc_bytes(d) when is_binary(d), do: byte_size(d)
  defp doc_bytes(%{"text" => t}) when is_binary(t), do: byte_size(t)
  defp doc_bytes(_), do: 0

  defp pos_int(b, f) do
    case b[f] do
      v when v in [nil, :null] -> :ok
      v when is_integer(v) and v > 0 -> :ok
      _ -> bad_input("#{f} is a positive integer")
    end
  end

  defp one_of(b, f, values) do
    if b[f] in [nil, :null | values],
      do: :ok,
      else: bad_input("#{f} is one of #{Enum.join(values, ", ")}")
  end

  defp string(b, f) do
    if b[f] in [nil, :null] or is_binary(b[f]), do: :ok, else: bad_input("#{f} is a string")
  end

  defp bool(b, f) do
    if b[f] in [nil, :null] or is_boolean(b[f]), do: :ok, else: bad_input("#{f} is a boolean")
  end

  defp bad_input(msg), do: {:error, Error.new(:invalid_input, msg)}

  @why "\nWhy: "

  @doc """
  The text of `e` for a gateway client: the message, why and the fix (`Ket.Error.explain/1`), since the provider
  shapes have no field for them. The words of a provider or of an admin's own rule or script
  (`details.own_message`) stay as they are.
  """
  @spec message(Error.t()) :: String.t()
  def message(%Error{details: %{own_message: true}} = e), do: e.message
  def message(%Error{code: :upstream_error, status: s} = e) when s in 400..499, do: e.message

  def message(%Error{} = e) do
    %{cause: cause, fix: fix} = Error.explain(e)
    setting = if fix[:setting], do: " Setting: #{fix.setting}.", else: ""
    e.message <> @why <> cause <> "\nFix: " <> fix.text <> setting
  end

  @doc "`message/1` without what it added."
  @spec bare_message(String.t()) :: String.t()
  def bare_message(m), do: m |> String.split(@why, parts: 2) |> hd()

  @doc "The error body of `format` for `e` (`request_id` the `air_` id)."
  @spec error(format(), Error.t(), String.t()) :: iodata()
  def error(format, %Error{} = e, request_id)
      when format in [
             :oa_chat,
             :oa_resp,
             :oa_embed,
             :rerank,
             :oa_image,
             :oa_speech,
             :oa_transcribe,
             :or_decision,
             :oa_video
           ] do
    :json.encode(%{
      "error" => %{
        "message" => message(e),
        "type" => oa_type(e.status),
        "code" => Atom.to_string(e.code),
        "param" => :null,
        "ket_request_id" => request_id
      }
    })
  end

  def error(:an_msg, %Error{} = e, request_id) do
    :json.encode(%{
      "type" => "error",
      "error" => %{"type" => an_type(e.status), "message" => message(e)},
      "ket" => %{"code" => Atom.to_string(e.code), "request_id" => request_id}
    })
  end

  def error(format, %Error{} = e, request_id) when format in [:gm_gen, :gm_int] do
    :json.encode(%{
      "error" => %{
        "code" => e.status,
        "status" => gm_status(e.status),
        "message" => message(e),
        "details" => [
          %{
            "@type" => "ket.dev/ErrorInfo",
            "code" => Atom.to_string(e.code),
            "request_id" => request_id
          }
        ]
      }
    })
  end

  @doc "A mid-stream error event in `format`'s stream framing (§3.5)."
  @spec stream_error(format(), Error.t(), String.t()) :: iodata()
  def stream_error(:oa_chat, e, rid),
    do: ["data: ", error(:oa_chat, e, rid), "\n\ndata: [DONE]\n\n"]

  def stream_error(:oa_resp, e, rid) do
    body =
      :json.encode(%{
        "type" => "error",
        "code" => Atom.to_string(e.code),
        "message" => message(e),
        "param" => :null,
        "ket_request_id" => rid
      })

    ["event: error\ndata: ", body, "\n\n"]
  end

  def stream_error(:an_msg, e, rid), do: ["event: error\ndata: ", error(:an_msg, e, rid), "\n\n"]

  def stream_error(f, e, rid) when f in [:gm_gen, :gm_int],
    do: ["data: ", error(:gm_gen, e, rid), "\n\n"]

  defp oa_type(401), do: "authentication_error"
  defp oa_type(403), do: "permission_error"
  defp oa_type(404), do: "not_found_error"
  defp oa_type(402), do: "insufficient_quota"
  defp oa_type(429), do: "rate_limit_error"
  defp oa_type(s) when s >= 500, do: "api_error"
  defp oa_type(_), do: "invalid_request_error"

  defp an_type(401), do: "authentication_error"
  defp an_type(403), do: "permission_error"
  defp an_type(404), do: "not_found_error"
  defp an_type(413), do: "request_too_large"
  defp an_type(429), do: "rate_limit_error"
  defp an_type(503), do: "overloaded_error"
  defp an_type(s) when s >= 500, do: "api_error"
  defp an_type(_), do: "invalid_request_error"

  defp gm_status(401), do: "UNAUTHENTICATED"
  defp gm_status(402), do: "RESOURCE_EXHAUSTED"
  defp gm_status(403), do: "PERMISSION_DENIED"
  defp gm_status(404), do: "NOT_FOUND"
  defp gm_status(429), do: "RESOURCE_EXHAUSTED"
  defp gm_status(503), do: "UNAVAILABLE"
  defp gm_status(504), do: "DEADLINE_EXCEEDED"
  defp gm_status(s) when s >= 500, do: "INTERNAL"
  defp gm_status(_), do: "INVALID_ARGUMENT"
end
