defmodule Ket.AI.Usage do
  @moduledoc """
  Usage extraction and normalization (04 §3.2 step 9, §5.5). `extract/2` finds the `usage` (`usageMetadata` for
  Gemini) object of a non-streamed body with `:binary.matches/2` and decodes only that subtree, falling back to a full
  decode; `normalize/2` maps a provider's usage object to the IR fields:

    * `input` (uncached prompt tokens), `output`, `cache_read`, `cache_write_5m`, `cache_write_1h`,
      `cache_write_30m`, `cache_write_12h` (OpenAI explicit cache TTLs), `reasoning`,
      `upstream_cost_micros` (OpenRouter `usage.cost` in USD), all non-negative integers (`upstream_cost_micros`
      nil when not reported);
    * the non-token units of 04 §24.1: `images_out`, `audio_seconds_in`, `audio_seconds_out`, `video_seconds`,
      `input_chars`, `search_units` (0 when not applicable; seconds may be floats).

  Formats: `:oa_chat` (also OpenRouter), `:oa_resp`, `:an_msg`, `:gm_gen`, and the kinds `:oa_embed` (OpenAI
  embeddings: `prompt_tokens`, OpenRouter `cost`) and `:rerank` (`usage.search_units`, Cohere's
  `meta.billed_units.search_units`, or Jina-style `usage.total_tokens` as input tokens), and `:oa_image` (OpenAI
  images: `input_tokens`/`output_tokens` (or the chat names), `images`, OpenRouter `cost`; the proxy sets
  `images_out` from the images it returned).
  """

  @type t :: %{
          input: non_neg_integer(),
          output: non_neg_integer(),
          cache_read: non_neg_integer(),
          cache_write_5m: non_neg_integer(),
          cache_write_1h: non_neg_integer(),
          cache_write_30m: non_neg_integer(),
          cache_write_12h: non_neg_integer(),
          reasoning: non_neg_integer(),
          upstream_cost_micros: non_neg_integer() | nil,
          images_out: non_neg_integer(),
          audio_seconds_in: number(),
          audio_seconds_out: number(),
          video_seconds: number(),
          input_chars: non_neg_integer(),
          search_units: non_neg_integer()
        }

  @doc "`{usage_map_or_nil, finish_reason_or_nil}` of a complete non-streamed response body."
  @spec extract(atom(), binary()) :: {map() | nil, String.t() | nil}
  # Cohere-shaped rerank answers bill in `meta.billed_units`
  def extract(:rerank, body) when is_binary(body) do
    case find(body, "\"usage\":{") do
      nil -> {find(body, "\"billed_units\":{"), nil}
      u -> {u, nil}
    end
  end

  # a Decisions answer is keyed by the client's question names: only the top-level `usage` is the usage
  def extract(:or_decision, body) when is_binary(body), do: {field(decode(body), "usage"), nil}

  def extract(format, body) when is_binary(body) do
    {key, finish_key} = keys(format)
    {find(body, key), string_after(body, finish_key)}
  end

  defp find(body, key) do
    case :binary.matches(body, key) do
      [] -> nil
      matches -> subtree(body, matches |> List.last() |> elem(0), byte_size(key) - 1, key)
    end
  end

  @doc """
  `{start, length}` of the usage object (`usageMetadata` for Gemini) of a non-streamed body, the same one `extract/2`
  reads, or nil (cache reporting rewrites it in place, 04 §8.5).
  """
  @spec locate(atom(), binary()) :: {non_neg_integer(), pos_integer()} | nil
  def locate(format, body) do
    {key, _} = keys(format)

    with [_ | _] = matches <- :binary.matches(body, key),
         start = (matches |> List.last() |> elem(0)) + byte_size(key) - 1,
         {:ok, len} <- object_len(body, start) do
      {start, len}
    else
      _ -> nil
    end
  end

  defp keys(:gm_gen), do: {"\"usageMetadata\":{", "\"finishReason\":\""}
  defp keys(:an_msg), do: {"\"usage\":{", "\"stop_reason\":\""}
  defp keys(f) when f in [:oa_resp, :gm_int], do: {"\"usage\":{", "\"status\":\""}
  defp keys(_), do: {"\"usage\":{", "\"finish_reason\":\""}

  # the object starting at `pos + offset`; a body we cannot slice is decoded whole
  defp subtree(body, pos, offset, key) do
    start = pos + offset

    with {:ok, len} <- object_len(body, start),
         %{} = m <- decode(binary_part(body, start, len)) do
      m
    else
      _ -> full(body, key)
    end
  end

  defp full(body, "\"usageMetadata\":{"), do: field(decode(body), "usageMetadata")
  defp full(body, "\"billed_units\":{"), do: field(field(decode(body), "meta"), "billed_units")
  defp full(body, _), do: field(decode(body), "usage")

  defp field(%{} = m, k), do: if(is_map(m[k]), do: m[k])
  defp field(_, _), do: nil

  @doc "Decodes JSON (`:json`), nil when it is not valid."
  @spec decode(binary()) :: term()
  def decode(bin) do
    :json.decode(bin)
  rescue
    _ -> nil
  end

  @doc """
  Length of the JSON object starting at byte `start` of `bin` (strings and escapes respected), or `:error` when it
  does not close inside `bin`.
  """
  @spec object_len(binary(), non_neg_integer()) :: {:ok, pos_integer()} | :error
  def object_len(bin, start), do: scan(bin, start, start, 0, false)

  defp scan(bin, start, i, depth, in_str) when i < byte_size(bin) do
    case :binary.at(bin, i) do
      ?\\ when in_str -> scan(bin, start, i + 2, depth, true)
      ?" -> scan(bin, start, i + 1, depth, not in_str)
      ?{ when not in_str -> scan(bin, start, i + 1, depth + 1, false)
      ?} when not in_str and depth == 1 -> {:ok, i + 1 - start}
      ?} when not in_str -> scan(bin, start, i + 1, depth - 1, false)
      _ -> scan(bin, start, i + 1, depth, in_str)
    end
  end

  defp scan(_bin, _start, _i, _depth, _in_str), do: :error

  @doc "The JSON string value right after the first `prefix` (which ends with the opening quote), or nil."
  @spec string_after(binary(), binary()) :: String.t() | nil
  def string_after(bin, prefix) do
    case :binary.match(bin, prefix) do
      {p, l} ->
        start = p + l

        case string_len(bin, start) do
          {:ok, n} when n <= 64 -> binary_part(bin, start, n)
          _ -> nil
        end

      :nomatch ->
        nil
    end
  end

  @doc "Byte length of a JSON string body starting at `start` (up to its closing quote), or `:error`."
  @spec string_len(binary(), non_neg_integer()) :: {:ok, non_neg_integer()} | :error
  def string_len(bin, start), do: str(bin, start, start)

  defp str(bin, start, i) when i < byte_size(bin) do
    case :binary.at(bin, i) do
      ?\\ -> str(bin, start, i + 2)
      ?" -> {:ok, i - start}
      _ -> str(bin, start, i + 1)
    end
  end

  defp str(_bin, _start, _i), do: :error

  @doc "Normalizes a provider usage object (`:json`-decoded, so null is `:null`) to `t()`; nil stays nil."
  @spec normalize(atom(), map() | nil) :: t() | nil
  def normalize(_format, nil), do: nil

  def normalize(:an_msg, u) do
    created = u["cache_creation"]
    w5 = int(created, "ephemeral_5m_input_tokens")
    w1 = int(created, "ephemeral_1h_input_tokens")
    w5 = if w5 + w1 == 0, do: int(u, "cache_creation_input_tokens"), else: w5

    usage(int(u, "input_tokens"), int(u, "output_tokens"),
      cache_read: int(u, "cache_read_input_tokens"),
      cache_write_5m: w5,
      cache_write_1h: w1
    )
  end

  def normalize(:gm_gen, u) do
    cached = int(u, "cachedContentTokenCount")

    usage(max(int(u, "promptTokenCount") - cached, 0), int(u, "candidatesTokenCount"),
      cache_read: cached,
      reasoning: int(u, "thoughtsTokenCount")
    )
  end

  def normalize(:oa_resp, u) do
    cached = int(u["input_tokens_details"], "cached_tokens")

    usage(max(int(u, "input_tokens") - cached, 0), int(u, "output_tokens"),
      cache_read: cached,
      reasoning: int(u["output_tokens_details"], "reasoning_tokens"),
      upstream_cost_micros: or_cost(u)
    )
  end

  def normalize(:rerank, u) do
    usage(max(int(u, "total_tokens"), int(u, "prompt_tokens")), 0,
      search_units: int(u, "search_units"),
      upstream_cost_micros: cost(u["cost"])
    )
  end

  def normalize(:oa_image, u) do
    usage(
      max(int(u, "input_tokens"), int(u, "prompt_tokens")),
      max(int(u, "output_tokens"), int(u, "completion_tokens")),
      images_out: int(u, "images"),
      upstream_cost_micros: cost(u["cost"])
    )
  end

  # audio (04 §24.5, §24.6): OpenAI transcription usage is `{type: "tokens", input_tokens, output_tokens}` or
  # `{type: "duration", seconds}`; speech SSE and the Gemini Interactions API report tokens
  def normalize(f, u) when f in [:oa_speech, :oa_transcribe, :gm_tts, :gm_int] do
    usage(
      max(int(u, "input_tokens"), int(u, "total_input_tokens")),
      max(int(u, "output_tokens"), int(u, "total_output_tokens")),
      audio_seconds_in: seconds(u["seconds"]) || 0,
      upstream_cost_micros: cost(u["cost"])
    )
  end

  # a video job's usage (04 §24.4): `video_seconds` (or OpenAI's `seconds`, a number or a numeric string)
  def normalize(:oa_video, u) do
    usage(
      max(int(u, "input_tokens"), int(u, "prompt_tokens")),
      max(int(u, "output_tokens"), int(u, "completion_tokens")),
      video_seconds: seconds(u["video_seconds"]) || seconds(u["seconds"]) || 0,
      upstream_cost_micros: cost(u["cost"])
    )
  end

  def normalize(_oa_chat, u) do
    d = u["prompt_tokens_details"]
    cached = int(d, "cached_tokens")
    written = int(d, "cache_write_tokens") + int(u, "cache_write_tokens")

    # OpenAI explicit caching splits writes by TTL (04 §5.5); the rest counts as the default 5 min bucket
    ttl = u["cache_write_tokens_details"] || (is_map(d) && d["cache_write_tokens_details"])
    w30 = int(ttl, "ttl_30m_tokens")
    w12 = int(ttl, "ttl_12h_tokens")

    usage(max(int(u, "prompt_tokens") - cached - written, 0), int(u, "completion_tokens"),
      cache_read: cached,
      cache_write_5m: max(written - w30 - w12, 0),
      cache_write_30m: w30,
      cache_write_12h: w12,
      reasoning: int(u["completion_tokens_details"], "reasoning_tokens"),
      upstream_cost_micros: or_cost(u)
    )
  end

  @doc "Merges two usage objects of one stream (later non-null fields win), as Anthropic splits them."
  @spec merge(map() | nil, map() | nil) :: map() | nil
  def merge(nil, b), do: b
  def merge(a, nil), do: a
  def merge(a, b), do: Map.merge(a, Map.reject(b, fn {_, v} -> v == :null end))

  defp usage(input, output, extra) do
    Map.merge(
      %{
        input: input,
        output: output,
        cache_read: 0,
        cache_write_5m: 0,
        cache_write_1h: 0,
        cache_write_30m: 0,
        cache_write_12h: 0,
        reasoning: 0,
        upstream_cost_micros: nil,
        images_out: 0,
        audio_seconds_in: 0,
        audio_seconds_out: 0,
        video_seconds: 0,
        input_chars: 0,
        search_units: 0
      },
      Map.new(extra)
    )
  end

  defp int(%{} = m, k) do
    case m[k] do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp int(_, _), do: 0

  @doc "A non-negative number of seconds from a number or a numeric string; nil otherwise."
  @spec seconds(term()) :: number() | nil
  def seconds(s) when is_number(s) and s >= 0, do: s

  def seconds(s) when is_binary(s) do
    case Float.parse(s) do
      {n, ""} when n >= 0 -> if n == trunc(n), do: trunc(n), else: n
      _ -> nil
    end
  end

  def seconds(_), do: nil

  # OpenRouter BYOK: `cost` is only OpenRouter's fee (a few % of the inference), the provider's spend is
  # `cost_details.upstream_inference_cost`; Ket's own rewritten usage sets both to the same total, so equal is not
  # summed
  defp or_cost(%{"is_byok" => true, "cost_details" => %{"upstream_inference_cost" => up}} = u)
       when is_number(up) do
    fee = cost(u["cost"])
    upstream = cost(up)
    if is_integer(fee) and is_integer(upstream) and up > u["cost"], do: fee + upstream, else: fee
  end

  defp or_cost(u), do: cost(u["cost"])

  # clamped: the row's Int64 cost and the spend counters must survive a hostile or buggy upstream value
  defp cost(c) when is_number(c) and c >= 4.0e12, do: 4_000_000_000_000_000_000
  defp cost(c) when is_number(c) and c >= 0, do: round(c * 1_000_000)
  defp cost(_), do: nil
end
