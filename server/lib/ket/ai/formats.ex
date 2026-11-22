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

  Videos (04 §24.4, #142): `:oa_video` (OpenRouter's videos shape: `prompt` a non-empty string, `duration` a
  number of seconds above 0 and at most 600, `resolution`, `aspect_ratio`, `size`, `seconds` and `user` strings,
  `generate_audio` a boolean, `image` a string (URL or data URL) or an object, `callback_url` an http(s) URL of at
  most 2048 bytes). The estimate is the prompt's bytes / 4 and `duration` (default 8) seconds of video.
  """
  alias Ket.AI.Usage
  alias Ket.Error

  @type format ::
          :oa_chat | :oa_resp | :an_msg | :gm_gen | :oa_embed | :rerank | :oa_image | :oa_video
  @type request :: %{
          format: format(),
          kind: atom(),
          items: non_neg_integer(),
          est_units: map(),
          op: :chat | :count_tokens,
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

  def parse(format, raw, opts) do
    op = Keyword.get(opts, :op, :chat)

    with %{} = body <- Usage.decode(raw) || :not_json,
         :ok <- model_field(body["model"]),
         :ok <- stateless(format, body),
         {:ok, est} <- kind_body(format, body, raw) do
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
      :not_json -> {:error, Error.new(:invalid_input, "the body is not a JSON object")}
      {:error, _} = e -> e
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
  def kind(:oa_video), do: :video
  def kind(_), do: :chat

  @max_inputs 2048
  @max_documents 10_000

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

  defp embed_input(s) when is_binary(s), do: {:ok, 1, div(byte_size(s) + 3, 4)}

  defp embed_input([_ | _] = l) when length(l) <= @max_inputs do
    cond do
      Enum.all?(l, &is_binary/1) ->
        {:ok, length(l), div(Enum.reduce(l, 0, &(byte_size(&1) + &2)) + 3, 4)}

      Enum.all?(l, &token?/1) ->
        {:ok, 1, length(l)}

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

  @doc "The error body of `format` for `e` (`request_id` the `air_` id)."
  @spec error(format(), Error.t(), String.t()) :: iodata()
  def error(format, %Error{} = e, request_id)
      when format in [:oa_chat, :oa_resp, :oa_embed, :rerank, :oa_image, :oa_video] do
    :json.encode(%{
      "error" => %{
        "message" => e.message,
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
      "error" => %{"type" => an_type(e.status), "message" => e.message},
      "ket" => %{"code" => Atom.to_string(e.code), "request_id" => request_id}
    })
  end

  def error(:gm_gen, %Error{} = e, request_id) do
    :json.encode(%{
      "error" => %{
        "code" => e.status,
        "status" => gm_status(e.status),
        "message" => e.message,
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
        "message" => e.message,
        "param" => :null,
        "ket_request_id" => rid
      })

    ["event: error\ndata: ", body, "\n\n"]
  end

  def stream_error(:an_msg, e, rid), do: ["event: error\ndata: ", error(:an_msg, e, rid), "\n\n"]
  def stream_error(:gm_gen, e, rid), do: ["data: ", error(:gm_gen, e, rid), "\n\n"]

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
