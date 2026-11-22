defmodule KetWeb.AI.AccountingFields do
  @moduledoc """
  OpenRouter's `usage: {include: true}` accounting in the response (04 §25.4): `cost` (USD, what budgets count,
  0 for an insured request), `is_byok`, `cost_details` (`upstream_inference_cost`, `…_prompt_cost`,
  `…_completions_cost`) and `cache_discount` (USD the cache reads saved), plus `ket_insured`.

    * `splice/4`: a non-streamed body gets the fields inserted at the start of its last `usage` object
      (`usageMetadata` for Gemini) without re-encoding the body; a body without one, or whose usage already carries
      a provider `cost` (OpenRouter), is returned unchanged.
    * `stream_event/5`: the event a stream ends with: an OpenAI chat chunk with empty `choices` and the full
      `usage` (OpenRouter's last chunk, sent before `data: [DONE]`), a Gemini chunk with only `usageMetadata`, or
      `event: ket.usage` for Anthropic Messages and OpenAI Responses (their SDKs skip unknown event types).
  """
  alias Ket.AI.{Endpoints, Usage}

  @doc "The accounting fields of `charge` (`Ket.AI.Cost.charge/3` plus `breakdown`)."
  @spec fields(map()) :: map()
  def fields(charge) do
    b = Map.get(charge, :breakdown, %{prompt: 0, completion: 0, cache_discount: 0})

    %{
      "cost" => Endpoints.usd(charge.cost),
      "is_byok" => true,
      "cost_details" => %{
        "upstream_inference_cost" => Endpoints.usd(charge.provider),
        "upstream_inference_prompt_cost" => Endpoints.usd(b.prompt),
        "upstream_inference_completions_cost" => Endpoints.usd(b.completion)
      },
      "cache_discount" => Endpoints.usd(b.cache_discount),
      "ket_insured" => charge.insured
    }
  end

  @doc "`body` with the accounting fields spliced into its usage object (see the moduledoc)."
  @spec splice(atom(), binary(), map() | nil, map()) :: binary()
  def splice(_format, body, nil, _charge), do: body

  def splice(format, body, _usage, charge) do
    key = if format == :gm_gen, do: ~s("usageMetadata":{), else: ~s("usage":{)

    with [_ | _] = matches <- :binary.matches(body, key),
         {pos, len} = List.last(matches),
         start = pos + len - 1,
         {:ok, olen} <- Usage.object_len(body, start),
         obj = binary_part(body, start, olen),
         :nomatch <- :binary.match(obj, ~s("cost":)) do
      inner = fields(charge) |> :json.encode() |> IO.iodata_to_binary()
      inner = binary_part(inner, 1, byte_size(inner) - 2)
      empty? = String.trim(binary_part(obj, 1, olen - 2)) == ""
      sep = if empty?, do: "", else: ","

      IO.iodata_to_binary([
        binary_part(body, 0, start + 1),
        inner,
        sep,
        binary_part(body, start + 1, byte_size(body) - start - 1)
      ])
    else
      _ -> body
    end
  end

  @doc "The final usage event of a stream in `format` (see the moduledoc)."
  @spec stream_event(atom(), String.t(), String.t() | nil, map(), map()) :: iodata()
  def stream_event(:oa_chat, rid, model, u, charge) do
    prompt = u.input + u.cache_read + u.cache_write_5m + u.cache_write_1h

    usage =
      Map.merge(
        %{
          "prompt_tokens" => prompt,
          "completion_tokens" => u.output,
          "total_tokens" => prompt + u.output,
          "prompt_tokens_details" => %{"cached_tokens" => u.cache_read},
          "completion_tokens_details" => %{"reasoning_tokens" => u.reasoning}
        },
        fields(charge)
      )

    data(%{
      "id" => rid,
      "object" => "chat.completion.chunk",
      "created" => System.os_time(:second),
      "model" => model || "",
      "choices" => [],
      "usage" => usage
    })
  end

  def stream_event(:gm_gen, _rid, _model, u, charge) do
    prompt = u.input + u.cache_read

    data(%{
      "usageMetadata" =>
        Map.merge(
          %{
            "promptTokenCount" => prompt,
            "candidatesTokenCount" => u.output,
            "totalTokenCount" => prompt + u.output,
            "cachedContentTokenCount" => u.cache_read,
            "thoughtsTokenCount" => u.reasoning
          },
          fields(charge)
        )
    })
  end

  def stream_event(_format, rid, _model, u, charge) do
    usage =
      Map.merge(
        %{
          "input_tokens" => u.input,
          "output_tokens" => u.output,
          "cache_read_input_tokens" => u.cache_read,
          "cache_creation_input_tokens" => u.cache_write_5m + u.cache_write_1h,
          "reasoning_tokens" => u.reasoning
        },
        fields(charge)
      )

    ["event: ket.usage\n", data(%{"type" => "ket.usage", "request_id" => rid, "usage" => usage})]
  end

  defp data(m), do: ["data: ", :json.encode(m), "\n\n"]
end
