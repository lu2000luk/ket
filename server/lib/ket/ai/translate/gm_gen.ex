defmodule Ket.AI.Translate.GMGen do
  @moduledoc """
  Gemini `generateContent` (`gm_gen`) ↔ IR (04 §5.3, §5.4). Roles are `user` / `model`; tool results are
  `functionResponse` parts in a user turn, whose `name` comes from the IR (rebuilt from the id → name map over the
  history when the client format does not carry it). Thought signatures ride on the part that follows them: an IR
  `{:reasoning, :google, %{signature}}` block without text attaches its signature to the next part. On models with
  the `thought_signatures` flag (Gemini 3), a model turn whose function calls carry no Google signature (history
  from another family) gets Gemini's documented dummy signature on its first call **[verify value]**.

  Gemini streams have no start or end event: every SSE event is a whole `GenerateContentResponse`, function calls
  arrive whole, and `usageMetadata` is cumulative. The encoder buffers streamed tool arguments and sends each call
  in one event.
  """
  import Ket.AI.IR, only: [g: 2, s: 2, l: 2, m: 2, compact: 1, fail!: 2]

  alias Ket.AI.IR
  alias Ket.AI.IR.{Request, Response}
  alias Ket.AI.Usage

  @known ~w(contents systemInstruction tools toolConfig generationConfig)
  @dummy_signature "skip_thought_signature_validator"
  @levels %{"minimal" => :minimal, "low" => :low, "medium" => :medium, "high" => :high}

  # --- request ----------------------------------------------------------------------------------------------------

  @doc "Decodes a client body (`model` from the path): `{ir, warnings}`."
  @spec decode_request(map(), String.t() | nil, boolean()) :: {Request.t(), [String.t()]}
  def decode_request(body, model, stream) do
    system = body |> m("systemInstruction") |> l("parts") |> Enum.flat_map(&sys_part/1)

    {messages, _} =
      body
      |> l("contents")
      |> Enum.with_index()
      |> Enum.flat_map_reduce(%{}, fn {c, ti}, pending ->
        unless is_map(c), do: fail!(:invalid_input, "contents[] must be objects")
        {blocks, pending} = parts(l(c, "parts"), ti, pending)

        case g(c, "role") do
          "model" -> {[%{role: :assistant, content: blocks}], pending}
          r when r in ["user", "function", nil] -> {split_user(blocks), pending}
          other -> fail!(:invalid_input, "content role #{inspect(other)} is not valid")
        end
      end)

    {tools, server_tools} = tools(l(body, "tools"))
    gc = m(body, "generationConfig")
    tc = m(m(body, "toolConfig"), "functionCallingConfig")

    ir = %Request{
      model: model,
      system: system,
      messages: messages,
      tools: tools,
      server_tools: server_tools,
      tool_choice: tool_choice(s(tc, "mode"), l(tc, "allowedFunctionNames")),
      response_format: format(gc),
      reasoning: reasoning(m(gc, "thinkingConfig")),
      sampling:
        compact(%{
          temperature: num(g(gc, "temperature")),
          top_p: num(g(gc, "topP")),
          top_k: int(g(gc, "topK")),
          stop:
            case l(gc, "stopSequences") do
              [] -> nil
              list -> list
            end,
          seed: int(g(gc, "seed")),
          presence_penalty: num(g(gc, "presencePenalty")),
          frequency_penalty: num(g(gc, "frequencyPenalty")),
          logprobs: if(g(gc, "responseLogprobs") == true, do: true),
          top_logprobs: int(g(gc, "logprobs"))
        }),
      n: int(g(gc, "candidateCount")),
      max_output_tokens: int(g(gc, "maxOutputTokens")),
      stream: stream,
      passthrough_extra: %{
        gm_gen:
          body
          |> Map.drop(@known)
          |> then(fn extra ->
            gen =
              Map.drop(
                gc,
                ~w(temperature topP topK stopSequences seed presencePenalty frequencyPenalty
                                  responseLogprobs logprobs candidateCount maxOutputTokens responseMimeType
                                  responseJsonSchema responseSchema thinkingConfig)
              )

            if gen == %{}, do: extra, else: Map.put(extra, "generationConfig", gen)
          end)
      }
    }

    {ir, []}
  end

  defp sys_part(p) do
    case s(p, "text") do
      nil -> []
      t -> [{:text, t, nil}]
    end
  end

  defp split_user(blocks) do
    {results, rest} = Enum.split_with(blocks, &match?({:tool_result, _, _, _, _}, &1))
    tool = if results == [], do: [], else: [%{role: :tool, content: results}]
    user = if rest == [] and results != [], do: [], else: [%{role: :user, content: rest}]
    tool ++ user
  end

  # `pending` maps a function name to the ids of its calls not yet answered (Gemini history may omit ids)
  defp parts(list, ti, pending) do
    list
    |> Enum.with_index()
    |> Enum.flat_map_reduce(pending, fn {p, pi}, pending ->
      part(p, "call_#{ti}_#{pi}", pending)
    end)
  end

  # `pos_id` is the positional id of a call or result that carries none
  defp part(%{"thought" => true} = p, _pos_id, pending) do
    sig = s(p, "thoughtSignature")
    fam = if sig, do: :google, else: :none
    {[{:reasoning, fam, %{text: s(p, "text"), signature: sig, data: nil, id: nil}}], pending}
  end

  defp part(%{"functionCall" => %{} = fc} = p, pos_id, pending) do
    name = s(fc, "name") || fail!(:invalid_input, "functionCall.name is required")
    id = s(fc, "id") || pos_id
    pending = Map.update(pending, name, :queue.from_list([id]), &:queue.in(id, &1))
    {signature(p) ++ [{:tool_use, id, name, m(fc, "args")}], pending}
  end

  defp part(%{"functionResponse" => %{} = fr}, pos_id, pending) do
    name = s(fr, "name") || fail!(:invalid_input, "functionResponse.name is required")
    {id, pending} = answer(s(fr, "id"), name, pos_id, pending)
    response = g(fr, "response")
    {[{:tool_result, id, name, response_blocks(response), error?(response)}], pending}
  end

  defp part(%{"text" => t} = p, _pos_id, pending) when is_binary(t),
    do: {signature(p) ++ [{:text, t, nil}], pending}

  defp part(%{"inlineData" => %{} = d} = p, _pos_id, pending),
    do:
      {signature(p) ++ [video_meta(inline(s(d, "mimeType") || "", s(d, "data") || ""), p)],
       pending}

  defp part(%{"fileData" => %{} = f} = p, _pos_id, pending),
    do:
      {signature(p) ++ [video_meta(file(s(f, "mimeType") || "", s(f, "fileUri") || ""), p)],
       pending}

  defp part(%{} = p, _pos_id, _pending),
    do: fail!(:unsupported_feature, "part #{inspect(Map.keys(p))} cannot be translated")

  defp part(_p, _pos_id, _pending), do: fail!(:invalid_input, "parts[] must be objects")

  # the id of a functionResponse: its own, else the oldest unanswered call of that name. Per name a queue of call
  # ids plus `{:answered, name}`, the ids answered explicitly (skipped lazily): no O(n) list edit per part
  defp answer(id, name, _pos_id, pending) when is_binary(id),
    do: {id, Map.update(pending, {:answered, name}, MapSet.new([id]), &MapSet.put(&1, id))}

  defp answer(nil, name, pos_id, pending) do
    answered = Map.get(pending, {:answered, name}, MapSet.new())

    case next_open(Map.get(pending, name, :queue.new()), answered) do
      {id, q} -> {id, Map.put(pending, name, q)}
      nil -> {pos_id, pending}
    end
  end

  defp next_open(q, answered) do
    case :queue.out(q) do
      {{:value, id}, q} ->
        if MapSet.member?(answered, id), do: next_open(q, answered), else: {id, q}

      {:empty, _} ->
        nil
    end
  end

  defp signature(p) do
    case s(p, "thoughtSignature") do
      nil -> []
      sig -> [{:reasoning, :google, %{text: nil, signature: sig, data: nil, id: nil}}]
    end
  end

  defp error?(%{"error" => _}), do: true
  defp error?(_), do: false

  # `{"result": text}` / `{"error": text}` are the plain-text forms; anything else stays JSON
  defp response_blocks(%{"result" => t} = r) when is_binary(t) and map_size(r) == 1,
    do: [{:text, t, nil}]

  defp response_blocks(%{"error" => t} = r) when is_binary(t) and map_size(r) == 1,
    do: [{:text, t, nil}]

  defp response_blocks(%{} = r), do: [{:text, IR.json(r), nil}]
  defp response_blocks(_), do: []

  defp inline("image/" <> _ = mime, data), do: {:image, %{data: data, mime: mime}, nil}

  defp inline("audio/" <> _ = mime, data),
    do: {:audio, %{data: data, mime: mime, format: IR.audio_format(mime)}}

  defp inline("video/" <> _ = mime, data), do: {:video, %{data: data, mime: mime}}
  defp inline(mime, data), do: {:document, %{data: data, mime: mime}, nil}

  # `videoMetadata` (clip offsets, fps) sits next to the media of a video part
  defp video_meta({:video, src}, %{"videoMetadata" => %{} = meta}),
    do: {:video, Map.put(src, :video_meta, meta)}

  defp video_meta(block, _p), do: block

  # Gemini Files API URIs are file ids; other URIs are plain URLs
  defp file(mime, uri) do
    src =
      if String.starts_with?(uri, "https://generativelanguage.googleapis.com/"),
        do: %{file_id: uri},
        else: %{url: uri}

    case mime do
      "image/" <> _ -> {:image, src, nil}
      "video/" <> _ -> {:video, Map.put(src, :mime, mime)}
      "audio/" <> _ -> {:audio, Map.merge(src, %{mime: mime, format: IR.audio_format(mime)})}
      _ -> {:document, Map.put(src, :mime, mime), nil}
    end
  end

  defp tools(list) do
    Enum.reduce(list, {[], []}, fn t, {fns, other} ->
      case l(t, "functionDeclarations") do
        [] -> {fns, other ++ [{:gm_gen, t}]}
        decls -> {fns ++ Enum.map(decls, &declaration/1), other}
      end
    end)
  end

  defp declaration(d),
    do: %{
      name: s(d, "name") || fail!(:invalid_input, "functionDeclarations[].name is required"),
      description: s(d, "description"),
      parameters: g(d, "parametersJsonSchema") || g(d, "parameters"),
      strict: nil,
      cache: nil
    }

  defp tool_choice("AUTO", _), do: :auto
  defp tool_choice("NONE", _), do: :none
  defp tool_choice("ANY", [name]) when is_binary(name), do: {:tool, name}
  defp tool_choice("ANY", _), do: :required
  defp tool_choice(_, _), do: nil

  defp format(gc) do
    case {s(gc, "responseMimeType"), g(gc, "responseJsonSchema") || g(gc, "responseSchema")} do
      {"application/json", %{} = schema} -> {:json_schema, nil, schema, nil}
      {"application/json", _} -> :json_object
      _ -> nil
    end
  end

  defp reasoning(tc) do
    budget = int(g(tc, "thinkingBudget"))
    level = Map.get(@levels, s(tc, "thinkingLevel"))
    exclude = if g(tc, "includeThoughts") == false, do: true

    cond do
      budget == 0 ->
        %{effort: :none, max_tokens: nil, summary: nil, exclude: exclude}

      is_integer(budget) and budget > 0 ->
        %{effort: nil, max_tokens: budget, summary: nil, exclude: exclude}

      level ->
        %{effort: level, max_tokens: nil, summary: nil, exclude: exclude}

      true ->
        %{effort: nil, max_tokens: nil, summary: nil, exclude: nil}
    end
  end

  defp num(n) when is_number(n), do: n
  defp num(_), do: nil
  defp int(n) when is_integer(n), do: n
  defp int(_), do: nil

  @doc "Encodes the IR for a `gm_gen` upstream. `ctx`: `flags` of the target model."
  @spec encode_request(Request.t(), map()) :: map()
  def encode_request(%Request{} = ir, ctx) do
    flags = ctx.flags
    extra = Map.get(ir.passthrough_extra, :gm_gen, %{})
    sys = for {:text, t, _} <- ir.system, do: %{"text" => t}

    gen =
      compact(%{
        "temperature" => ir.sampling[:temperature],
        "topP" => ir.sampling[:top_p],
        "topK" => ir.sampling[:top_k],
        "stopSequences" => ir.sampling[:stop],
        "seed" => ir.sampling[:seed],
        "presencePenalty" => ir.sampling[:presence_penalty],
        "frequencyPenalty" => ir.sampling[:frequency_penalty],
        "responseLogprobs" => ir.sampling[:logprobs],
        "logprobs" => ir.sampling[:top_logprobs],
        "candidateCount" => ir.n,
        "maxOutputTokens" => ir.max_output_tokens,
        "thinkingConfig" => thinking(ir.reasoning, flags)
      })
      |> Map.merge(encode_format(ir.response_format))
      |> Map.merge(Map.get(extra, "generationConfig", %{}))

    compact(%{
      "systemInstruction" => if(sys == [], do: nil, else: %{"parts" => sys}),
      "contents" => contents(ir.messages, flags),
      "tools" => encode_tools(ir),
      "toolConfig" => encode_choice(ir.tool_choice),
      "generationConfig" => if(gen == %{}, do: nil, else: gen)
    })
    |> then(&Map.merge(Map.delete(extra, "generationConfig"), &1))
  end

  defp contents(msgs, flags) do
    msgs
    |> Enum.map(fn
      %{role: :assistant, content: c} -> {"model", model_parts(c, flags)}
      %{content: c} -> {"user", user_parts(c)}
    end)
    |> Enum.reject(fn {_, p} -> p == [] end)
    |> Enum.reduce([], fn
      {role, p}, [{role, prev} | rest] -> [{role, prev ++ p} | rest]
      item, acc -> [item | acc]
    end)
    |> Enum.reverse()
    |> Enum.map(fn {role, p} -> %{"role" => role, "parts" => p} end)
  end

  defp user_parts(blocks), do: Enum.flat_map(blocks, &user_part/1)

  defp user_part({:text, t, _}), do: [%{"text" => t}]
  defp user_part({:image, src, _}), do: [media(src, "image/png")]
  defp user_part({:document, src, _}), do: [media(src, "application/pdf")]

  defp user_part({:audio, src}), do: [media(src, IR.audio_mime(src))]

  # a URL video goes as fileData (YouTube and public URLs; Ket does not fetch videos)
  defp user_part({:video, src}) do
    part = media(src, "video/mp4")
    [if(src[:video_meta], do: Map.put(part, "videoMetadata", src.video_meta), else: part)]
  end

  defp user_part({:tool_result, id, name, inner, err}) do
    text = IR.text(inner)

    response =
      case Usage.decode(text) do
        %{} = obj when not err -> obj
        _ -> %{if(err, do: "error", else: "result") => text}
      end

    [
      %{
        "functionResponse" =>
          compact(%{"name" => name || "tool", "id" => id, "response" => response})
      }
    ]
  end

  defp user_part(_), do: []

  defp media(%{data: d} = src, default),
    do: %{"inlineData" => %{"mimeType" => src[:mime] || default, "data" => d}}

  defp media(%{file_id: uri} = src, default),
    do: %{"fileData" => %{"mimeType" => src[:mime] || default, "fileUri" => uri}}

  defp media(%{url: url} = src, default),
    do: %{"fileData" => %{"mimeType" => src[:mime] || default, "fileUri" => url}}

  # signatures attach to the next part; foreign function-call turns get the dummy on their first call
  defp model_parts(blocks, flags), do: model_parts(blocks, nil, false, flags, [])

  defp model_parts([], nil, _signed, _flags, acc), do: Enum.reverse(acc)

  defp model_parts([], pending, _signed, _flags, acc),
    do: Enum.reverse([%{"text" => "", "thoughtSignature" => pending} | acc])

  defp model_parts([b | rest], pending, signed, flags, acc) do
    case b do
      {:reasoning, :google, %{text: t, signature: sig}} when is_binary(t) ->
        part = compact(%{"text" => t, "thought" => true, "thoughtSignature" => sig})
        model_parts(rest, pending, signed, flags, [part | acc])

      {:reasoning, :google, %{signature: sig}} when is_binary(sig) ->
        model_parts(rest, sig, signed, flags, acc)

      {:text, t, _} ->
        {part, pending} = text_part(t, pending, rest)
        model_parts(rest, pending, signed, flags, [part | acc])

      {:tool_use, id, name, input} ->
        sig = pending || if(flags.thought_signatures and not signed, do: @dummy_signature)
        call = %{"functionCall" => compact(%{"name" => name, "args" => input, "id" => id})}

        model_parts(rest, nil, true, flags, [
          compact(Map.put(call, "thoughtSignature", sig)) | acc
        ])

      _ ->
        model_parts(rest, pending, signed, flags, acc)
    end
  end

  # a function call later in the turn owns the signature (Gemini validates it there)
  defp text_part(t, nil, _rest), do: {%{"text" => t}, nil}

  defp text_part(t, pending, rest) do
    if Enum.any?(rest, &match?({:tool_use, _, _, _}, &1)),
      do: {%{"text" => t}, pending},
      else: {%{"text" => t, "thoughtSignature" => pending}, nil}
  end

  defp encode_tools(%Request{tools: [], server_tools: []}), do: nil

  defp encode_tools(ir) do
    decls =
      for t <- ir.tools,
          do:
            compact(%{
              "name" => t.name,
              "description" => t.description,
              "parametersJsonSchema" => t.parameters
            })

    fns = if decls == [], do: [], else: [%{"functionDeclarations" => decls}]
    fns ++ for({:gm_gen, raw} <- ir.server_tools, do: raw)
  end

  defp encode_choice(nil), do: nil
  defp encode_choice(:auto), do: %{"functionCallingConfig" => %{"mode" => "AUTO"}}
  defp encode_choice(:none), do: %{"functionCallingConfig" => %{"mode" => "NONE"}}
  defp encode_choice(:required), do: %{"functionCallingConfig" => %{"mode" => "ANY"}}

  defp encode_choice({:tool, n}),
    do: %{"functionCallingConfig" => %{"mode" => "ANY", "allowedFunctionNames" => [n]}}

  defp encode_format({:json_schema, _name, schema, _strict}),
    do: %{"responseMimeType" => "application/json", "responseJsonSchema" => schema}

  defp encode_format(:json_object), do: %{"responseMimeType" => "application/json"}
  defp encode_format(_), do: %{}

  defp thinking(r, flags) do
    cfg = Map.merge(thinking_budget(r, flags), include_thoughts(r))
    if cfg == %{}, do: nil, else: cfg
  end

  defp thinking_budget(%{effort: :none}, %{budget_tokens: true}), do: %{"thinkingBudget" => 0}

  defp thinking_budget(%{max_tokens: n}, %{budget_tokens: true}) when is_integer(n),
    do: %{"thinkingBudget" => n}

  defp thinking_budget(%{effort: e}, %{effort_levels: [_ | _]}) when e not in [nil, :none],
    do: %{"thinkingLevel" => Atom.to_string(e)}

  defp thinking_budget(_r, _flags), do: %{}

  defp include_thoughts(%{exclude: true}), do: %{}

  defp include_thoughts(r) do
    if r.effort not in [nil, :none] or is_integer(r.max_tokens),
      do: %{"includeThoughts" => true},
      else: %{}
  end

  # --- response ---------------------------------------------------------------------------------------------------

  @doc "Decodes an upstream `gm_gen` response body."
  @spec decode_response(map()) :: Response.t()
  def decode_response(body) do
    cand = body |> l("candidates") |> List.first() || %{}
    {content, _} = parts(l(m(cand, "content"), "parts"), 0, %{})
    content = Enum.map(content, &out_id/1)
    blocked = s(m(body, "promptFeedback"), "blockReason") != nil

    %Response{
      id: s(body, "responseId"),
      model: s(body, "modelVersion"),
      content: content,
      stop: if(blocked, do: :content_filter, else: stop(s(cand, "finishReason"), content)),
      usage:
        Usage.normalize(:gm_gen, if(is_map(g(body, "usageMetadata")), do: body["usageMetadata"]))
    }
  end

  # a positional id in a response would repeat across turns: give generated ones a random id
  defp out_id({:tool_use, "call_0_" <> _, name, input}),
    do: {:tool_use, IR.id("call"), name, input}

  defp out_id(b), do: b

  @doc "Stop reason of a Gemini `finishReason` (`tool_calls` when the content has function calls)."
  def stop(reason, content \\ [])
  def stop("MAX_TOKENS", _), do: :length

  def stop(r, _)
      when r in [
             "SAFETY",
             "RECITATION",
             "BLOCKLIST",
             "PROHIBITED_CONTENT",
             "SPII",
             "IMAGE_SAFETY"
           ],
      do: :content_filter

  def stop(_, content),
    do: if(Enum.any?(content, &match?({:tool_use, _, _, _}, &1)), do: :tool_calls, else: :stop)

  defp encode_stop(:length), do: "MAX_TOKENS"
  defp encode_stop(:content_filter), do: "SAFETY"
  defp encode_stop(_), do: "STOP"

  @doc "Encodes an IR response as a `gm_gen` body for the client."
  @spec encode_response(Response.t()) :: map()
  def encode_response(%Response{} = r) do
    parts =
      r.content
      |> Enum.map(fn
        {:reasoning, fam, %{text: t} = x} when fam != :google and is_binary(t) ->
          {:reasoning, :google, %{x | signature: nil}}

        b ->
          b
      end)
      |> model_parts(%{thought_signatures: false})

    compact(%{
      "candidates" => [
        %{
          "content" => %{"role" => "model", "parts" => parts},
          "finishReason" => encode_stop(r.stop),
          "index" => 0
        }
      ],
      "usageMetadata" => encode_usage(r.usage),
      "modelVersion" => r.model,
      "responseId" => r.id
    })
  end

  @doc "An IR usage map as Gemini `usageMetadata`."
  def encode_usage(nil), do: nil

  def encode_usage(u) do
    prompt = u.input + u.cache_read

    compact(%{
      "promptTokenCount" => prompt,
      "candidatesTokenCount" => u.output,
      "totalTokenCount" => prompt + u.output + u.reasoning,
      "cachedContentTokenCount" => if(u.cache_read > 0, do: u.cache_read),
      "thoughtsTokenCount" => if(u.reasoning > 0, do: u.reasoning)
    })
  end

  # --- stream -----------------------------------------------------------------------------------------------------

  @doc "Initial decoder state for upstream `gm_gen` SSE."
  def decoder, do: %{started: false, n: 0, tools: false}

  @doc "One upstream SSE event → `{[ir_event], state}`."
  def decode_event(_name, %{"error" => %{} = e}, st),
    do: {[{:error, s(e, "message") || "upstream error"}], st}

  def decode_event(_name, %{} = d, st) do
    {start, st} = stream_start(d, st)
    cand = d |> l("candidates") |> List.first() || %{}
    {evs, st} = Enum.flat_map_reduce(l(m(cand, "content"), "parts"), st, &stream_part/2)

    # a blocked prompt streams only promptFeedback, no candidate (as the non-stream decoder)
    stop =
      if s(m(d, "promptFeedback"), "blockReason"),
        do: [{:stop, :content_filter}],
        else: stream_stop(s(cand, "finishReason"), st)

    {start ++ evs ++ stream_usage(g(d, "usageMetadata")) ++ stop, st}
  end

  def decode_event(_name, _other, st), do: {[], st}

  defp stream_start(_d, %{started: true} = st), do: {[], st}

  defp stream_start(d, st),
    do:
      {[{:start, %{id: s(d, "responseId"), model: s(d, "modelVersion")}}], %{st | started: true}}

  defp stream_usage(%{} = u), do: [{:usage, Usage.normalize(:gm_gen, u)}]
  defp stream_usage(_), do: []

  defp stream_stop(nil, _st), do: []
  defp stream_stop(r, %{tools: true}), do: [{:stop, stop(r, [{:tool_use, nil, nil, nil}])}]
  defp stream_stop(r, _st), do: [{:stop, stop(r, [])}]

  defp stream_sig(p) do
    case s(p, "thoughtSignature") do
      nil -> []
      sig -> [{:reasoning_sig, :google, sig}]
    end
  end

  defp stream_part(%{"thought" => true} = p, st) do
    text = if s(p, "text") in [nil, ""], do: [], else: [{:reasoning, :google, p["text"]}]
    {text ++ stream_sig(p), st}
  end

  defp stream_part(%{"functionCall" => %{} = fc} = p, st) do
    i = st.n
    id = s(fc, "id") || IR.id("call")
    evs = [{:tool_start, i, id, s(fc, "name") || ""}, {:tool_args, i, IR.json(m(fc, "args"))}]
    {stream_sig(p) ++ evs, %{st | n: i + 1, tools: true}}
  end

  defp stream_part(%{"text" => t} = p, st) when is_binary(t),
    do: {stream_sig(p) ++ if(t == "", do: [], else: [{:text, t}]), st}

  defp stream_part(%{} = p, st), do: {stream_sig(p), st}
  defp stream_part(_p, st), do: {[], st}

  @doc "Initial encoder state for a `gm_gen` client stream."
  def encoder,
    do: %{model: nil, id: nil, tools: %{}, order: [], pending: nil, stop: :stop, usage: nil}

  @doc "One IR event → `{iodata, state}` of client SSE."
  def encode_event({:start, meta}, st), do: {[], %{st | model: meta[:model], id: meta[:id]}}

  def encode_event({:text, t}, st) do
    {tools, st} = flush_tools(st)
    {part, st} = with_sig(%{"text" => t}, st)
    {[tools, chunk(st, [part])], st}
  end

  def encode_event({:reasoning, _fam, t}, st),
    do: {chunk(st, [%{"text" => t, "thought" => true}]), st}

  def encode_event({:reasoning_sig, :google, sig}, st), do: {[], %{st | pending: sig}}

  def encode_event({:tool_start, i, id, name}, st) do
    tool = %{id: id, name: name, args: [], sig: st.pending}
    {[], %{st | tools: Map.put(st.tools, i, tool), order: st.order ++ [i], pending: nil}}
  end

  def encode_event({:tool_args, i, a}, st) do
    case Map.fetch(st.tools, i) do
      {:ok, t} -> {[], %{st | tools: Map.put(st.tools, i, %{t | args: [t.args | a]})}}
      :error -> {[], st}
    end
  end

  def encode_event({:stop, reason}, st), do: {[], %{st | stop: reason}}
  def encode_event({:usage, u}, st), do: {[], %{st | usage: u}}

  def encode_event(:end, st) do
    {tools, st} = flush_tools(st)
    {part, st} = with_sig(%{"text" => ""}, st)

    last =
      frame(
        compact(%{
          "candidates" => [
            %{
              "content" => %{"role" => "model", "parts" => [part]},
              "finishReason" => encode_stop(st.stop),
              "index" => 0
            }
          ],
          "usageMetadata" => encode_usage(st.usage),
          "modelVersion" => st.model,
          "responseId" => st.id
        })
      )

    {[tools, last], st}
  end

  def encode_event(_ev, st), do: {[], st}

  defp with_sig(part, %{pending: nil} = st), do: {part, st}

  defp with_sig(part, st),
    do: {Map.put(part, "thoughtSignature", st.pending), %{st | pending: nil}}

  defp flush_tools(%{order: []} = st), do: {[], st}

  defp flush_tools(st) do
    parts =
      for i <- st.order do
        t = st.tools[i]
        {args, _} = IR.args(IO.iodata_to_binary(t.args))
        call = %{"functionCall" => compact(%{"name" => t.name, "args" => args, "id" => t.id})}
        if t.sig, do: Map.put(call, "thoughtSignature", t.sig), else: call
      end

    {chunk(st, parts), %{st | tools: %{}, order: []}}
  end

  defp chunk(st, parts),
    do:
      frame(
        compact(%{
          "candidates" => [%{"content" => %{"role" => "model", "parts" => parts}, "index" => 0}],
          "modelVersion" => st.model,
          "responseId" => st.id
        })
      )

  defp frame(map), do: ["data: ", :json.encode(map), "\r\n\r\n"]
end
