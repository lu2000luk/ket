defmodule Ket.AI.Translate.ANMsg do
  @moduledoc """
  Anthropic Messages (`an_msg`) ↔ IR (04 §5.3, §5.4). Tool results live in user turns (split into IR `:tool`
  messages on decode, merged back on encode), consecutive same-role turns are merged, `max_tokens` is required
  (defaulted from the parameter matrix: 16 000 non-streamed, 64 000 streamed, capped at the model's maximum),
  thinking is `adaptive` + `output_config.effort` on models with effort levels and `enabled` + `budget_tokens` on
  older ones. `thinking` / `redacted_thinking` blocks are replayed only when they carry an Anthropic signature; a
  thinking block with an empty signature is display-only (how Ket shows other families' reasoning to Anthropic
  clients).
  """
  import Ket.AI.IR, only: [g: 2, s: 2, l: 2, m: 2, compact: 1, fail!: 2]

  alias Ket.AI.IR
  alias Ket.AI.IR.{Request, Response}
  alias Ket.AI.{ParamMatrix, Usage}

  @known ~w(model system messages max_tokens stop_sequences temperature top_p top_k tools tool_choice thinking
            output_config metadata cache_control stream)

  @server_tool_prefixes ~w(web_search web_fetch code_execution bash text_editor computer memory tool_search)

  # --- request ----------------------------------------------------------------------------------------------------

  @doc "Decodes a client body: `{ir, warnings}`."
  @spec decode_request(map()) :: {Request.t(), [String.t()]}
  def decode_request(body) do
    system =
      case g(body, "system") do
        t when is_binary(t) -> [{:text, t, nil}]
        list when is_list(list) -> blocks(list, %{}) |> elem(0)
        _ -> []
      end

    {messages, _} =
      body
      |> l("messages")
      |> Enum.flat_map_reduce(%{}, fn msg, names ->
        unless is_map(msg), do: fail!(:invalid_input, "messages[] must be objects")
        {content, names} = blocks(content_list(g(msg, "content")), names)

        msgs =
          case g(msg, "role") do
            "user" -> split_user(content)
            "assistant" -> [%{role: :assistant, content: content}]
            "system" -> [%{role: :system, content: content}]
            other -> fail!(:invalid_input, "message role #{inspect(other)} is not valid")
          end

        {msgs, names}
      end)

    {tools, server_tools} = tools(l(body, "tools"))
    {choice, parallel} = tool_choice(g(body, "tool_choice"))
    out = m(body, "output_config")

    ir = %Request{
      model: s(body, "model"),
      system: system,
      messages: messages,
      tools: tools,
      server_tools: server_tools,
      tool_choice: choice,
      parallel_tools: parallel,
      response_format: format(m(out, "format")),
      reasoning: reasoning(m(body, "thinking"), s(out, "effort")),
      sampling:
        compact(%{
          temperature: num(g(body, "temperature")),
          top_p: num(g(body, "top_p")),
          top_k: int(g(body, "top_k")),
          stop: nil_if_empty(l(body, "stop_sequences"))
        }),
      max_output_tokens: int(g(body, "max_tokens")),
      cache: %{auto: IR.cache(g(body, "cache_control")), key: nil},
      user: s(m(body, "metadata"), "user_id"),
      stream: g(body, "stream") == true,
      passthrough_extra: %{an_msg: Map.drop(body, @known)}
    }

    {ir, []}
  end

  defp nil_if_empty([]), do: nil
  defp nil_if_empty(list), do: list

  defp content_list(t) when is_binary(t), do: [%{"type" => "text", "text" => t}]
  defp content_list(l) when is_list(l), do: l

  defp content_list(_),
    do: fail!(:invalid_input, "message content must be a string or an array of blocks")

  # tool results first (Anthropic requires them at the start of the user turn), the rest a user message
  defp split_user(content) do
    {results, rest} = Enum.split_with(content, &match?({:tool_result, _, _, _, _}, &1))

    tool = if results == [], do: [], else: [%{role: :tool, content: results}]
    user = if rest == [] and results != [], do: [], else: [%{role: :user, content: rest}]
    tool ++ user
  end

  defp blocks(list, names) do
    Enum.flat_map_reduce(list, names, fn b, names ->
      case b do
        %{"type" => "tool_use"} ->
          id = s(b, "id") || fail!(:invalid_input, "tool_use blocks need an id")
          name = s(b, "name") || fail!(:invalid_input, "tool_use blocks need a name")
          {[{:tool_use, id, name, m(b, "input")}], Map.put(names, id, name)}

        %{"type" => "tool_result"} ->
          id = s(b, "tool_use_id") || fail!(:invalid_input, "tool_result blocks need tool_use_id")
          {inner, _} = blocks(content_list(g(b, "content") || []), names)
          {[{:tool_result, id, names[id], inner, g(b, "is_error") == true}], names}

        _ ->
          {[block(b)], names}
      end
    end)
  end

  defp block(%{"type" => "text"} = b),
    do: {:text, s(b, "text") || "", IR.cache(g(b, "cache_control"))}

  defp block(%{"type" => "image"} = b),
    do: {:image, source(m(b, "source")), IR.cache(g(b, "cache_control"))}

  defp block(%{"type" => "document"} = b) do
    src = m(b, "source")

    case g(src, "type") do
      "text" ->
        {:text, s(src, "data") || "", IR.cache(g(b, "cache_control"))}

      _ ->
        {:document, Map.put(source(src), :filename, s(b, "title")),
         IR.cache(g(b, "cache_control"))}
    end
  end

  defp block(%{"type" => "thinking"} = b) do
    sig = s(b, "signature")
    fam = if sig in [nil, ""], do: :none, else: :anthropic

    {:reasoning, fam,
     %{
       text: s(b, "thinking"),
       signature: if(fam == :none, do: nil, else: sig),
       data: nil,
       id: nil
     }}
  end

  defp block(%{"type" => "redacted_thinking"} = b),
    do: {:reasoning, :anthropic, %{text: nil, signature: nil, data: s(b, "data"), id: nil}}

  defp block(b),
    do: fail!(:unsupported_feature, "content block #{inspect(g(b, "type"))} cannot be translated")

  defp source(src) do
    case g(src, "type") do
      "base64" ->
        %{data: s(src, "data") || "", mime: s(src, "media_type") || "application/octet-stream"}

      "url" ->
        %{url: s(src, "url") || fail!(:invalid_input, "url sources need a url")}

      "file" ->
        %{file_id: s(src, "file_id") || fail!(:invalid_input, "file sources need a file_id")}

      other ->
        fail!(:unsupported_feature, "source type #{inspect(other)} cannot be translated")
    end
  end

  defp tools(list) do
    {fns, other} = Enum.split_with(list, &(is_map(&1) and not server_tool?(g(&1, "type"))))

    tools =
      for t <- fns,
          do: %{
            name: s(t, "name") || fail!(:invalid_input, "tools[].name is required"),
            description: s(t, "description"),
            parameters: g(t, "input_schema"),
            strict: if(g(t, "strict") == true, do: true),
            cache: IR.cache(g(t, "cache_control"))
          }

    {tools, Enum.map(other, &{:an_msg, &1})}
  end

  defp server_tool?(nil), do: false
  defp server_tool?("custom"), do: false

  defp server_tool?(t) when is_binary(t),
    do: Enum.any?(@server_tool_prefixes, &String.starts_with?(t, &1))

  defp server_tool?(_), do: true

  defp tool_choice(%{} = c) do
    parallel = if g(c, "disable_parallel_tool_use") == true, do: false

    choice =
      case g(c, "type") do
        "auto" -> :auto
        "any" -> :required
        "none" -> :none
        "tool" -> {:tool, s(c, "name") || fail!(:invalid_input, "tool_choice.name is required")}
        other -> fail!(:invalid_input, "tool_choice.type #{inspect(other)} is not valid")
      end

    {choice, parallel}
  end

  defp tool_choice(_), do: {nil, nil}

  defp format(%{"type" => "json_schema"} = f),
    do: {:json_schema, nil, g(f, "schema") || %{}, true}

  defp format(_), do: nil

  defp reasoning(thinking, effort) do
    effort = effort(effort)

    case g(thinking, "type") do
      "enabled" ->
        %{
          effort: effort,
          max_tokens: int(g(thinking, "budget_tokens")),
          summary: nil,
          exclude: nil
        }

      "adaptive" ->
        %{effort: effort || :high, max_tokens: nil, summary: nil, exclude: nil}

      "disabled" ->
        %{effort: :none, max_tokens: nil, summary: nil, exclude: nil}

      _ ->
        %{effort: effort, max_tokens: nil, summary: nil, exclude: nil}
    end
  end

  defp effort(nil), do: nil

  defp effort(e) do
    case ParamMatrix.effort(e) do
      {:ok, a} -> a
      :error -> fail!(:invalid_input, "output_config.effort #{inspect(e)} is not valid")
    end
  end

  defp num(n) when is_number(n), do: n
  defp num(_), do: nil
  defp int(n) when is_integer(n), do: n
  defp int(_), do: nil

  @doc """
  Encodes the IR for an `an_msg` upstream. `ctx`: `flags` (`Ket.AI.ParamMatrix.flags/2` of the target model).
  """
  @spec encode_request(Request.t(), map()) :: map()
  def encode_request(%Request{} = ir, ctx) do
    flags = ctx.flags
    extra = Map.get(ir.passthrough_extra, :an_msg, %{})
    max_tokens = max_tokens(ir, flags)
    {thinking, out_effort} = encode_reasoning(ir.reasoning, flags, max_tokens)

    output_config =
      compact(%{"effort" => out_effort, "format" => encode_format(ir.response_format)})

    body =
      compact(%{
        "model" => ir.model,
        "system" => if(ir.system == [], do: nil, else: system(ir.system)),
        "messages" => messages(ir.messages),
        "max_tokens" => max_tokens,
        "stop_sequences" => ir.sampling[:stop],
        "temperature" => ir.sampling[:temperature],
        "top_p" => ir.sampling[:top_p],
        "top_k" => ir.sampling[:top_k],
        "tools" => encode_tools(ir),
        "tool_choice" => encode_choice(ir.tool_choice, ir.parallel_tools, ir.tools != []),
        "thinking" => thinking,
        "output_config" => if(output_config == %{}, do: nil, else: output_config),
        "metadata" => if(ir.user, do: %{"user_id" => ir.user}),
        "cache_control" => IR.cache_control(ir.cache.auto),
        "stream" => if(ir.stream, do: true)
      })

    Map.merge(extra, body)
  end

  defp max_tokens(%{max_output_tokens: n}, _flags) when is_integer(n), do: n

  defp max_tokens(ir, flags) do
    d =
      if ir.stream, do: flags.default_max_tokens.stream, else: flags.default_max_tokens.non_stream

    if flags.max_output, do: min(d, flags.max_output), else: d
  end

  defp system([{:text, t, nil}]), do: t
  defp system(blocks), do: Enum.flat_map(blocks, &encode_block/1)

  @doc false
  def messages(msgs) do
    msgs
    |> Enum.map(fn
      %{role: :tool, content: c} -> {"user", Enum.flat_map(c, &encode_block/1)}
      %{role: :system, content: c} -> {"system", Enum.flat_map(c, &encode_block/1)}
      %{role: role, content: c} -> {Atom.to_string(role), Enum.flat_map(c, &encode_block/1)}
    end)
    |> Enum.reject(fn {_, c} -> c == [] end)
    |> merge_roles()
    |> Enum.map(fn {role, c} -> %{"role" => role, "content" => short(c)} end)
  end

  defp merge_roles(list) do
    list
    |> Enum.reduce([], fn
      {role, c}, [{role, prev} | rest] -> [{role, prev ++ c} | rest]
      item, acc -> [item | acc]
    end)
    |> Enum.reverse()
  end

  defp short([%{"type" => "text", "text" => t} = b]) when map_size(b) == 2, do: t
  defp short(c), do: c

  defp encode_block({:text, t, cache}),
    do: [compact(%{"type" => "text", "text" => t, "cache_control" => IR.cache_control(cache)})]

  defp encode_block({:image, src, cache}),
    do: [
      compact(%{
        "type" => "image",
        "source" => encode_source(src),
        "cache_control" => IR.cache_control(cache)
      })
    ]

  defp encode_block({:document, src, cache}),
    do: [
      compact(%{
        "type" => "document",
        "source" => encode_source(src),
        "title" => src[:filename],
        "cache_control" => IR.cache_control(cache)
      })
    ]

  defp encode_block({:audio, _}),
    do: fail!(:unsupported_feature, "Anthropic Messages has no audio input")

  defp encode_block({:video, _}),
    do: fail!(:unsupported_feature, "Anthropic Messages has no video input")

  defp encode_block({:tool_use, id, name, input}),
    do: [%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}]

  defp encode_block({:tool_result, id, _name, inner, err}) do
    content = Enum.flat_map(inner, &encode_block/1)

    [
      compact(%{
        "type" => "tool_result",
        "tool_use_id" => id,
        "content" => short(content),
        "is_error" => if(err, do: true)
      })
    ]
  end

  defp encode_block({:reasoning, :anthropic, %{data: data}}) when is_binary(data),
    do: [%{"type" => "redacted_thinking", "data" => data}]

  defp encode_block({:reasoning, :anthropic, %{signature: sig} = r})
       when is_binary(sig) and sig != "",
       do: [%{"type" => "thinking", "thinking" => r.text || "", "signature" => sig}]

  defp encode_block(_), do: []

  defp encode_source(%{file_id: id}), do: %{"type" => "file", "file_id" => id}
  defp encode_source(%{url: url}), do: %{"type" => "url", "url" => url}

  defp encode_source(%{data: d, mime: mime}),
    do: %{"type" => "base64", "media_type" => mime, "data" => d}

  defp encode_tools(%Request{tools: [], server_tools: []}), do: nil

  defp encode_tools(ir) do
    fns =
      for t <- ir.tools,
          do:
            compact(%{
              "name" => t.name,
              "description" => t.description,
              "input_schema" => t.parameters || %{"type" => "object", "properties" => %{}},
              "strict" => if(t.strict == true, do: true),
              "cache_control" => IR.cache_control(t[:cache])
            })

    fns ++ for({:an_msg, raw} <- ir.server_tools, do: raw)
  end

  defp encode_choice(nil, false, true),
    do: %{"type" => "auto", "disable_parallel_tool_use" => true}

  defp encode_choice(nil, _, _), do: nil

  defp encode_choice(choice, parallel, _) do
    base =
      case choice do
        :auto -> %{"type" => "auto"}
        :none -> %{"type" => "none"}
        :required -> %{"type" => "any"}
        {:tool, n} -> %{"type" => "tool", "name" => n}
      end

    if parallel == false and choice != :none,
      do: Map.put(base, "disable_parallel_tool_use", true),
      else: base
  end

  defp encode_format({:json_schema, _name, schema, _strict}),
    do: %{"type" => "json_schema", "schema" => schema}

  defp encode_format(_), do: nil

  # `{thinking, output_config.effort}` (the IR was already clamped to `flags` by Ket.AI.Translate)
  defp encode_reasoning(%{effort: :none}, _flags, _max), do: {%{"type" => "disabled"}, nil}

  # Anthropic wants 1024 <= budget_tokens < max_tokens
  defp encode_reasoning(%{max_tokens: n}, %{budget_tokens: true}, cap) when is_integer(n),
    do: {%{"type" => "enabled", "budget_tokens" => n |> min(cap - 1) |> max(1024)}, nil}

  defp encode_reasoning(%{effort: e}, %{effort_levels: [_ | _]}, _max)
       when is_atom(e) and e != nil,
       do: {%{"type" => "adaptive"}, Atom.to_string(e)}

  defp encode_reasoning(_, _, _), do: {nil, nil}

  # --- response ---------------------------------------------------------------------------------------------------

  @doc "Decodes an upstream `an_msg` response body."
  @spec decode_response(map()) :: Response.t()
  def decode_response(body) do
    content =
      body
      |> l("content")
      |> Enum.flat_map(fn b ->
        case g(b, "type") do
          t when t in ["text", "thinking", "redacted_thinking"] -> [block(b)]
          "tool_use" -> [{:tool_use, s(b, "id"), s(b, "name"), m(b, "input")}]
          _ -> []
        end
      end)

    %Response{
      id: s(body, "id"),
      model: s(body, "model"),
      content: content,
      stop: stop(s(body, "stop_reason")),
      usage: Usage.normalize(:an_msg, if(is_map(g(body, "usage")), do: body["usage"]))
    }
  end

  @doc "Stop reason of an Anthropic `stop_reason`."
  def stop("max_tokens"), do: :length
  def stop("model_context_window_exceeded"), do: :length
  def stop("tool_use"), do: :tool_calls
  def stop("refusal"), do: :content_filter
  def stop(_), do: :stop

  defp encode_stop(:length), do: "max_tokens"
  defp encode_stop(:tool_calls), do: "tool_use"
  defp encode_stop(:content_filter), do: "refusal"
  defp encode_stop(_), do: "end_turn"

  @doc "Encodes an IR response as an `an_msg` body for the client."
  @spec encode_response(Response.t()) :: map()
  def encode_response(%Response{} = r) do
    content =
      Enum.flat_map(r.content, fn
        {:reasoning, :anthropic, _} = b ->
          encode_block(b)

        {:reasoning, _fam, %{text: t}} when is_binary(t) ->
          [%{"type" => "thinking", "thinking" => t, "signature" => ""}]

        {:reasoning, _, _} ->
          []

        {:text, t, _} ->
          [%{"type" => "text", "text" => t}]

        {:tool_use, id, name, input} ->
          [%{"type" => "tool_use", "id" => an_id(id), "name" => name, "input" => input}]

        _ ->
          []
      end)

    %{
      "id" => r.id || IR.id("msg"),
      "type" => "message",
      "role" => "assistant",
      "model" => r.model,
      "content" => content,
      "stop_reason" => encode_stop(r.stop),
      "stop_sequence" => :null,
      "usage" => encode_usage(r.usage) || %{"input_tokens" => 0, "output_tokens" => 0}
    }
    |> compact()
  end

  # Anthropic SDKs accept any id; keep the upstream's so the next turn's tool_result matches it
  defp an_id(nil), do: IR.id("toolu")
  defp an_id(id), do: id

  @doc "An IR usage map as an Anthropic usage object."
  def encode_usage(nil), do: nil

  def encode_usage(u) do
    %{
      "input_tokens" => u.input,
      "output_tokens" => u.output,
      "cache_read_input_tokens" => u.cache_read,
      "cache_creation_input_tokens" => u.cache_write_5m + u.cache_write_1h,
      "cache_creation" => %{
        "ephemeral_5m_input_tokens" => u.cache_write_5m,
        "ephemeral_1h_input_tokens" => u.cache_write_1h
      }
    }
  end

  # --- stream -----------------------------------------------------------------------------------------------------

  @doc "Initial decoder state for upstream `an_msg` SSE."
  def decoder, do: %{usage: nil, blocks: %{}}

  @doc "One upstream SSE event → `{[ir_event], state}`."
  def decode_event(name, %{} = d, st), do: decode_type(s(d, "type") || name, d, st)
  def decode_event(_name, _other, st), do: {[], st}

  defp decode_type("message_start", d, st) do
    msg = m(d, "message")
    st = %{st | usage: Usage.merge(st.usage, map_or_nil(g(msg, "usage")))}
    {[{:start, %{id: s(msg, "id"), model: s(msg, "model")}}], st}
  end

  defp decode_type("content_block_start", d, st) do
    i = g(d, "index") || 0
    b = m(d, "content_block")
    {block_start(g(b, "type"), i, b), %{st | blocks: Map.put(st.blocks, i, g(b, "type"))}}
  end

  defp decode_type("content_block_delta", d, st),
    do: {block_delta(m(d, "delta"), g(d, "index") || 0), st}

  defp decode_type("message_delta", d, st) do
    st = %{st | usage: Usage.merge(st.usage, map_or_nil(g(d, "usage")))}

    stop =
      case s(m(d, "delta"), "stop_reason") do
        nil -> []
        reason -> [{:stop, stop(reason)}]
      end

    {[{:usage, Usage.normalize(:an_msg, st.usage)} | stop], st}
  end

  defp decode_type("message_stop", _d, st), do: {[:end], st}

  defp decode_type("error", d, st),
    do: {[{:error, s(m(d, "error"), "message") || "upstream error"}], st}

  defp decode_type(_type, _d, st), do: {[], st}

  defp map_or_nil(%{} = m), do: m
  defp map_or_nil(_), do: nil

  defp block_start("tool_use", i, b),
    do: [{:tool_start, i, s(b, "id") || IR.id("toolu"), s(b, "name") || ""}]

  defp block_start("redacted_thinking", _i, b),
    do: [{:reasoning_data, :anthropic, s(b, "data") || ""}]

  defp block_start("text", _i, b), do: nonempty(:text, s(b, "text"))
  defp block_start(_type, _i, _b), do: []

  defp block_delta(%{"type" => "text_delta"} = d, _i), do: nonempty(:text, s(d, "text"))

  defp block_delta(%{"type" => "thinking_delta"} = d, _i),
    do:
      Enum.map(nonempty(:text, s(d, "thinking")), fn {:text, t} -> {:reasoning, :anthropic, t} end)

  defp block_delta(%{"type" => "signature_delta"} = d, _i),
    do: [{:reasoning_sig, :anthropic, s(d, "signature") || ""}]

  defp block_delta(%{"type" => "input_json_delta"} = d, i),
    do: Enum.map(nonempty(:text, s(d, "partial_json")), fn {:text, t} -> {:tool_args, i, t} end)

  defp block_delta(_d, _i), do: []

  defp nonempty(_tag, nil), do: []
  defp nonempty(_tag, ""), do: []
  defp nonempty(tag, t), do: [{tag, t}]

  @doc "Initial encoder state for an `an_msg` client stream."
  def encoder,
    do: %{started: false, index: -1, open: nil, stop: :stop, usage: nil, id: nil, model: nil}

  @doc "One IR event → `{iodata, state}` of client SSE."
  def encode_event({:start, meta}, st) do
    st = %{st | started: true, id: meta[:id] || IR.id("msg"), model: meta[:model]}

    msg =
      compact(%{
        "id" => st.id,
        "type" => "message",
        "role" => "assistant",
        "model" => st.model,
        "content" => [],
        "stop_reason" => :null,
        "stop_sequence" => :null,
        "usage" => %{"input_tokens" => 0, "output_tokens" => 0}
      })

    {event("message_start", %{"message" => msg}), st}
  end

  def encode_event(ev, %{started: false} = st) do
    {head, st} = encode_event({:start, %{}}, st)
    {more, st} = encode_event(ev, st)
    {[head, more], st}
  end

  def encode_event({:text, t}, st) do
    {open, st} = ensure(st, :text, %{"type" => "text", "text" => ""})
    {[open, delta(st, %{"type" => "text_delta", "text" => t})], st}
  end

  def encode_event({:reasoning, _fam, t}, st) do
    {open, st} =
      ensure(st, :thinking, %{"type" => "thinking", "thinking" => "", "signature" => ""})

    {[open, delta(st, %{"type" => "thinking_delta", "thinking" => t})], st}
  end

  def encode_event({:reasoning_sig, :anthropic, sig}, %{open: :thinking} = st),
    do: {delta(st, %{"type" => "signature_delta", "signature" => sig}), st}

  def encode_event({:reasoning_data, :anthropic, data}, st) do
    {closed, st} = close(st)
    st = %{st | index: st.index + 1}

    {[
       closed,
       event("content_block_start", %{
         "index" => st.index,
         "content_block" => %{"type" => "redacted_thinking", "data" => data}
       }),
       event("content_block_stop", %{"index" => st.index})
     ], st}
  end

  def encode_event({:tool_start, i, id, name}, st) do
    {open, st} =
      ensure(st, {:tool, i}, %{"type" => "tool_use", "id" => id, "name" => name, "input" => %{}})

    {open, st}
  end

  def encode_event({:tool_args, i, chunk}, %{open: {:tool, i}} = st),
    do: {delta(st, %{"type" => "input_json_delta", "partial_json" => chunk}), st}

  def encode_event({:stop, reason}, st), do: {[], %{st | stop: reason}}
  def encode_event({:usage, u}, st), do: {[], %{st | usage: u}}

  def encode_event(:end, st) do
    {closed, st} = close(st)
    usage = encode_usage(st.usage) || %{"output_tokens" => 0}

    {[
       closed,
       event("message_delta", %{
         "delta" => %{"stop_reason" => encode_stop(st.stop), "stop_sequence" => :null},
         "usage" => usage
       }),
       event("message_stop", %{})
     ], st}
  end

  def encode_event(_ev, st), do: {[], st}

  defp ensure(%{open: kind} = st, kind, _block), do: {[], st}

  defp ensure(st, kind, block) do
    {closed, st} = close(st)
    st = %{st | index: st.index + 1, open: kind}
    {[closed, event("content_block_start", %{"index" => st.index, "content_block" => block})], st}
  end

  defp close(%{open: nil} = st), do: {[], st}
  defp close(st), do: {event("content_block_stop", %{"index" => st.index}), %{st | open: nil}}

  defp delta(st, d), do: event("content_block_delta", %{"index" => st.index, "delta" => d})

  defp event(type, fields),
    do: ["event: ", type, "\ndata: ", :json.encode(Map.put(fields, "type", type)), "\n\n"]
end
