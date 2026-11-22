defmodule Ket.AI.Translate.OAResp do
  @moduledoc """
  OpenAI Responses (`oa_resp`, the stateless subset of 04 §2.1) ↔ IR: `instructions` and `input` items (messages,
  `function_call`, `function_call_output`, `reasoning` with `encrypted_content`), function tools, `text.format`,
  `reasoning{effort,summary}`. Upstream bodies always carry `store: false` and, when reasoning is on,
  `include: ["reasoning.encrypted_content"]` so reasoning can be replayed. Streams synthesize the full event
  sequence (`response.created` … `response.completed`, with `sequence_number`); the final event carries the whole
  output, so the encoder keeps the response text until the end.
  """
  import Ket.AI.IR, only: [g: 2, s: 2, l: 2, m: 2, compact: 1, fail!: 2]

  alias Ket.AI.IR
  alias Ket.AI.IR.{Request, Response}
  alias Ket.AI.{ParamMatrix, Usage}

  @known ~w(model input instructions tools tool_choice parallel_tool_calls text reasoning max_output_tokens
            temperature top_p top_logprobs user safety_identifier metadata prompt_cache_key stream store)

  # --- request ----------------------------------------------------------------------------------------------------

  @doc "Decodes a client body: `{ir, warnings}`."
  @spec decode_request(map()) :: {Request.t(), [String.t()]}
  def decode_request(body) do
    instructions = s(body, "instructions")
    system = if instructions, do: [{:text, instructions, nil}], else: []

    {system, messages, warns} =
      case g(body, "input") do
        t when is_binary(t) -> {system, [%{role: :user, content: [{:text, t, nil}]}], []}
        list when is_list(list) -> items(list, system)
        nil -> {system, [], []}
        _ -> fail!(:invalid_input, "input must be a string or an array of items")
      end

    {tools, server_tools} = tools(l(body, "tools"))
    r = m(body, "reasoning")

    ir = %Request{
      model: s(body, "model"),
      system: system,
      messages: messages,
      tools: tools,
      server_tools: server_tools,
      tool_choice: tool_choice(g(body, "tool_choice")),
      parallel_tools: bool(g(body, "parallel_tool_calls")),
      response_format: format(m(m(body, "text"), "format")),
      reasoning: %{
        effort: effort(s(r, "effort")),
        max_tokens: nil,
        summary: if(s(r, "summary"), do: :auto),
        exclude: nil
      },
      sampling:
        compact(%{
          temperature: num(g(body, "temperature")),
          top_p: num(g(body, "top_p")),
          top_logprobs: int(g(body, "top_logprobs"))
        }),
      max_output_tokens: int(g(body, "max_output_tokens")),
      cache: %{auto: nil, key: s(body, "prompt_cache_key")},
      metadata: m(body, "metadata"),
      user: s(body, "safety_identifier") || s(body, "user"),
      stream: g(body, "stream") == true,
      passthrough_extra: %{oa_resp: Map.drop(body, @known)}
    }

    {ir, warns}
  end

  defp items(list, system) do
    # accumulators are reversed, assistant/tool contents too (untrusted lengths: no `++` per item)
    {sys, msgs, warns, _} = Enum.reduce(list, {[system], [], [], %{}}, &item/2)
    msgs = msgs |> Enum.reverse() |> Enum.map(&unreverse/1)
    {sys |> Enum.reverse() |> Enum.concat(), msgs, Enum.uniq(warns)}
  end

  defp unreverse(%{role: r, content: c} = msg) when r in [:assistant, :tool],
    do: %{msg | content: Enum.reverse(c)}

  defp unreverse(msg), do: msg

  defp item(%{} = item, acc), do: item(g(item, "type"), g(item, "role"), item, acc)
  defp item(_item, _acc), do: fail!(:invalid_input, "input[] must be objects")

  defp item(t, role, item, {sys, msgs, warns, names})
       when t in ["message", nil] and role in ["system", "developer"] do
    blocks = parts(g(item, "content"))

    if msgs == [],
      do: {[blocks | sys], msgs, warns, names},
      else: {sys, [%{role: :system, content: blocks} | msgs], warns, names}
  end

  defp item(t, "user", item, {sys, msgs, warns, names}) when t in ["message", nil],
    do: {sys, [%{role: :user, content: parts(g(item, "content"))} | msgs], warns, names}

  defp item(t, "assistant", item, {sys, msgs, warns, names}) when t in ["message", nil],
    do: {sys, assistant(msgs, parts(g(item, "content"))), warns, names}

  defp item("function_call", _role, item, {sys, msgs, warns, names}) do
    id = s(item, "call_id") || fail!(:invalid_input, "function_call items need call_id")
    name = s(item, "name") || fail!(:invalid_input, "function_call items need name")
    {input, ok} = IR.args(g(item, "arguments"))
    warns = if ok == :invalid, do: ["invalid_tool_arguments" | warns], else: warns
    {sys, assistant(msgs, [{:tool_use, id, name, input}]), warns, Map.put(names, id, name)}
  end

  defp item("function_call_output", _role, item, {sys, msgs, warns, names}) do
    id = s(item, "call_id") || fail!(:invalid_input, "function_call_output items need call_id")
    out = output(g(item, "output"))
    {sys, tool(msgs, {:tool_result, id, names[id], out, false}), warns, names}
  end

  defp item("reasoning", _role, item, {sys, msgs, warns, names}),
    do: {sys, assistant(msgs, [reasoning_item(item)]), warns, names}

  defp item(t, _role, _item, _acc),
    do: fail!(:unsupported_feature, "input item #{inspect(t)} cannot be translated")

  # consecutive assistant items (message, function_call, reasoning) are one assistant turn
  defp assistant([%{role: :assistant, content: c} | rest], blocks),
    do: [%{role: :assistant, content: Enum.reverse(blocks, c)} | rest]

  defp assistant(msgs, blocks), do: [%{role: :assistant, content: Enum.reverse(blocks)} | msgs]

  defp tool([%{role: :tool, content: c} | rest], r),
    do: [%{role: :tool, content: [r | c]} | rest]

  defp tool(msgs, r), do: [%{role: :tool, content: [r]} | msgs]

  defp output(t) when is_binary(t), do: [{:text, t, nil}]
  defp output(list) when is_list(list), do: parts(list)
  defp output(_), do: []

  defp reasoning_item(item) do
    text = item |> l("summary") |> Enum.map_join("\n", &(s(&1, "text") || ""))
    enc = s(item, "encrypted_content")

    {:reasoning, if(enc, do: :openai, else: :none),
     %{text: if(text == "", do: nil, else: text), signature: nil, data: enc, id: s(item, "id")}}
  end

  @doc false
  def parts(nil), do: []
  def parts(t) when is_binary(t), do: [{:text, t, nil}]
  def parts(list) when is_list(list), do: Enum.map(list, &part/1)
  def parts(_), do: fail!(:invalid_input, "content must be a string or an array of parts")

  defp part(%{"type" => t} = p) when t in ["input_text", "output_text", "text"],
    do: {:text, s(p, "text") || "", nil}

  defp part(%{"type" => "refusal"} = p), do: {:text, s(p, "refusal") || "", nil}

  defp part(%{"type" => "input_image"} = p) do
    src =
      cond do
        id = s(p, "file_id") -> %{file_id: id}
        url = s(p, "image_url") -> IR.data_url(url) || %{url: url}
        true -> fail!(:invalid_input, "input_image needs image_url or file_id")
      end

    {:image, Map.put(src, :detail, s(p, "detail")), nil}
  end

  defp part(%{"type" => "input_file"} = p) do
    src =
      cond do
        id = s(p, "file_id") -> %{file_id: id}
        data = s(p, "file_data") -> IR.data_url(data) || %{data: data, mime: "application/pdf"}
        url = s(p, "file_url") -> %{url: url}
        true -> fail!(:invalid_input, "input_file needs file_data, file_url or file_id")
      end

    {:document, Map.put(src, :filename, s(p, "filename")), nil}
  end

  defp part(%{"type" => "input_audio"} = p) do
    a = m(p, "input_audio")
    {:audio, %{data: s(a, "data") || "", format: s(a, "format") || "wav"}}
  end

  defp part(p),
    do: fail!(:unsupported_feature, "content part #{inspect(g(p, "type"))} cannot be translated")

  defp tools(list) do
    {fns, other} = Enum.split_with(list, &(is_map(&1) and g(&1, "type") == "function"))

    tools =
      for t <- fns,
          do: %{
            name: s(t, "name") || fail!(:invalid_input, "tools[].name is required"),
            description: s(t, "description"),
            parameters: g(t, "parameters"),
            strict: bool(g(t, "strict")),
            cache: nil
          }

    {tools, Enum.map(other, &{:oa_resp, &1})}
  end

  defp tool_choice("auto"), do: :auto
  defp tool_choice("none"), do: :none
  defp tool_choice("required"), do: :required

  defp tool_choice(%{"type" => "function"} = c),
    do: {:tool, s(c, "name") || fail!(:invalid_input, "tool_choice.name")}

  defp tool_choice(nil), do: nil

  defp tool_choice(other),
    do: fail!(:unsupported_feature, "tool_choice #{inspect(other)} cannot be translated")

  defp format(%{"type" => "json_schema"} = f),
    do: {:json_schema, s(f, "name"), g(f, "schema") || %{}, bool(g(f, "strict"))}

  defp format(%{"type" => "json_object"}), do: :json_object
  defp format(_), do: nil

  defp effort(nil), do: nil

  defp effort(e) do
    case ParamMatrix.effort(e) do
      {:ok, a} -> a
      :error -> fail!(:invalid_input, "reasoning.effort #{inspect(e)} is not valid")
    end
  end

  defp num(n) when is_number(n), do: n
  defp num(_), do: nil
  defp int(n) when is_integer(n), do: n
  defp int(_), do: nil
  defp bool(b) when is_boolean(b), do: b
  defp bool(_), do: nil

  @doc "Encodes the IR for an `oa_resp` upstream (stateless: `store: false`)."
  @spec encode_request(Request.t(), map()) :: map()
  def encode_request(%Request{} = ir, _ctx) do
    extra = Map.get(ir.passthrough_extra, :oa_resp, %{})
    reasoning_on = ir.reasoning.effort not in [nil, :none]

    instructions =
      case IR.text(ir.system) do
        "" -> nil
        t -> t
      end

    body =
      compact(%{
        "model" => ir.model,
        "instructions" => instructions,
        "input" => Enum.flat_map(ir.messages, &item/1),
        "tools" => encode_tools(ir),
        "tool_choice" => encode_choice(ir.tool_choice),
        "parallel_tool_calls" => ir.parallel_tools,
        "text" => encode_format(ir.response_format),
        "reasoning" => encode_reasoning(ir.reasoning),
        "include" => if(reasoning_on, do: ["reasoning.encrypted_content"]),
        "max_output_tokens" => ir.max_output_tokens,
        "temperature" => ir.sampling[:temperature],
        "top_p" => ir.sampling[:top_p],
        "top_logprobs" => ir.sampling[:top_logprobs],
        "safety_identifier" => ir.user,
        "metadata" => if(ir.metadata == %{}, do: nil, else: ir.metadata),
        "prompt_cache_key" => ir.cache.key,
        "stream" => if(ir.stream, do: true),
        "store" => false
      })

    Map.merge(extra, body)
  end

  defp item(%{role: role, content: c}) when role in [:system, :user] do
    [%{"role" => Atom.to_string(role), "content" => Enum.flat_map(c, &encode_part/1)}]
  end

  defp item(%{role: :tool, content: c}) do
    for {:tool_result, id, _n, blocks, _e} <- c,
        do: %{"type" => "function_call_output", "call_id" => id, "output" => IR.text(blocks)}
  end

  defp item(%{role: :assistant, content: c}) do
    {items, texts} =
      Enum.reduce(c, {[], []}, fn
        {:text, t, _}, {items, texts} ->
          {items, [t | texts]}

        {:tool_use, id, name, input}, {items, texts} ->
          call = %{
            "type" => "function_call",
            "call_id" => id,
            "name" => name,
            "arguments" => IR.args_json(input)
          }

          {[call | message(texts) ++ items], []}

        {:reasoning, :openai, r}, {items, texts} when is_binary(r.data) ->
          rs =
            compact(%{
              "type" => "reasoning",
              "id" => r.id,
              "summary" =>
                if(r.text, do: [%{"type" => "summary_text", "text" => r.text}], else: []),
              "encrypted_content" => r.data
            })

          {[rs | message(texts) ++ items], []}

        _, acc ->
          acc
      end)

    Enum.reverse(message(texts) ++ items)
  end

  # `texts` and the item list are reversed while building (no `++` per block)
  defp message([]), do: []

  defp message(rev_texts),
    do: [
      %{
        "type" => "message",
        "role" => "assistant",
        "content" =>
          rev_texts |> Enum.reverse() |> Enum.map(&%{"type" => "output_text", "text" => &1})
      }
    ]

  defp encode_part({:text, t, _}), do: [%{"type" => "input_text", "text" => t}]

  defp encode_part({:image, src, _}) do
    base =
      if src[:file_id],
        do: %{"file_id" => src.file_id},
        else: %{"image_url" => src[:url] || IR.to_data_url(src)}

    [compact(Map.merge(%{"type" => "input_image", "detail" => src[:detail] || "auto"}, base))]
  end

  defp encode_part({:document, src, _}) do
    base =
      cond do
        src[:file_id] -> %{"file_id" => src.file_id}
        src[:url] -> %{"file_url" => src.url}
        true -> %{"file_data" => IR.to_data_url(src)}
      end

    [
      compact(
        Map.merge(
          %{"type" => "input_file", "filename" => src[:filename] || (src[:data] && "file.pdf")},
          base
        )
      )
    ]
  end

  defp encode_part(_), do: []

  defp encode_tools(%Request{tools: [], server_tools: []}), do: nil

  defp encode_tools(ir) do
    fns =
      for t <- ir.tools,
          do:
            compact(%{
              "type" => "function",
              "name" => t.name,
              "description" => t.description,
              "parameters" => t.parameters || %{"type" => "object", "properties" => %{}},
              "strict" => t.strict == true
            })

    fns ++ for({:oa_resp, raw} <- ir.server_tools, do: raw)
  end

  defp encode_choice(nil), do: nil
  defp encode_choice({:tool, n}), do: %{"type" => "function", "name" => n}
  defp encode_choice(a), do: Atom.to_string(a)

  defp encode_format(nil), do: nil
  defp encode_format(:json_object), do: %{"format" => %{"type" => "json_object"}}

  defp encode_format({:json_schema, name, schema, strict}),
    do: %{
      "format" =>
        compact(%{
          "type" => "json_schema",
          "name" => name || "response",
          "schema" => schema,
          "strict" => strict
        })
    }

  defp encode_reasoning(%{effort: nil, summary: nil}), do: nil

  defp encode_reasoning(r),
    do:
      compact(%{
        "effort" => r.effort && Atom.to_string(r.effort),
        "summary" => r.summary && "auto"
      })

  # --- response ---------------------------------------------------------------------------------------------------

  @doc "Decodes an upstream `oa_resp` response body."
  @spec decode_response(map()) :: Response.t()
  def decode_response(body) do
    content =
      Enum.flat_map(l(body, "output"), fn it ->
        case g(it, "type") do
          "message" ->
            l(it, "content") |> Enum.filter(&is_map/1) |> Enum.map(&out_part/1)

          "function_call" ->
            [{:tool_use, s(it, "call_id"), s(it, "name"), elem(IR.args(g(it, "arguments")), 0)}]

          "reasoning" ->
            [reasoning_item(it)]

          _ ->
            []
        end
      end)

    %Response{
      id: s(body, "id"),
      model: s(body, "model"),
      created: g(body, "created_at"),
      content: content,
      stop: stop(s(body, "status"), s(m(body, "incomplete_details"), "reason"), content),
      usage: Usage.normalize(:oa_resp, if(is_map(g(body, "usage")), do: body["usage"]))
    }
  end

  defp out_part(%{"type" => "refusal"} = p), do: {:text, s(p, "refusal") || "", nil}
  defp out_part(p), do: {:text, s(p, "text") || "", nil}

  defp stop("incomplete", "max_output_tokens", _), do: :length
  defp stop("incomplete", "content_filter", _), do: :content_filter
  defp stop("failed", _, _), do: :stop

  defp stop(_, _, content),
    do: if(Enum.any?(content, &match?({:tool_use, _, _, _}, &1)), do: :tool_calls, else: :stop)

  @doc "Encodes an IR response as an `oa_resp` body for the client."
  @spec encode_response(Response.t()) :: map()
  def encode_response(%Response{} = r) do
    {output, texts} =
      Enum.reduce(r.content, {[], []}, fn
        {:text, t, _}, {out, texts} ->
          {out, texts ++ [t]}

        {:tool_use, id, name, input}, {out, texts} ->
          {out ++
             out_message(texts) ++ [function_item(id, name, IR.args_json(input), "completed")],
           []}

        {:reasoning, fam, x}, {out, texts}
        when is_binary(x.text) or (fam == :openai and is_binary(x.data)) ->
          {out ++ out_message(texts) ++ [reasoning_out(fam, x, nil)], []}

        _, acc ->
          acc
      end)

    output = output ++ out_message(texts)
    {status, details} = status(r.stop)

    compact(%{
      "id" => r.id || IR.id("resp"),
      "object" => "response",
      "created_at" => r.created || System.os_time(:second),
      "status" => status,
      "incomplete_details" => details,
      "model" => r.model,
      "output" => output,
      "usage" => encode_usage(r.usage),
      "error" => :null
    })
  end

  defp out_message([]), do: []

  defp out_message(texts),
    do: [message_item(IR.id("msg"), Enum.join(texts), "completed")]

  defp message_item(id, text, status),
    do: %{
      "type" => "message",
      "id" => id,
      "status" => status,
      "role" => "assistant",
      "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
    }

  defp function_item(call_id, name, args, status),
    do: %{
      "type" => "function_call",
      "id" => "fc_" <> call_id,
      "call_id" => call_id,
      "name" => name,
      "arguments" => args,
      "status" => status
    }

  defp reasoning_out(fam, x, id) do
    compact(%{
      "type" => "reasoning",
      "id" => x[:id] || id || IR.id("rs"),
      "summary" => if(x[:text], do: [%{"type" => "summary_text", "text" => x.text}], else: []),
      "encrypted_content" => if(fam == :openai, do: x[:data])
    })
  end

  defp status(:length), do: {"incomplete", %{"reason" => "max_output_tokens"}}
  defp status(:content_filter), do: {"incomplete", %{"reason" => "content_filter"}}
  defp status(_), do: {"completed", nil}

  @doc "An IR usage map as a Responses usage object."
  def encode_usage(nil), do: nil

  def encode_usage(u) do
    input = u.input + u.cache_read + u.cache_write_5m + u.cache_write_1h

    compact(%{
      "input_tokens" => input,
      "input_tokens_details" => %{"cached_tokens" => u.cache_read},
      "output_tokens" => u.output,
      "output_tokens_details" => %{"reasoning_tokens" => u.reasoning},
      "total_tokens" => input + u.output,
      "cost" => u.upstream_cost_micros && u.upstream_cost_micros / 1_000_000
    })
  end

  # --- stream -----------------------------------------------------------------------------------------------------

  @doc "Initial decoder state for upstream `oa_resp` SSE."
  def decoder, do: %{tools: false}

  @doc "One upstream SSE event → `{[ir_event], state}`."
  def decode_event(name, %{} = d, st), do: decode_type(s(d, "type") || name, d, st)
  def decode_event(_name, _other, st), do: {[], st}

  defp decode_type("response.created", d, st) do
    r = m(d, "response")
    {[{:start, %{id: s(r, "id"), model: s(r, "model")}}], st}
  end

  defp decode_type(t, d, st) when t in ["response.output_text.delta", "response.refusal.delta"],
    do: {text(s(d, "delta")), st}

  defp decode_type(t, d, st)
       when t in ["response.reasoning_summary_text.delta", "response.reasoning_text.delta"],
       do: {Enum.map(text(s(d, "delta")), fn {:text, x} -> {:reasoning, :openai, x} end), st}

  defp decode_type("response.output_item.added", d, st) do
    case m(d, "item") do
      %{"type" => "function_call"} = it ->
        ev =
          {:tool_start, g(d, "output_index") || 0, s(it, "call_id") || IR.id("call"),
           s(it, "name") || ""}

        {[ev], %{st | tools: true}}

      _ ->
        {[], st}
    end
  end

  defp decode_type("response.function_call_arguments.delta", d, st) do
    case s(d, "delta") do
      a when is_binary(a) and a != "" -> {[{:tool_args, g(d, "output_index") || 0, a}], st}
      _ -> {[], st}
    end
  end

  defp decode_type("response.output_item.done", d, st) do
    case m(d, "item") do
      %{"type" => "reasoning", "encrypted_content" => enc} when is_binary(enc) ->
        {[{:reasoning_data, :openai, enc}], st}

      _ ->
        {[], st}
    end
  end

  defp decode_type(t, d, st) when t in ["response.completed", "response.incomplete"] do
    r = m(d, "response")

    usage =
      if is_map(g(r, "usage")), do: [{:usage, Usage.normalize(:oa_resp, r["usage"])}], else: []

    seen = if st.tools, do: [{:tool_use, nil, nil, nil}], else: []
    stop = stop(s(r, "status"), s(m(r, "incomplete_details"), "reason"), seen)
    {usage ++ [{:stop, stop}, :end], st}
  end

  defp decode_type("response.failed", d, st),
    do: {[{:error, s(m(m(d, "response"), "error"), "message") || "the response failed"}], st}

  defp decode_type("error", d, st), do: {[{:error, s(d, "message") || "upstream error"}], st}
  defp decode_type(_type, _d, st), do: {[], st}

  defp text(nil), do: []
  defp text(""), do: []
  defp text(t), do: [{:text, t}]

  @doc "Initial encoder state for an `oa_resp` client stream."
  def encoder,
    do: %{
      seq: 0,
      id: nil,
      model: nil,
      created: nil,
      started: false,
      cur: nil,
      done: [],
      open_tools: %{},
      tool_order: [],
      stop: :stop,
      usage: nil
    }

  @doc "One IR event → `{iodata, state}` of client SSE."
  def encode_event({:start, meta}, st) do
    st = %{
      st
      | id: meta[:id] || IR.id("resp"),
        model: meta[:model],
        created: System.os_time(:second),
        started: true
    }

    {a, st} = emit(st, "response.created", %{"response" => response(st, "in_progress", [])})
    {b, st} = emit(st, "response.in_progress", %{"response" => response(st, "in_progress", [])})
    {[a, b], st}
  end

  def encode_event(ev, %{started: false} = st) do
    {head, st} = encode_event({:start, %{}}, st)
    {more, st} = encode_event(ev, st)
    {[head, more], st}
  end

  def encode_event({:text, t}, st) do
    {open, st} = ensure(st, :message)
    {item_id, idx} = {st.cur.id, st.cur.index}
    st = put_in(st.cur.text, [st.cur.text | t])

    {d, st} =
      emit(st, "response.output_text.delta", %{
        "item_id" => item_id,
        "output_index" => idx,
        "content_index" => 0,
        "delta" => t
      })

    {[open, d], st}
  end

  def encode_event({:reasoning, _fam, t}, st) do
    {open, st} = ensure(st, :reasoning)
    st = put_in(st.cur.text, [st.cur.text | t])

    {d, st} =
      emit(st, "response.reasoning_summary_text.delta", %{
        "item_id" => st.cur.id,
        "output_index" => st.cur.index,
        "summary_index" => 0,
        "delta" => t
      })

    {[open, d], st}
  end

  def encode_event({:reasoning_data, :openai, data}, st) do
    {open, st} = ensure(st, :reasoning)
    {open, put_in(st.cur.data, data)}
  end

  def encode_event({:tool_start, i, id, name}, st) do
    {closed, st} = close_cur(st)
    index = next_index(st)

    item = %{
      kind: :function_call,
      id: "fc_" <> id,
      call_id: id,
      name: name,
      index: index,
      args: []
    }

    st = %{st | open_tools: Map.put(st.open_tools, i, item), tool_order: st.tool_order ++ [i]}

    {a, st} =
      emit(st, "response.output_item.added", %{
        "output_index" => index,
        "item" => function_item(id, name, "", "in_progress")
      })

    {[closed, a], st}
  end

  def encode_event({:tool_args, i, chunk}, st) do
    case Map.fetch(st.open_tools, i) do
      {:ok, item} ->
        st = %{st | open_tools: Map.put(st.open_tools, i, %{item | args: [item.args | chunk]})}

        emit(st, "response.function_call_arguments.delta", %{
          "item_id" => item.id,
          "output_index" => item.index,
          "delta" => chunk
        })

      :error ->
        {[], st}
    end
  end

  def encode_event({:stop, reason}, st), do: {[], %{st | stop: reason}}
  def encode_event({:usage, u}, st), do: {[], %{st | usage: u}}

  def encode_event(:end, st) do
    {closed, st} = close_cur(st)
    {tools, st} = close_tools(st)
    {status, details} = status(st.stop)
    output = st.done |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))

    resp =
      st
      |> response(status, output)
      |> Map.merge(compact(%{"incomplete_details" => details, "usage" => encode_usage(st.usage)}))

    type = if status == "completed", do: "response.completed", else: "response.incomplete"
    {last, st} = emit(st, type, %{"response" => resp})
    {[closed, tools, last], st}
  end

  def encode_event(_ev, st), do: {[], st}

  defp next_index(st), do: length(st.done) + map_size(st.open_tools) + if(st.cur, do: 1, else: 0)

  # the current message / reasoning item, opened when the kind changes
  defp ensure(%{cur: %{kind: kind}} = st, kind), do: {[], st}

  defp ensure(st, kind) do
    {closed, st} = close_cur(st)
    index = next_index(st)

    {id, item, part_event, part} =
      case kind do
        :message ->
          id = IR.id("msg")

          {id,
           %{
             "type" => "message",
             "id" => id,
             "status" => "in_progress",
             "role" => "assistant",
             "content" => []
           }, "response.content_part.added",
           %{"type" => "output_text", "text" => "", "annotations" => []}}

        :reasoning ->
          id = IR.id("rs")

          {id, %{"type" => "reasoning", "id" => id, "summary" => []},
           "response.reasoning_summary_part.added", %{"type" => "summary_text", "text" => ""}}
      end

    st = %{st | cur: %{kind: kind, id: id, index: index, text: [], data: nil}}
    {a, st} = emit(st, "response.output_item.added", %{"output_index" => index, "item" => item})

    idx_key = if kind == :message, do: "content_index", else: "summary_index"

    {b, st} =
      emit(st, part_event, %{
        "item_id" => id,
        "output_index" => index,
        idx_key => 0,
        "part" => part
      })

    {[closed, a, b], st}
  end

  defp close_cur(%{cur: nil} = st), do: {[], st}

  defp close_cur(%{cur: %{kind: :message} = c} = st) do
    text = IO.iodata_to_binary(c.text)
    base = %{"item_id" => c.id, "output_index" => c.index, "content_index" => 0}
    part = %{"type" => "output_text", "text" => text, "annotations" => []}
    item = message_item(c.id, text, "completed")
    {a, st} = emit(st, "response.output_text.done", Map.put(base, "text", text))
    {b, st} = emit(st, "response.content_part.done", Map.put(base, "part", part))
    {d, st} = emit(st, "response.output_item.done", %{"output_index" => c.index, "item" => item})
    {[a, b, d], %{st | cur: nil, done: st.done ++ [{c.index, item}]}}
  end

  defp close_cur(%{cur: %{kind: :reasoning} = c} = st) do
    text = IO.iodata_to_binary(c.text)

    item =
      reasoning_out(
        :openai,
        %{text: if(text == "", do: nil, else: text), data: c.data, id: c.id},
        c.id
      )

    base = %{"item_id" => c.id, "output_index" => c.index, "summary_index" => 0}

    {a, st} =
      if text == "",
        do: {[], st},
        else: emit(st, "response.reasoning_summary_text.done", Map.put(base, "text", text))

    {b, st} =
      if text == "",
        do: {[], st},
        else:
          emit(
            st,
            "response.reasoning_summary_part.done",
            Map.put(base, "part", %{"type" => "summary_text", "text" => text})
          )

    {d, st} = emit(st, "response.output_item.done", %{"output_index" => c.index, "item" => item})
    {[a, b, d], %{st | cur: nil, done: st.done ++ [{c.index, item}]}}
  end

  defp close_tools(st) do
    Enum.reduce(st.tool_order, {[], st}, fn i, {acc, st} ->
      item = st.open_tools[i]
      args = IO.iodata_to_binary(item.args)
      done = function_item(item.call_id, item.name, args, "completed")

      {a, st} =
        emit(st, "response.function_call_arguments.done", %{
          "item_id" => item.id,
          "output_index" => item.index,
          "arguments" => args
        })

      {b, st} =
        emit(st, "response.output_item.done", %{"output_index" => item.index, "item" => done})

      {[acc, a, b], %{st | done: st.done ++ [{item.index, done}]}}
    end)
    |> then(fn {io, st} -> {io, %{st | open_tools: %{}, tool_order: []}} end)
  end

  defp response(st, status, output),
    do:
      compact(%{
        "id" => st.id,
        "object" => "response",
        "created_at" => st.created,
        "status" => status,
        "model" => st.model,
        "output" => output
      })

  defp emit(st, type, fields) do
    data = fields |> Map.merge(%{"type" => type, "sequence_number" => st.seq}) |> compact()
    {["event: ", type, "\ndata: ", :json.encode(data), "\n\n"], %{st | seq: st.seq + 1}}
  end
end
