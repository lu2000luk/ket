defmodule Ket.AI.Text do
  @moduledoc """
  The text inside chat bodies, per wire format (04 §12.3: detectors run on JSON string values only), for guardrails
  (§14) and the playground (§15.2):

    * `map_request/4` / `map_response/4` fold a function over the content strings of a decoded request or response
      body (messages, system prompts, contents, outputs), rewriting them; structural strings (`role`, `type`, ids,
      tool names, media URLs, base64 media `data`) are skipped, but never inside tool arguments (`input`, `args`,
      `arguments`), where every string is the caller's. Signed or opaque reasoning (`thinking`, `redacted_thinking`,
      `reasoning` blocks) is left untouched: a rewrite would break its signature.
    * `output/2` is the assistant text of a non-streamed response (first choice or candidate).
    * `sse_output/2` rebuilds the assistant text of a streamed response from its SSE bytes.
  """

  alias Ket.AI.Usage

  @skip ~w(role type id tool_call_id tool_use_id call_id name media_type mime_type mimeType url
    image_url file_id signature model cache_control finish_reason stop_reason finishReason object status)
  # objects whose strings are all caller data (tool `input` / `args` / `arguments`, Gemini functionResponse
  # `response`): walked without skipping any key
  @raw ~w(input args arguments response)
  @signed ~w(thinking redacted_thinking reasoning)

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

  @doc """
  The request's turns in order, `[{role, text}]`: role `:system` (system / developer prompts), `:user`, `:assistant`
  or `:tool` (tool and function results), text its content strings joined with newlines (04 §8.8, §14).
  """
  @spec turns(atom(), map()) :: [{:system | :user | :assistant | :tool, String.t()}]
  def turns(:oa_chat, %{"messages" => ms}) when is_list(ms), do: messages(ms)

  def turns(:an_msg, %{} = b), do: system(b["system"]) ++ messages(List.wrap(b["messages"]))

  def turns(:oa_resp, %{} = b) do
    input =
      case b["input"] do
        s when is_binary(s) ->
          [{:user, s}]

        l when is_list(l) ->
          Enum.map(l, fn
            %{"type" => t} = i when t in ["function_call_output", "custom_tool_call_output"] ->
              {:tool, strings(i)}

            %{} = i ->
              {role(i["role"]), strings(i)}

            s ->
              {:user, strings(s)}
          end)

        _ ->
          []
      end

    system(b["instructions"]) ++ input
  end

  def turns(:gm_gen, %{} = b),
    do: system(b["systemInstruction"]) ++ messages(List.wrap(b["contents"]))

  def turns(_format, _body), do: []

  defp system(nil), do: []
  defp system(s), do: [{:system, strings(s)}]

  defp messages(ms), do: for(%{} = m <- ms, do: {role(m["role"]), strings(m)})

  defp role(r) when r in ["system", "developer"], do: :system
  defp role(r) when r in ["assistant", "model"], do: :assistant
  defp role(r) when r in ["tool", "function"], do: :tool
  defp role(_), do: :user

  defp strings(v) do
    {_, acc} = walk(v, [], fn s, acc -> {s, [s | acc]} end, false)
    acc |> Enum.reverse() |> Enum.join("\n")
  end

  defp map_roots(body, roots, acc, fun) when is_map(body) do
    Enum.reduce(roots, {body, acc}, fn root, {b, acc} ->
      case b do
        %{^root => v} ->
          {v, acc} = walk(v, acc, fun, false)
          {Map.put(b, root, v), acc}

        _ ->
          {b, acc}
      end
    end)
  end

  defp map_roots(body, _roots, acc, _fun), do: {body, acc}

  defp walk(s, acc, fun, _raw) when is_binary(s), do: fun.(s, acc)

  defp walk(l, acc, fun, raw) when is_list(l),
    do: Enum.map_reduce(l, acc, &walk(&1, &2, fun, raw))

  defp walk(%{} = m, acc, fun, true), do: walk_map(m, acc, fun, fn _k -> true end)
  defp walk(%{"type" => t} = m, acc, _fun, false) when t in @signed, do: {m, acc}
  defp walk(%{} = m, acc, fun, false), do: walk_map(m, acc, fun, &(&1 in @raw))

  defp walk(v, acc, _fun, _raw), do: {v, acc}

  defp walk_map(m, acc, fun, raw?) do
    Enum.reduce(m, {m, acc}, fn {k, v}, {m, acc} ->
      if not raw?.(k) and skip?(k, m) do
        {m, acc}
      else
        {v, acc} = walk(v, acc, fun, raw?.(k))
        {Map.put(m, k, v), acc}
      end
    end)
  end

  # `data` is media only beside a base64 / mime / audio-format tag (Anthropic `source`, Gemini `inlineData`, OpenAI
  # `input_audio`); a plain-text document's `data` is read by the model
  defp skip?("data", m),
    do:
      m["type"] == "base64" or Map.has_key?(m, "mimeType") or Map.has_key?(m, "mime_type") or
        Map.has_key?(m, "format")

  defp skip?(k, _m), do: k in @skip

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
      case Usage.decode(data) do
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
