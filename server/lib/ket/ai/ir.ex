defmodule Ket.AI.IR do
  @moduledoc """
  The canonical chat IR of 04 §5.2 that `Ket.AI.Translate` goes through (`ingress → IR → egress`, and back for
  responses). `Request` and `Response` are structs; messages, tools and blocks are plain data:

    * message: `%{role: :user | :assistant | :tool | :system, content: [block]}` (`:system` only mid-conversation;
      leading system text is `Request.system`; `:tool` messages hold `:tool_result` blocks)
    * tool: `%{name, description, parameters, strict, cache}`
    * blocks: `{:text, text, cache}`, `{:image, source, cache}`, `{:document, source, cache}`, `{:audio, source}`,
      `{:video, source}` (04 §25.5), `{:tool_use, id, name, input_map}`, `{:tool_result, id, name, [block], is_error}`,
      `{:reasoning, family, %{text, signature, data, id}}`
    * source: `%{url}` | `%{data (base64), mime}` | `%{file_id}`, plus `detail` (images), `filename` (documents),
      `format` (audio: `wav`, `mp3`, …; OpenAI `input_audio` carries a format and no mime), `mime` (audio and video
      from Gemini), `video_meta` (Gemini `videoMetadata`: offsets and fps, replayed to Gemini only)
    * cache: nil | `%{ttl: :m5 | :h1}`
    * reasoning family: `:anthropic`, `:google`, `:openai` (Responses encrypted reasoning), `:openrouter`
      (`reasoning_details` of another origin) or `:none` (display text only, never replayed). Signatures are
      replayed only to the same family (§5.3).

  Streams are IR events (`Ket.AI.Translate.Stream`): `{:start, %{id, model}}`, `{:text, t}`,
  `{:reasoning, family, t}`, `{:reasoning_sig, family, sig}`, `{:reasoning_data, family, data}`,
  `{:tool_start, index, id, name}`, `{:tool_args, index, json_chunk}`, `{:stop, reason}`, `{:usage, usage}`,
  `{:error, message}` and `:end`. Stop reasons: `:stop | :length | :tool_calls | :content_filter`.
  """

  alias Ket.AI.Usage

  defmodule Request do
    @moduledoc "A chat request in the IR (04 §5.2)."
    defstruct model: nil,
              system: [],
              messages: [],
              tools: [],
              server_tools: [],
              tool_choice: nil,
              parallel_tools: nil,
              response_format: nil,
              reasoning: %{effort: nil, max_tokens: nil, summary: nil, exclude: nil},
              sampling: %{},
              n: nil,
              max_output_tokens: nil,
              cache: %{auto: nil, key: nil},
              metadata: %{},
              user: nil,
              stream: false,
              require_parameters: false,
              passthrough_extra: %{}

    @type t :: %__MODULE__{}
  end

  defmodule Response do
    @moduledoc "A non-streamed chat response in the IR: one choice."
    defstruct id: nil, model: nil, created: nil, content: [], stop: :stop, usage: nil
    @type t :: %__MODULE__{}
  end

  @doc "`m[k]` with JSON null read as nil."
  @spec g(term(), String.t()) :: term()
  def g(%{} = m, k) do
    case Map.get(m, k) do
      :null -> nil
      v -> v
    end
  end

  def g(_, _), do: nil

  @doc "A string field, or nil."
  @spec s(term(), String.t()) :: String.t() | nil
  def s(m, k) do
    case g(m, k) do
      v when is_binary(v) -> v
      _ -> nil
    end
  end

  @doc "A list field ([] when absent or not a list)."
  @spec l(term(), String.t()) :: list()
  def l(m, k) do
    case g(m, k) do
      v when is_list(v) -> v
      _ -> []
    end
  end

  @doc "A map field (%{} when absent or not a map)."
  @spec m(term(), String.t()) :: map()
  def m(m, k) do
    case g(m, k) do
      %{} = v -> v
      _ -> %{}
    end
  end

  @doc "`map` without nil values (`:json` would encode nil as the string \"nil\")."
  @spec compact(map()) :: map()
  def compact(map), do: map |> Enum.reject(fn {_, v} -> v == nil end) |> Map.new()

  @doc "Throws an `unsupported_feature` / `invalid_input` error out of a codec (caught by `Ket.AI.Translate`)."
  @spec fail!(atom(), String.t()) :: no_return()
  def fail!(code, message), do: throw({:ket_translate, Ket.Error.new(code, message)})

  @doc "Decodes tool-call arguments: a JSON object, else `{\"_raw\" => text}` and `:invalid`."
  @spec args(term()) :: {map(), :ok | :invalid}
  def args(%{} = m), do: {m, :ok}
  def args(nil), do: {%{}, :ok}
  def args(""), do: {%{}, :ok}

  def args(s) when is_binary(s) do
    case Usage.decode(s) do
      %{} = m -> {m, :ok}
      _ -> {%{"_raw" => s}, :invalid}
    end
  end

  def args(_), do: {%{}, :invalid}

  @doc "Tool-call arguments as a JSON string."
  @spec args_json(map()) :: String.t()
  def args_json(%{"_raw" => raw} = m) when map_size(m) == 1 and is_binary(raw), do: raw
  def args_json(m), do: IO.iodata_to_binary(:json.encode(m))

  @doc "A JSON string."
  @spec json(term()) :: String.t()
  def json(term), do: IO.iodata_to_binary(:json.encode(term))

  @doc "`data:<mime>;base64,<data>` split into `%{mime, data}`, or nil when `url` is not a base64 data URL."
  @spec data_url(String.t()) :: %{mime: String.t(), data: String.t()} | nil
  def data_url("data:" <> rest) do
    with [meta, data] <- :binary.split(rest, ","),
         [mime | params] <- String.split(meta, ";"),
         true <- "base64" in params do
      %{mime: mime, data: data}
    else
      _ -> nil
    end
  end

  def data_url(_), do: nil

  @doc "The OpenAI `input_audio.format` of an audio mime type (`audio/mpeg` → `mp3`)."
  @spec audio_format(String.t() | nil) :: String.t()
  def audio_format("audio/mpeg"), do: "mp3"
  def audio_format("audio/mp3"), do: "mp3"
  def audio_format("audio/x-wav"), do: "wav"
  def audio_format("audio/wave"), do: "wav"
  def audio_format("audio/" <> f) when f != "", do: f
  def audio_format(_), do: "wav"

  @doc "The mime type of an audio source: its own, else from its OpenAI `format`."
  @spec audio_mime(map()) :: String.t()
  def audio_mime(%{mime: "audio/" <> _ = mime}), do: mime
  def audio_mime(%{format: "mp3"}), do: "audio/mpeg"
  def audio_mime(%{format: f}) when is_binary(f) and f != "", do: "audio/" <> f
  def audio_mime(_), do: "audio/wav"

  @doc "The data URL of a base64 source."
  @spec to_data_url(map()) :: String.t()
  def to_data_url(%{mime: mime, data: data}), do: "data:#{mime};base64,#{data}"

  @doc "A cache marker from an Anthropic / OpenRouter `cache_control` object."
  @spec cache(term()) :: nil | %{ttl: :m5 | :h1}
  def cache(%{"type" => "ephemeral"} = c), do: %{ttl: if(c["ttl"] == "1h", do: :h1, else: :m5)}
  def cache(_), do: nil

  @doc "The `cache_control` object of a cache marker (nil stays nil)."
  @spec cache_control(nil | map()) :: map() | nil
  def cache_control(nil), do: nil
  def cache_control(%{ttl: :h1}), do: %{"type" => "ephemeral", "ttl" => "1h"}
  def cache_control(_), do: %{"type" => "ephemeral"}

  @doc "The plain text of `blocks` (text blocks joined)."
  @spec text(list()) :: String.t()
  def text(blocks),
    do:
      blocks
      |> Enum.flat_map(fn
        {:text, t, _} -> [t]
        _ -> []
      end)
      |> Enum.join()

  @doc "An id for a synthesized item (`prefix_` + 24 hex chars)."
  @spec id(String.t()) :: String.t()
  def id(prefix), do: prefix <> "_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

  @doc "The OpenRouter `reasoning_details[].format` of a family."
  @spec family_format(atom()) :: String.t()
  def family_format(:anthropic), do: "anthropic-claude-v1"
  def family_format(:google), do: "google-gemini-v1"
  def family_format(:openai), do: "openai-responses-v1"
  def family_format(_), do: "unknown"

  @doc "The family of an OpenRouter `reasoning_details[].format`."
  @spec format_family(term()) :: atom()
  def format_family("anthropic" <> _), do: :anthropic
  def format_family("google" <> _), do: :google
  def format_family("openai-responses" <> _), do: :openai
  def format_family(_), do: :openrouter
end
