defmodule Ket.AI.Translate.OAChat do
  @moduledoc """
  OpenAI Chat Completions (`oa_chat`, also OpenRouter's chat shape) ↔ IR (04 §5.3, §5.4): requests, responses and
  stream events. OpenRouter extensions are understood: `reasoning{effort,max_tokens,exclude,enabled}`,
  `reasoning_details[]` (replayed by family), content-part `cache_control`, `top_k`, `provider.require_parameters`.
  Fields the IR does not model are kept in `passthrough_extra.oa_chat` and re-emitted only to `oa_chat`.
  """
  import Ket.AI.IR, only: [g: 2, s: 2, l: 2, m: 2, compact: 1, fail!: 2]

  alias Ket.AI.IR
  alias Ket.AI.IR.{Request, Response}
  alias Ket.AI.{ParamMatrix, Usage}

  @known ~w(model messages tools tool_choice parallel_tool_calls response_format reasoning_effort reasoning
            temperature top_p top_k stop seed presence_penalty frequency_penalty logprobs top_logprobs n max_tokens
            max_completion_tokens user safety_identifier metadata stream stream_options prompt_cache_key)

  # --- request ----------------------------------------------------------------------------------------------------

  @doc "Decodes a client body: `{ir, warnings}`."
  @spec decode_request(map()) :: {Request.t(), [String.t()]}
  def decode_request(body) do
    {system, messages, warns} = messages(l(body, "messages"))
    {tools, server_tools} = tools(l(body, "tools"))
    sampling = sampling(body)

    ir = %Request{
      model: s(body, "model"),
      system: system,
      messages: messages,
      tools: tools,
      server_tools: server_tools,
      tool_choice: tool_choice(g(body, "tool_choice")),
      parallel_tools: bool(g(body, "parallel_tool_calls")),
      response_format: response_format(g(body, "response_format")),
      reasoning: reasoning(body),
      sampling: sampling,
      n: int(g(body, "n")),
      max_output_tokens: int(g(body, "max_completion_tokens")) || int(g(body, "max_tokens")),
      cache: %{auto: nil, key: s(body, "prompt_cache_key")},
      metadata: m(body, "metadata"),
      user: s(body, "user") || s(body, "safety_identifier"),
      stream: g(body, "stream") == true,
      require_parameters: g(m(body, "provider"), "require_parameters") == true,
      passthrough_extra: %{oa_chat: Map.drop(body, @known)}
    }

    {ir, warns}
  end

  defp messages(list) do
    # accumulators are reversed (untrusted lengths: no `++` per item)
    {sys, msgs, warns, _names} = Enum.reduce(list, {[], [], [], %{}}, &message_in/2)
    {sys |> Enum.reverse() |> Enum.concat(), Enum.reverse(msgs), Enum.uniq(warns)}
  end

  defp message_in(%{} = msg, acc), do: message_in(g(msg, "role"), msg, acc)
  defp message_in(_msg, _acc), do: fail!(:invalid_input, "messages[] must be objects")

  defp message_in(r, msg, {sys, msgs, warns, names}) when r in ["system", "developer"] do
    blocks = parts(g(msg, "content"))

    if msgs == [],
      do: {[blocks | sys], msgs, warns, names},
      else: {sys, [%{role: :system, content: blocks} | msgs], warns, names}
  end

  defp message_in("user", msg, {sys, msgs, warns, names}),
    do: {sys, [%{role: :user, content: parts(g(msg, "content"))} | msgs], warns, names}

  defp message_in("assistant", msg, {sys, msgs, warns, names}) do
    {calls, w, names} = tool_calls(l(msg, "tool_calls"), names)
    content = reasoning_blocks(msg) ++ parts(g(msg, "content")) ++ refusal(msg) ++ calls
    {sys, [%{role: :assistant, content: content} | msgs], warns ++ w, names}
  end

  defp message_in("tool", msg, {sys, msgs, warns, names}) do
    id = s(msg, "tool_call_id") || fail!(:invalid_input, "tool messages need tool_call_id")
    result = {:tool_result, id, names[id], parts(g(msg, "content")), false}
    {sys, [%{role: :tool, content: [result]} | msgs], warns, names}
  end

  defp message_in(other, _msg, _acc),
    do: fail!(:unsupported_feature, "message role #{inspect(other)} cannot be translated")

  defp refusal(msg) do
    case s(msg, "refusal") do
      nil -> []
      t -> [{:text, t, nil}]
    end
  end

  defp tool_calls(calls, names) do
    {acc, warns, names} = Enum.reduce(calls, {[], [], names}, &tool_call/2)
    {Enum.reverse(acc), warns, names}
  end

  defp tool_call(call, {acc, warns, names}) do
    f = m(call, "function")
    id = s(call, "id") || IR.id("call")
    name = s(f, "name") || fail!(:invalid_input, "tool_calls[].function.name is required")
    {input, ok} = IR.args(g(f, "arguments"))
    warns = if ok == :invalid, do: ["invalid_tool_arguments" | warns], else: warns
    {[{:tool_use, id, name, input} | acc], warns, Map.put(names, id, name)}
  end

  defp reasoning_blocks(msg) do
    case l(msg, "reasoning_details") do
      [] ->
        case s(msg, "reasoning") || s(msg, "reasoning_content") do
          nil -> []
          t -> [{:reasoning, :none, %{text: t, signature: nil, data: nil, id: nil}}]
        end

      details ->
        Enum.flat_map(details, &detail/1)
    end
  end

  defp detail(%{} = d) do
    fam = IR.format_family(g(d, "format"))
    id = s(d, "id")

    case g(d, "type") do
      "reasoning.text" ->
        [
          {:reasoning, fam,
           %{text: s(d, "text"), signature: s(d, "signature"), data: nil, id: id}}
        ]

      "reasoning.encrypted" ->
        [{:reasoning, fam, %{text: nil, signature: nil, data: s(d, "data"), id: id}}]

      "reasoning.summary" ->
        [{:reasoning, fam, %{text: s(d, "summary"), signature: nil, data: nil, id: id}}]

      _ ->
        []
    end
  end

  defp detail(_), do: []

  @doc false
  def parts(nil), do: []
  def parts(t) when is_binary(t), do: [{:text, t, nil}]
  def parts(list) when is_list(list), do: Enum.map(list, &part/1)
  def parts(_), do: fail!(:invalid_input, "message content must be a string or an array of parts")

  defp part(%{"type" => "text"} = p),
    do: {:text, s(p, "text") || "", IR.cache(g(p, "cache_control"))}

  defp part(%{"type" => "image_url"} = p) do
    img = g(p, "image_url")
    url = if is_binary(img), do: img, else: s(img, "url")
    url || fail!(:invalid_input, "image_url.url is required")
    src = IR.data_url(url) || %{url: url}
    {:image, Map.put(src, :detail, s(img, "detail")), IR.cache(g(p, "cache_control"))}
  end

  defp part(%{"type" => "input_audio"} = p) do
    a = m(p, "input_audio")
    {:audio, %{data: s(a, "data") || "", format: s(a, "format") || "wav"}}
  end

  defp part(%{"type" => "file"} = p) do
    f = m(p, "file")

    src =
      cond do
        id = s(f, "file_id") -> %{file_id: id}
        data = s(f, "file_data") -> file_data(data)
        true -> fail!(:invalid_input, "file parts need file_data or file_id")
      end

    {:document, Map.put(src, :filename, s(f, "filename")), IR.cache(g(p, "cache_control"))}
  end

  # OpenRouter's video part (04 §25.5): a URL or a base64 data URL
  defp part(%{"type" => "video_url"} = p) do
    v = g(p, "video_url")
    url = if is_binary(v), do: v, else: s(v, "url")
    url || fail!(:invalid_input, "video_url.url is required")
    {:video, IR.data_url(url) || %{url: url}}
  end

  defp part(%{"type" => "refusal"} = p), do: {:text, s(p, "refusal") || "", nil}

  defp part(p),
    do: fail!(:unsupported_feature, "content part #{inspect(g(p, "type"))} cannot be translated")

  # `file_data` is a data URL, raw base64 (a PDF) or, on OpenRouter, a document URL
  defp file_data("http://" <> _ = url), do: %{url: url}
  defp file_data("https://" <> _ = url), do: %{url: url}
  defp file_data(data), do: IR.data_url(data) || %{data: data, mime: "application/pdf"}

  defp tools(list) do
    {fns, other} = Enum.split_with(list, &(is_map(&1) and g(&1, "type") in ["function", nil]))

    tools =
      Enum.map(fns, fn t ->
        f = m(t, "function")

        %{
          name: s(f, "name") || fail!(:invalid_input, "tools[].function.name is required"),
          description: s(f, "description"),
          parameters: g(f, "parameters"),
          strict: bool(g(f, "strict")),
          cache: IR.cache(g(t, "cache_control"))
        }
      end)

    {tools, Enum.map(other, &{:oa_chat, &1})}
  end

  defp tool_choice("auto"), do: :auto
  defp tool_choice("none"), do: :none
  defp tool_choice("required"), do: :required

  defp tool_choice(%{"type" => "function"} = c),
    do: {:tool, s(m(c, "function"), "name") || fail!(:invalid_input, "tool_choice.function.name")}

  defp tool_choice(nil), do: nil
  defp tool_choice(other), do: fail!(:invalid_input, "tool_choice #{inspect(other)} is not valid")

  defp response_format(%{"type" => "json_schema"} = f) do
    js = m(f, "json_schema")
    {:json_schema, s(js, "name"), g(js, "schema") || %{}, bool(g(js, "strict"))}
  end

  defp response_format(%{"type" => "json_object"}), do: :json_object
  defp response_format(_), do: nil

  defp reasoning(body) do
    r = m(body, "reasoning")
    effort = effort(s(body, "reasoning_effort") || s(r, "effort"))
    effort = if g(r, "enabled") == false, do: :none, else: effort

    %{
      effort: effort,
      max_tokens: int(g(r, "max_tokens")),
      summary: nil,
      exclude: bool(g(r, "exclude"))
    }
  end

  defp effort(nil), do: nil

  defp effort(s) do
    case ParamMatrix.effort(s) do
      {:ok, e} -> e
      :error -> fail!(:invalid_input, "reasoning effort #{inspect(s)} is not valid")
    end
  end

  defp sampling(body) do
    stop =
      case g(body, "stop") do
        s when is_binary(s) -> [s]
        l when is_list(l) -> l
        _ -> nil
      end

    compact(%{
      temperature: num(g(body, "temperature")),
      top_p: num(g(body, "top_p")),
      top_k: int(g(body, "top_k")),
      stop: stop,
      seed: int(g(body, "seed")),
      presence_penalty: num(g(body, "presence_penalty")),
      frequency_penalty: num(g(body, "frequency_penalty")),
      logprobs: bool(g(body, "logprobs")),
      top_logprobs: int(g(body, "top_logprobs"))
    })
  end

  defp num(n) when is_number(n), do: n
  defp num(_), do: nil
  defp int(n) when is_integer(n), do: n
  defp int(_), do: nil
  defp bool(b) when is_boolean(b), do: b
  defp bool(_), do: nil

  @doc """
  Encodes the IR for an `oa_chat` upstream. `ctx`: `api_type` (`:openrouter` gets `reasoning{}` and
  `reasoning_details`, other OpenAI-compatible servers `reasoning_effort` and `max_completion_tokens`).
  """
  @spec encode_request(Request.t(), map()) :: map()
  def encode_request(%Request{} = ir, ctx) do
    openrouter = ctx.api_type == :openrouter

    sys =
      if ir.system == [], do: [], else: [%{"role" => "system", "content" => content(ir.system)}]

    extra = Map.get(ir.passthrough_extra, :oa_chat, %{})

    body =
      compact(%{
        "model" => ir.model,
        "messages" => sys ++ Enum.flat_map(ir.messages, &message(&1, openrouter)),
        "tools" => encode_tools(ir),
        "tool_choice" => encode_choice(ir.tool_choice),
        "parallel_tool_calls" => ir.parallel_tools,
        "response_format" => encode_format(ir.response_format),
        "n" => ir.n,
        "user" => ir.user,
        "metadata" => if(ir.metadata == %{}, do: nil, else: ir.metadata),
        "prompt_cache_key" => ir.cache.key,
        "stream" => if(ir.stream, do: true)
      })
      |> Map.merge(encode_sampling(ir.sampling))
      |> Map.merge(encode_reasoning(ir.reasoning, openrouter))
      |> put_max(ir.max_output_tokens, openrouter or ctx[:max_tokens_key] == "max_tokens")

    body =
      if ir.require_parameters and openrouter,
        do:
          Map.update(
            body,
            "provider",
            %{"require_parameters" => true},
            &Map.put(&1, "require_parameters", true)
          ),
        else: body

    Map.merge(extra, body, fn
      "provider", a, b when is_map(a) and is_map(b) -> Map.merge(a, b)
      _, _, b -> b
    end)
  end

  defp put_max(body, nil, _), do: body
  defp put_max(body, n, true), do: Map.put(body, "max_tokens", n)
  defp put_max(body, n, false), do: Map.put(body, "max_completion_tokens", n)

  defp message(%{role: :system, content: c}, _or),
    do: [%{"role" => "system", "content" => content(c)}]

  defp message(%{role: :user, content: c}, _or),
    do: [%{"role" => "user", "content" => content(c)}]

  defp message(%{role: :tool, content: c}, _or) do
    for {:tool_result, id, _name, blocks, _err} <- c,
        do: %{"role" => "tool", "tool_call_id" => id, "content" => content(blocks)}
  end

  defp message(%{role: :assistant, content: c}, openrouter) do
    texts = for {:text, _, _} = b <- c, do: b
    calls = for {:tool_use, id, name, input} <- c, do: call(id, name, input)

    details =
      if openrouter,
        do: for({:reasoning, fam, r} <- c, fam != :none, d = encode_detail(fam, r), do: d),
        else: []

    [
      compact(%{
        "role" => "assistant",
        "content" => if(texts == [], do: :null, else: content(texts)),
        "tool_calls" => if(calls == [], do: nil, else: calls),
        "reasoning_details" => if(details == [], do: nil, else: details)
      })
    ]
  end

  defp call(id, name, input),
    do: %{
      "id" => id,
      "type" => "function",
      "function" => %{"name" => name, "arguments" => IR.args_json(input)}
    }

  defp encode_detail(fam, %{text: t, signature: sig, data: data, id: id}) do
    base = compact(%{"format" => IR.family_format(fam), "id" => id, "index" => 0})

    cond do
      is_binary(data) ->
        Map.merge(base, %{"type" => "reasoning.encrypted", "data" => data})

      is_binary(t) ->
        Map.merge(base, compact(%{"type" => "reasoning.text", "text" => t, "signature" => sig}))

      is_binary(sig) ->
        Map.merge(base, %{"type" => "reasoning.text", "text" => "", "signature" => sig})

      true ->
        nil
    end
  end

  @doc false
  # one uncached text block is a plain string (what most clients send)
  def content([{:text, t, nil}]), do: t
  def content(blocks), do: Enum.flat_map(blocks, &encode_part/1)

  defp encode_part({:text, t, cache}),
    do: [compact(%{"type" => "text", "text" => t, "cache_control" => IR.cache_control(cache)})]

  defp encode_part({:image, src, cache}) do
    url = if src[:url], do: src.url, else: IR.to_data_url(src)

    [
      compact(%{
        "type" => "image_url",
        "image_url" => compact(%{"url" => url, "detail" => src[:detail]}),
        "cache_control" => IR.cache_control(cache)
      })
    ]
  end

  defp encode_part({:document, src, cache}) do
    file =
      cond do
        src[:file_id] -> %{"file_id" => src.file_id}
        src[:data] -> %{"file_data" => IR.to_data_url(src)}
        # only OpenRouter gets here with a URL (Ket fetches and inlines it for other targets)
        src[:url] -> %{"file_data" => src.url}
      end

    [
      compact(%{
        "type" => "file",
        "file" => compact(Map.put(file, "filename", src[:filename])),
        "cache_control" => IR.cache_control(cache)
      })
    ]
  end

  defp encode_part({:audio, src}),
    do: [
      %{
        "type" => "input_audio",
        "input_audio" => %{"data" => src.data, "format" => src[:format] || "wav"}
      }
    ]

  defp encode_part({:video, src}),
    do: [%{"type" => "video_url", "video_url" => %{"url" => src[:url] || IR.to_data_url(src)}}]

  defp encode_part(_), do: []

  defp encode_tools(%Request{tools: [], server_tools: []}), do: nil

  defp encode_tools(ir) do
    fns =
      for t <- ir.tools do
        compact(%{
          "type" => "function",
          "function" =>
            compact(%{
              "name" => t.name,
              "description" => t.description,
              "parameters" => t.parameters,
              "strict" => t.strict
            }),
          "cache_control" => IR.cache_control(t[:cache])
        })
      end

    fns ++ for({:oa_chat, raw} <- ir.server_tools, do: raw)
  end

  defp encode_choice(nil), do: nil
  defp encode_choice({:tool, n}), do: %{"type" => "function", "function" => %{"name" => n}}
  defp encode_choice(a), do: Atom.to_string(a)

  defp encode_format(nil), do: nil
  defp encode_format(:json_object), do: %{"type" => "json_object"}

  defp encode_format({:json_schema, name, schema, strict}),
    do: %{
      "type" => "json_schema",
      "json_schema" =>
        compact(%{"name" => name || "response", "schema" => schema, "strict" => strict})
    }

  defp encode_sampling(s) do
    compact(%{
      "temperature" => s[:temperature],
      "top_p" => s[:top_p],
      "top_k" => s[:top_k],
      "stop" => s[:stop],
      "seed" => s[:seed],
      "presence_penalty" => s[:presence_penalty],
      "frequency_penalty" => s[:frequency_penalty],
      "logprobs" => s[:logprobs],
      "top_logprobs" => s[:top_logprobs]
    })
  end

  defp encode_reasoning(%{effort: nil, max_tokens: nil, exclude: nil}, _), do: %{}

  defp encode_reasoning(r, true) do
    inner =
      if r.effort == :none,
        do: %{"enabled" => false},
        else:
          compact(%{
            "effort" => r.effort && Atom.to_string(r.effort),
            "max_tokens" => r.max_tokens,
            "exclude" => r.exclude
          })

    %{"reasoning" => inner}
  end

  defp encode_reasoning(%{effort: e}, false) when is_atom(e) and e != nil,
    do: %{"reasoning_effort" => Atom.to_string(e)}

  defp encode_reasoning(_, false), do: %{}

  # --- response ---------------------------------------------------------------------------------------------------

  @doc "Decodes an upstream `oa_chat` response body."
  @spec decode_response(map()) :: Response.t()
  def decode_response(body) do
    choice = body |> l("choices") |> List.first() || %{}
    msg = m(choice, "message")
    {calls, _w, _} = tool_calls(l(msg, "tool_calls"), %{})

    %Response{
      id: s(body, "id"),
      model: s(body, "model"),
      created: g(body, "created"),
      content: reasoning_blocks(msg) ++ parts(g(msg, "content")) ++ refusal(msg) ++ calls,
      stop: stop(s(choice, "finish_reason")),
      usage: Usage.normalize(:oa_chat, if(is_map(g(body, "usage")), do: body["usage"]))
    }
  end

  @doc "Stop reason of an OpenAI `finish_reason`."
  def stop("length"), do: :length
  def stop("tool_calls"), do: :tool_calls
  def stop("function_call"), do: :tool_calls
  def stop("content_filter"), do: :content_filter
  def stop(_), do: :stop

  @doc "Encodes an IR response as an `oa_chat` body for the client."
  @spec encode_response(Response.t()) :: map()
  def encode_response(%Response{} = r) do
    compact(%{
      "id" => r.id || IR.id("chatcmpl"),
      "object" => "chat.completion",
      "created" => r.created || System.os_time(:second),
      "model" => r.model,
      "choices" => [
        %{
          "index" => 0,
          "message" => response_message(r.content),
          "finish_reason" => encode_stop(r.stop),
          "logprobs" => :null
        }
      ],
      "usage" => encode_usage(r.usage)
    })
  end

  defp response_message(content) do
    texts = for {:text, _, _} = b <- content, do: b
    calls = for {:tool_use, id, name, input} <- content, do: call(id, name, input)
    reasoning = for {:reasoning, fam, x} <- content, do: {fam, x}
    rtext = Enum.map_join(reasoning, fn {_, x} -> x.text || "" end)
    details = for {fam, x} <- reasoning, d = encode_detail(fam, x), do: d

    compact(%{
      "role" => "assistant",
      "content" => if(texts == [], do: :null, else: IR.text(texts)),
      "tool_calls" => nil_if_empty(calls),
      "reasoning" => if(rtext == "", do: nil, else: rtext),
      "reasoning_details" => nil_if_empty(details),
      "refusal" => :null
    })
  end

  defp nil_if_empty([]), do: nil
  defp nil_if_empty(list), do: list

  defp encode_stop(s), do: Atom.to_string(s)

  @doc "An IR usage map as an OpenAI usage object (OpenRouter-shaped cost and cache details, 04 §8.5)."
  @spec encode_usage(Usage.t() | nil) :: map() | nil
  def encode_usage(nil), do: nil

  def encode_usage(u) do
    written = u.cache_write_5m + u.cache_write_1h
    prompt = u.input + u.cache_read + written

    compact(%{
      "prompt_tokens" => prompt,
      "completion_tokens" => u.output,
      "total_tokens" => prompt + u.output,
      "prompt_tokens_details" => %{
        "cached_tokens" => u.cache_read,
        "cache_write_tokens" => written
      },
      "completion_tokens_details" => %{"reasoning_tokens" => u.reasoning},
      "cost" => u.upstream_cost_micros && u.upstream_cost_micros / 1_000_000
    })
  end

  # --- stream -----------------------------------------------------------------------------------------------------

  @doc "Initial decoder state for upstream `oa_chat` SSE."
  def decoder, do: %{started: false, tools: %{}}

  @doc "One upstream SSE event (`data` decoded, or `:done`) → `{[ir_event], state}`."
  def decode_event(_name, :done, st), do: {[:end], st}

  def decode_event(_name, %{} = d, st) do
    case g(d, "error") do
      %{} = e ->
        {[{:error, s(e, "message") || "upstream error"}], st}

      _ ->
        {start, st} =
          if st.started,
            do: {[], st},
            else: {[{:start, %{id: s(d, "id"), model: s(d, "model")}}], %{st | started: true}}

        choice = d |> l("choices") |> List.first() || %{}
        delta = m(choice, "delta")
        {tools, st} = delta_tools(l(delta, "tool_calls"), st)

        evs =
          start ++
            delta_reasoning(delta) ++
            text_ev(s(delta, "content")) ++
            text_ev(s(delta, "refusal")) ++
            tools ++
            stop_ev(s(choice, "finish_reason")) ++ usage_ev(g(d, "usage"))

        {evs, st}
    end
  end

  def decode_event(_name, _other, st), do: {[], st}

  defp text_ev(nil), do: []
  defp text_ev(""), do: []
  defp text_ev(t), do: [{:text, t}]

  defp stop_ev(nil), do: []
  defp stop_ev(r), do: [{:stop, stop(r)}]

  defp usage_ev(%{} = u), do: [{:usage, Usage.normalize(:oa_chat, u)}]
  defp usage_ev(_), do: []

  defp delta_reasoning(delta) do
    details = l(delta, "reasoning_details")
    fam = details |> List.first() |> g("format") |> detail_family()

    Enum.map(delta_text(delta, details), &{:reasoning, fam, &1}) ++
      Enum.flat_map(details, &detail_event/1)
  end

  defp detail_family(nil), do: :none
  defp detail_family(format), do: IR.format_family(format)

  # OpenRouter sends the text in `reasoning` and again in `reasoning_details`: take it once
  defp delta_text(delta, details) do
    case s(delta, "reasoning") || s(delta, "reasoning_content") do
      nil ->
        for %{"type" => "reasoning.text", "text" => t} <- details, is_binary(t), t != "", do: t

      "" ->
        []

      t ->
        [t]
    end
  end

  defp detail_event(%{"signature" => sig} = d) when is_binary(sig),
    do: [{:reasoning_sig, IR.format_family(g(d, "format")), sig}]

  defp detail_event(%{"data" => data} = d) when is_binary(data),
    do: [{:reasoning_data, IR.format_family(g(d, "format")), data}]

  defp detail_event(_d), do: []

  defp delta_tools(calls, st) do
    Enum.reduce(calls, {[], st}, fn c, {evs, st} ->
      i = g(c, "index") || 0
      f = m(c, "function")

      {start, st} =
        if Map.has_key?(st.tools, i),
          do: {[], st},
          else:
            {[{:tool_start, i, s(c, "id") || IR.id("call"), s(f, "name") || ""}],
             %{st | tools: Map.put(st.tools, i, true)}}

      args =
        case s(f, "arguments") do
          a when a in [nil, ""] -> []
          a -> [{:tool_args, i, a}]
        end

      {evs ++ start ++ args, st}
    end)
  end

  @doc "Initial encoder state for an `oa_chat` client stream."
  def encoder,
    do: %{
      id: nil,
      model: nil,
      created: nil,
      started: false,
      tools: %{},
      stopped: false,
      usage: nil
    }

  @doc "One IR event → `{iodata, state}` of client SSE."
  def encode_event({:start, meta}, st) do
    st = %{
      st
      | id: meta[:id] || IR.id("chatcmpl"),
        model: meta[:model],
        created: System.os_time(:second)
    }

    start(st, %{"role" => "assistant", "content" => ""})
  end

  def encode_event(ev, %{started: false} = st) do
    {head, st} = encode_event({:start, %{}}, st)
    {more, st} = encode_event(ev, st)
    {[head, more], st}
  end

  def encode_event({:text, t}, st), do: {chunk(st, %{"content" => t}, nil), st}

  def encode_event({:reasoning, fam, t}, st),
    do:
      {chunk(
         st,
         %{
           "reasoning" => t,
           "reasoning_details" => [
             %{
               "type" => "reasoning.text",
               "text" => t,
               "format" => IR.family_format(fam),
               "index" => 0
             }
           ]
         },
         nil
       ), st}

  def encode_event({:reasoning_sig, fam, sig}, st),
    do:
      {chunk(
         st,
         %{
           "reasoning_details" => [
             %{
               "type" => "reasoning.text",
               "signature" => sig,
               "format" => IR.family_format(fam),
               "index" => 0
             }
           ]
         },
         nil
       ), st}

  def encode_event({:reasoning_data, fam, data}, st),
    do:
      {chunk(
         st,
         %{
           "reasoning_details" => [
             %{
               "type" => "reasoning.encrypted",
               "data" => data,
               "format" => IR.family_format(fam),
               "index" => 0
             }
           ]
         },
         nil
       ), st}

  def encode_event({:tool_start, i, id, name}, st) do
    k = map_size(st.tools)
    st = %{st | tools: Map.put(st.tools, i, k)}

    {chunk(
       st,
       %{
         "tool_calls" => [
           %{
             "index" => k,
             "id" => id,
             "type" => "function",
             "function" => %{"name" => name, "arguments" => ""}
           }
         ]
       },
       nil
     ), st}
  end

  def encode_event({:tool_args, i, a}, st) do
    case Map.fetch(st.tools, i) do
      {:ok, k} ->
        {chunk(st, %{"tool_calls" => [%{"index" => k, "function" => %{"arguments" => a}}]}, nil),
         st}

      :error ->
        {[], st}
    end
  end

  def encode_event({:stop, reason}, st),
    do: {chunk(st, %{}, encode_stop(reason)), %{st | stopped: true}}

  def encode_event({:usage, u}, st), do: {[], %{st | usage: u}}

  def encode_event(:end, st) do
    stop = if st.stopped, do: [], else: chunk(st, %{}, "stop")

    usage =
      if st.usage,
        do: frame(Map.merge(base(st), %{"choices" => [], "usage" => encode_usage(st.usage)})),
        else: []

    {[stop, usage, "data: [DONE]\n\n"], %{st | stopped: true}}
  end

  def encode_event(_ev, st), do: {[], st}

  defp start(st, delta), do: {chunk(%{st | started: true}, delta, nil), %{st | started: true}}

  defp base(st),
    do: %{
      "id" => st.id,
      "object" => "chat.completion.chunk",
      "created" => st.created,
      "model" => st.model
    }

  defp chunk(st, delta, finish),
    do:
      frame(
        Map.put(base(st), "choices", [
          %{"index" => 0, "delta" => delta, "finish_reason" => finish || :null}
        ])
      )

  defp frame(map), do: ["data: ", :json.encode(compact(map)), "\n\n"]
end
