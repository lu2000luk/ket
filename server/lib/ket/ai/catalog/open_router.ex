defmodule Ket.AI.Catalog.OpenRouter do
  @moduledoc """
  Normalizes OpenRouter's public `GET /api/v1/models` body (04 §6.1) into catalog data:

    * prices: `pricing.prompt` / `completion` / `input_cache_read` / `input_cache_write` (USD per token, decimal
      strings) → micro-USD per million tokens (`price_input`, `price_output`, `price_cache_read`,
      `price_cache_write_5m`); `pricing.request` (USD) → `price_request` in micro-USD. Negative values (variable
      pricing, e.g. `openrouter/auto`) are left out. `pricing.image` is the price of an *input* image and
      `web_search` a plugin price; neither is a §24.1 unit, so both are skipped.
    * `kind` from `architecture.output_modalities` (`embeddings` → embedding, `decisions` → decision (Jev, 04 §24.7
      **[verify]**), text → chat, image only → image, audio only → tts); `context_window` / `max_output` from `top_provider` (else `context_length`).
    * capabilities from `supported_parameters` (`tools`, `tool_choice` → forced_tool_choice,
      `structured_outputs` / `response_format` → json_schema, `reasoning` / `include_reasoning`, `temperature` →
      sampling_params) and `architecture.input_modalities` (image → vision, file → pdf, audio,
      video).
    * `tokenizer` from `architecture.tokenizer` (`GPT`, `Claude`, …: the family `Ket.AI.Transforms` estimates with).
    * `cache_mode`: explicit_markers with a cache-write price, implicit with only a cache-read price, else none.
  """

  @doc "`{:ok, %{model_id => data}}`, or `{:error, :bad_shape}` without a `data` list."
  @spec parse(term()) :: {:ok, %{String.t() => map()}} | {:error, :bad_shape}
  def parse(%{"data" => list}) when is_list(list) do
    {:ok,
     for(
       %{"id" => id} = m <- list,
       is_binary(id) and byte_size(id) in 1..256 and String.valid?(id),
       into: %{},
       do: {id, model(m)}
     )}
  end

  def parse(_), do: {:error, :bad_shape}

  defp model(m) do
    pr = map(m["pricing"])
    arch = map(m["architecture"])
    top = map(m["top_provider"])
    ins = strings(arch["input_modalities"])
    outs = strings(arch["output_modalities"])
    params = strings(m["supported_parameters"])

    %{
      "kind" => kind(outs),
      "name" => name(m["name"]),
      "tokenizer" => name(arch["tokenizer"]),
      "context_window" => int(top["context_length"]) || int(m["context_length"]),
      "max_output" => int(top["max_completion_tokens"]),
      "price_input" => usd(pr["prompt"], 12),
      "price_output" => usd(pr["completion"], 12),
      "price_cache_read" => usd(pr["input_cache_read"], 12),
      "price_cache_write_5m" => usd(pr["input_cache_write"], 12),
      "price_request" => nonzero(usd(pr["request"], 6)),
      "cache_mode" => cache_mode(pr),
      "capabilities" => caps(ins, params)
    }
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp kind(outs) do
    cond do
      "embeddings" in outs -> "embedding"
      "decisions" in outs -> "decision"
      "text" in outs or outs == [] -> "chat"
      "image" in outs -> "image"
      "audio" in outs -> "tts"
      true -> "chat"
    end
  end

  @caps [
    {"tools", "tools"},
    {"tool_choice", "forced_tool_choice"},
    {"structured_outputs", "json_schema"},
    {"response_format", "json_schema"},
    {"reasoning", "reasoning"},
    {"include_reasoning", "reasoning"},
    {"temperature", "sampling_params"}
  ]
  @modal_caps [{"image", "vision"}, {"file", "pdf"}, {"audio", "audio"}, {"video", "video"}]

  defp caps(ins, params) do
    (for({p, c} <- @caps, p in params, do: c) ++ for({i, c} <- @modal_caps, i in ins, do: c))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp cache_mode(pr) do
    cond do
      is_integer(usd(pr["input_cache_write"], 12)) -> "explicit_markers"
      is_integer(usd(pr["input_cache_read"], 12)) -> "implicit"
      true -> "none"
    end
  end

  # a decimal USD amount × 10^exp, rounded to an integer; nil when absent, unparseable or negative
  defp usd(v, exp) when is_binary(v) and byte_size(v) <= 40 do
    case Decimal.parse(v) do
      {d, ""} -> scaled(d, exp)
      _ -> nil
    end
  end

  defp usd(v, exp) when is_integer(v), do: scaled(Decimal.new(v), exp)
  defp usd(v, exp) when is_float(v), do: scaled(Decimal.from_float(v), exp)
  defp usd(_, _), do: nil

  # NaN/Infinity raise in to_integer; a huge exponent would build an enormous bignum
  defp scaled(%Decimal{coef: coef, exp: e} = d, exp) when is_integer(coef) and abs(e) <= 30 do
    if Decimal.negative?(d),
      do: nil,
      else: d |> Decimal.mult(Decimal.new(1, 1, exp)) |> Decimal.round(0) |> Decimal.to_integer()
  end

  defp scaled(_d, _exp), do: nil

  defp nonzero(0), do: nil
  defp nonzero(v), do: v

  defp int(v) when is_integer(v) and v > 0, do: v
  defp int(_), do: nil

  defp name(v) when is_binary(v), do: String.slice(v, 0, 200)
  defp name(_), do: nil

  defp map(v) when is_map(v), do: v
  defp map(_), do: %{}

  defp strings(v) when is_list(v), do: Enum.filter(v, &is_binary/1)
  defp strings(_), do: []
end
