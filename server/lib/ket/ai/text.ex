defmodule Ket.AI.Text do
  @moduledoc """
  The text inside chat bodies, per wire format (04 §12.3: detectors run on JSON string values only), for guardrails
  (§14) and the playground (§15.2):

    * `map_request/4` / `map_response/4` fold a function over the content strings of a decoded request or response
      body (messages, system prompts, contents, outputs), rewriting them; structural strings (`role`, `type`, ids,
      tool names, media data and URLs) are skipped.
    * `output/2` is the assistant text of a non-streamed response (first choice or candidate).
    * `sse_output/2` rebuilds the assistant text of a streamed response from its SSE bytes.
  """

  @skip ~w(role type id tool_call_id tool_use_id call_id name media_type mime_type mimeType data url
    image_url file_id signature model cache_control finish_reason stop_reason finishReason object status)

  @request_roots %{
    oa_chat: ["messages"],
    oa_resp: ["input", "instructions"],
    an_msg: ["system", "messages"],
    gm_gen: ["contents", "systemInstruction"]
  }
  @response_roots %{
    oa_chat: ["choices"],
    oa_resp: ["output"],
    an_msg: ["content"],
    gm_gen: ["candidates"]
  }

  @doc "JSON bytes of `term`; both `nil` (rows, Ops) and `:null` (`:json.decode/1`) encode as `null`."
  @spec encode(term()) :: binary()
  def encode(term) do
    term
    |> :json.encode(fn
      nil, _enc -> "null"
      other, enc -> :json.encode_value(other, enc)
    end)
    |> IO.iodata_to_binary()
  end

  @doc "Folds `fun.(string, acc) :: {string, acc}` over the request's content strings."
  @spec map_request(atom(), map(), acc, (String.t(), acc -> {String.t(), acc})) :: {map(), acc}
        when acc: term()
  def map_request(format, body, acc, fun),
    do: map_roots(body, @request_roots[format] || [], acc, fun)

  @doc "Folds `fun` over the response's content strings."
  @spec map_response(atom(), map(), acc, (String.t(), acc -> {String.t(), acc})) :: {map(), acc}
        when acc: term()
  def map_response(format, body, acc, fun),
    do: map_roots(body, @response_roots[format] || [], acc, fun)

  @doc "Every content string of the request, in order."
  @spec request_strings(atom(), map()) :: [String.t()]
  def request_strings(format, body) do
    {_, acc} = map_request(format, body, [], fn s, acc -> {s, [s | acc]} end)
    Enum.reverse(acc)
  end

  defp map_roots(body, roots, acc, fun) when is_map(body) do
    Enum.reduce(roots, {body, acc}, fn root, {b, acc} ->
      case b do
        %{^root => v} ->
          {v, acc} = walk(v, acc, fun)
          {Map.put(b, root, v), acc}

        _ ->
          {b, acc}
      end
    end)
  end

  defp map_roots(body, _roots, acc, _fun), do: {body, acc}

  defp walk(s, acc, fun) when is_binary(s), do: fun.(s, acc)

  defp walk(l, acc, fun) when is_list(l) do
    {l, acc} = Enum.map_reduce(l, acc, &walk(&1, &2, fun))
    {l, acc}
  end

  defp walk(%{} = m, acc, fun) do
    Enum.reduce(m, {m, acc}, fn
      {k, _v}, {m, acc} when k in @skip ->
        {m, acc}

      {k, v}, {m, acc} ->
        {v, acc} = walk(v, acc, fun)
        {Map.put(m, k, v), acc}
    end)
  end

  defp walk(v, acc, _fun), do: {v, acc}

  @doc "The assistant text of a decoded non-streamed response (first choice / candidate); `\"\"` when none."
  @spec output(atom(), map()) :: String.t()
  def output(:oa_chat, %{"choices" => [%{"message" => %{"content" => c}} | _]}), do: content(c)

  def output(:oa_resp, %{"output" => out}) when is_list(out) do
    for %{"type" => "message", "content" => parts} <- out,
        is_list(parts),
        %{"text" => t} <- parts,
        is_binary(t),
        into: "",
        do: t
  end

  def output(:an_msg, %{"content" => parts}) when is_list(parts), do: content(parts)

  def output(:gm_gen, %{"candidates" => [%{"content" => %{"parts" => parts}} | _]})
      when is_list(parts),
      do: content(parts)

  def output(_format, _body), do: ""

  defp content(c) when is_binary(c), do: c

  defp content(parts) when is_list(parts),
    do: for(%{"text" => t} <- parts, is_binary(t), into: "", do: t)

  defp content(_), do: ""

  @doc "The assistant text carried by a streamed response's SSE bytes (deltas joined)."
  @spec sse_output(atom(), iodata()) :: String.t()
  def sse_output(format, sse) do
    sse
    |> IO.iodata_to_binary()
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> Enum.flat_map(fn
      "data:" <> data -> [String.trim_leading(data)]
      _ -> []
    end)
    |> Enum.map_join(fn data ->
      case Ket.AI.Usage.decode(data) do
        %{} = ev -> delta(format, ev)
        _ -> ""
      end
    end)
  end

  defp delta(:oa_chat, %{"choices" => [%{"delta" => %{"content" => c}} | _]}) when is_binary(c),
    do: c

  defp delta(:oa_resp, %{"type" => "response.output_text.delta", "delta" => d}) when is_binary(d),
    do: d

  defp delta(:an_msg, %{"type" => "content_block_delta", "delta" => %{"text" => t}})
       when is_binary(t),
       do: t

  defp delta(:gm_gen, %{"candidates" => [%{"content" => %{"parts" => parts}} | _]})
       when is_list(parts),
       do: content(parts)

  defp delta(_format, _ev), do: ""
end
