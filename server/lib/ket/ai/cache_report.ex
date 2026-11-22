defmodule Ket.AI.CacheReport do
  @moduledoc """
  OpenRouter-shaped cache and cost reporting (04 §8.5).

    * OA-format responses (`:oa_chat`, `:oa_resp`) get their `usage` object extended: `prompt_tokens_details`
      (`input_tokens_details` for Responses) `.cached_tokens` and `.cache_write_tokens`, `cost` (USD float),
      `is_byok: true`, `cost_details.upstream_inference_cost` and `cache_discount` (USD, `uncached − cost`, negative
      when writes cost more than reads saved). Fields the upstream already set (OpenRouter's own `cost`,
      `cost_details`, `cache_discount`) are kept. Non-streamed: `body/3` rewrites the usage object in place (the
      other bytes are untouched). Streamed: `Stream` rewrites the final usage chunk.
    * Every non-streamed response also gets the headers `ket-cost-micros`, `ket-cache-read-tokens` and
      `ket-cache-write-tokens` (`headers/2`); AN and GM bodies stay unchanged so native SDK types stay valid.

  Cost fields are left out when neither prices nor an upstream cost are known (no made-up zero).
  """
  alias Ket.AI.{Cost, Usage}

  @doc "Whether `format`'s usage is rewritten in the body."
  def oa?(format), do: format in [:oa_chat, :oa_resp]

  @doc "The OpenRouter-shaped form of an upstream OA `usage` map (`:json`-decoded) at `prices`."
  @spec oa_usage(atom(), map(), Cost.prices() | nil) :: map()
  def oa_usage(format, raw, prices) do
    u = Usage.normalize(format, raw)
    c = Cost.compute(u, prices, format)
    written = writes(u)
    {details, out_details, out_key} = keys(format)

    d = if is_map(raw[details]), do: raw[details], else: %{}
    od = if is_map(raw[out_details]), do: raw[out_details], else: %{}

    raw
    |> Map.put(
      details,
      d
      |> Map.put("cached_tokens", u.cache_read)
      |> Map.put("cache_write_tokens", written)
      |> Map.put_new("audio_tokens", 0)
    )
    |> Map.put(out_details, Map.put_new(od, out_key, u.reasoning))
    |> Map.put("is_byok", true)
    |> money(c)
  end

  defp keys(:oa_resp), do: {"input_tokens_details", "output_tokens_details", "reasoning_tokens"}
  defp keys(_), do: {"prompt_tokens_details", "completion_tokens_details", "reasoning_tokens"}

  defp money(raw, %{cost_micros: nil}), do: raw

  defp money(raw, c) do
    cost = usd(c.cost_micros)
    cd = if is_map(raw["cost_details"]), do: raw["cost_details"], else: %{}

    raw =
      raw
      |> Map.put_new("cost", cost)
      |> Map.put("cost_details", Map.put_new(cd, "upstream_inference_cost", cost))

    case c.cache_savings_micros do
      nil -> raw
      s -> Map.put_new(raw, "cache_discount", usd(s))
    end
  end

  defp usd(micros), do: micros / 1_000_000

  @doc "Total cache-write tokens of a normalized usage."
  @spec writes(map() | nil) :: non_neg_integer()
  def writes(nil), do: 0

  def writes(u),
    do:
      u.cache_write_5m + Map.get(u, :cache_write_1h, 0) + Map.get(u, :cache_write_30m, 0) +
        Map.get(u, :cache_write_12h, 0)

  @doc "A non-streamed OA body with its usage object rewritten (unchanged when it has none or is not OA)."
  @spec body(atom(), binary(), Cost.prices() | nil) :: binary()
  def body(format, body, prices) when is_binary(body) do
    with true <- oa?(format),
         {start, len} <- Usage.locate(format, body),
         %{} = raw <- Usage.decode(binary_part(body, start, len)) do
      rest = start + len

      IO.iodata_to_binary([
        binary_part(body, 0, start),
        :json.encode(oa_usage(format, raw, prices)),
        binary_part(body, rest, byte_size(body) - rest)
      ])
    else
      _ -> body
    end
  end

  def body(_format, body, _prices), do: body

  @doc "`ket-cost-micros`, `ket-cache-read-tokens`, `ket-cache-write-tokens` for a normalized usage and its cost."
  @spec headers(map() | nil, Cost.t()) :: [{String.t(), String.t()}]
  def headers(nil, _c), do: []

  def headers(u, c) do
    cost = if c.cost_micros, do: [{"ket-cost-micros", Integer.to_string(c.cost_micros)}], else: []

    cost ++
      [
        {"ket-cache-read-tokens", Integer.to_string(u.cache_read)},
        {"ket-cache-write-tokens", Integer.to_string(writes(u))}
      ]
  end

  defmodule Stream do
    @moduledoc """
    Rewrites the usage chunk of an OA-format stream (04 §8.5) while every other byte passes unchanged. Complete
    lines go out at once; an incomplete last line is held until its newline (SSE clients cannot use a partial line
    anyway), at most `@max_tail` bytes, past which it is flushed unchanged.
    """
    alias Ket.AI.CacheReport

    @max_tail 1_048_576
    @marker "\"usage\":{"

    defstruct [:format, :prices, tail: ""]

    @type t :: %__MODULE__{}

    @doc "A rewriter for `format` at `prices`, or nil when `format` is not OA."
    def new(format, prices),
      do: if(CacheReport.oa?(format), do: %__MODULE__{format: format, prices: prices})

    @doc "`{bytes_to_send, state}` for one upstream chunk."
    @spec feed(t() | nil, binary()) :: {iodata(), t() | nil}
    def feed(nil, bin), do: {bin, nil}

    def feed(%{tail: tail} = s, bin) do
      data = if tail == "", do: bin, else: tail <> bin

      case last_newline(data) do
        nil when byte_size(data) > @max_tail ->
          {data, %{s | tail: ""}}

        nil ->
          {[], %{s | tail: data}}

        p ->
          complete = binary_part(data, 0, p + 1)
          rest = binary_part(data, p + 1, byte_size(data) - p - 1)
          {rewrite(s, complete), %{s | tail: rest}}
      end
    end

    @doc "The held bytes at upstream EOF."
    @spec flush(t() | nil) :: iodata()
    def flush(nil), do: []
    def flush(%{tail: tail}), do: tail

    defp last_newline(data) do
      case :binary.matches(data, "\n") do
        [] -> nil
        ms -> ms |> List.last() |> elem(0)
      end
    end

    defp rewrite(s, complete) do
      if :binary.match(complete, @marker) == :nomatch do
        complete
      else
        complete
        |> :binary.split("\n", [:global])
        |> Enum.map(&line(s, &1))
        |> Enum.intersperse("\n")
      end
    end

    defp line(s, "data:" <> data = line) do
      {json, cr} = split_cr(data)

      with true <- :binary.match(json, @marker) != :nomatch,
           %{} = m <- Ket.AI.Usage.decode(json),
           path = path(s.format),
           %{} = raw <- get_path(m, path) do
        [
          "data: ",
          :json.encode(put_in(m, path, CacheReport.oa_usage(s.format, raw, s.prices))),
          cr
        ]
      else
        _ -> line
      end
    end

    defp line(_s, line), do: line

    defp split_cr(data) do
      size = byte_size(data)

      if size > 0 and :binary.last(data) == ?\r,
        do: {binary_part(data, 0, size - 1), "\r"},
        else: {data, ""}
    end

    defp get_path(m, [k]), do: m[k]

    defp get_path(m, [k | rest]) do
      case m[k] do
        %{} = n -> get_path(n, rest)
        _ -> nil
      end
    end

    defp path(:oa_resp), do: ["response", "usage"]
    defp path(_), do: ["usage"]
  end
end
