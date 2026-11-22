defmodule Ket.AI.Plugins.Web do
  @moduledoc """
  The `web` plugin (04 §25.2) and the response-shape helpers the plugins share.

  Engine (`engine/2`): `native` when the target searches itself, else an external search provider
  (`Ket.AI.Search`). Native search per target: OpenRouter (the plugin is forwarded), OpenAI Responses (the
  `web_search` tool), OpenAI Chat on a `*search*` model (`web_search_options`), Anthropic (the
  `web_search_20250305` server tool, `max_uses` = `max_results`) and Gemini (`google_search` grounding).

  External: the last user message is the query; the results go in as one more system text (`search_prompt`, then
  numbered sources). Citations (`cites/2`): one per source, spanning the first markdown link to its URL, else the
  bare URL, else its `[n]` marker (character offsets; 0–0 when the answer never cites it). They are attached in the
  client's shape (`attach/3`): OpenAI Chat `message.annotations[{type: url_citation, url_citation: {...}}]`,
  Responses `output_text.annotations[{type: url_citation, url, title, start_index, end_index}]`, Anthropic text
  block `citations[{type: web_search_result_location, url, title, cited_text}]`, Gemini `groundingMetadata`. A
  native search translated across formats has the provider's own citations read (`extract/2`) and re-attached.
  """
  alias Ket.AI.{IR, Plugins, Translate}

  @sizes ~w(low medium high)
  @default_prompt "A web search was conducted. Incorporate the following web search results into your response. " <>
                    "IMPORTANT: Cite them using markdown links named using the domain of the source. " <>
                    "Example: [nytimes.com](https://nytimes.com/some-page)."

  @doc false
  def options(p) do
    o = %{
      max_results: p["max_results"] || 5,
      search_prompt: p["search_prompt"] || @default_prompt,
      engine: p["engine"],
      context_size: context_size(p)
    }

    cond do
      not max_results?(o.max_results) ->
        Plugins.invalid("web: max_results is an integer from 1 to 20")

      not search_prompt?(o.search_prompt) ->
        Plugins.invalid("web: search_prompt is text up to 8000 bytes")

      not engine_name?(o.engine) ->
        Plugins.invalid("web: engine is native, a search provider slug or kind")

      not context_size?(o.context_size) ->
        Plugins.invalid("web: search_context_size is low, medium or high")

      true ->
        {:ok, o}
    end
  end

  defp context_size(%{"web_search_options" => %{} = w} = p),
    do: w["search_context_size"] || p["search_context_size"]

  defp context_size(p), do: p["search_context_size"]

  defp max_results?(n), do: is_integer(n) and n in 1..20
  defp search_prompt?(s), do: is_binary(s) and byte_size(s) <= 8000
  defp engine_name?(e), do: e == nil or (is_binary(e) and byte_size(e) <= 64)
  defp context_size?(s), do: s == nil or s in @sizes

  @doc "`{:ok, nil | :native | {:external, compiled_search_provider}}` for the target in `info`."
  @spec engine(map() | nil, map()) ::
          {:ok, nil | :native | {:external, map()}} | {:error, Ket.Error.t()}
  def engine(nil, _info), do: {:ok, nil}

  def engine(o, info) do
    native? = native?(info.api_type, info.egress, info.upstream_model)
    usable = Enum.filter(info.search || [], & &1.usable)

    case o.engine do
      e when e in [nil, "native"] and native? ->
        {:ok, :native}

      "native" ->
        unsupported(
          "web: #{info.api_type} does not search natively for #{info.upstream_model} (#{info.egress})"
        )

      name ->
        external(name, usable)
    end
  end

  defp external(nil, [sp | _]), do: {:ok, {:external, sp}}

  defp external(nil, []),
    do:
      unsupported(
        "web: the target has no native search and the project no usable search provider"
      )

  defp external(name, usable) do
    case Enum.find(usable, &(&1.slug == name)) ||
           Enum.find(usable, &(Atom.to_string(&1.kind) == name)) do
      nil -> Plugins.invalid("web: no usable search provider #{inspect(name)} in this project")
      sp -> {:ok, {:external, sp}}
    end
  end

  defp unsupported(msg),
    do: {:error, Ket.Error.new(:unsupported_feature, msg, %{reason: "plugin_unavailable"})}

  @doc "Whether the target searches the web itself for `egress`."
  @spec native?(atom(), atom() | nil, String.t()) :: boolean()
  def native?(:openrouter, egress, _model), do: egress in [:oa_chat, :oa_resp]
  def native?(:openai, :oa_resp, _model), do: true
  def native?(:openai, :oa_chat, model), do: String.contains?(model, "search")
  def native?(:anthropic, :an_msg, _model), do: true
  def native?(:google, :gm_gen, _model), do: true
  def native?(_api, _egress, _model), do: false

  @doc "The upstream body with the target's own search tool (OpenRouter's plugin is forwarded by the caller)."
  @spec native(map(), atom(), atom(), map()) :: map()
  def native(body, :openai, :oa_resp, o),
    do:
      add_tool(
        body,
        IR.compact(%{"type" => "web_search", "search_context_size" => o.context_size})
      )

  def native(body, :openai, :oa_chat, o),
    do:
      Map.put_new(
        body,
        "web_search_options",
        IR.compact(%{"search_context_size" => o.context_size})
      )

  def native(body, :anthropic, :an_msg, o),
    do:
      add_tool(body, %{
        "type" => "web_search_20250305",
        "name" => "web_search",
        "max_uses" => o.max_results
      })

  def native(body, :google, :gm_gen, _o), do: add_tool(body, %{"google_search" => %{}})
  def native(body, _api, _egress, _o), do: body

  defp add_tool(body, tool) do
    tools = if is_list(body["tools"]), do: body["tools"], else: []
    Map.put(body, "tools", tools ++ [tool])
  end

  # --- external search --------------------------------------------------------------------------------------------

  @doc """
  The search query: the last user message's own text blocks, space-joined, its last 400 characters (the question
  usually ends the message). Pass the IR from before the file parser, so no document text reaches the provider.
  """
  @spec query_text(IR.Request.t()) :: String.t()
  def query_text(%IR.Request{messages: msgs}) do
    case msgs |> Enum.filter(&(&1.role == :user)) |> List.last() do
      nil ->
        ""

      m ->
        m.content
        |> Enum.flat_map(fn
          {:text, t, _} -> [String.trim(t)]
          _ -> []
        end)
        |> Enum.reject(&(&1 == ""))
        |> Enum.join(" ")
        |> then(&String.slice(&1, max(String.length(&1) - 400, 0), 400))
    end
  end

  @doc "The IR with the results as one more system text."
  @spec inject(IR.Request.t(), [map()], String.t()) :: IR.Request.t()
  def inject(ir, [], _prompt), do: ir

  def inject(ir, results, prompt) do
    sources =
      results
      |> Enum.with_index(1)
      |> Enum.map_join("\n\n", fn {r, i} -> "[#{i}] #{r.title}\nURL: #{r.url}\n#{r.snippet}" end)

    %{ir | system: ir.system ++ [{:text, prompt <> "\n\n" <> sources, nil}]}
  end

  @doc "One citation per source in `text`: `%{url, title, start_index, end_index}` (character offsets)."
  @spec cites(String.t(), [map()]) :: [map()]
  def cites(text, sources) do
    sources
    |> Enum.with_index(1)
    |> Enum.map(fn {s, i} ->
      {a, b} = span(text, s.url, i)
      %{url: s.url, title: s.title, start_index: a, end_index: b}
    end)
  end

  defp span(text, url, i) do
    case :binary.match(text, "](" <> url) do
      {at, len} ->
        open = link_open(text, at)
        close = close_paren(text, at + len)
        {chars(text, open), chars(text, close)}

      :nomatch ->
        bare_span(text, url, i)
    end
  end

  # the bare URL, else the `[n]` marker
  defp bare_span(text, url, i) do
    case :binary.match(text, url) do
      {at, len} -> {chars(text, at), chars(text, at + len)}
      :nomatch -> marker_span(text, i)
    end
  end

  defp marker_span(text, i) do
    case :binary.match(text, "[#{i}]") do
      {at, len} -> {chars(text, at), chars(text, at + len)}
      :nomatch -> {0, 0}
    end
  end

  # the `[` that opens the link text ending at `at` (within 300 bytes), else `at`
  defp link_open(text, at) do
    from = max(at - 300, 0)

    case :binary.matches(binary_part(text, from, at - from), "[") do
      [] -> at
      ms -> from + elem(List.last(ms), 0)
    end
  end

  defp close_paren(text, at) do
    case :binary.match(text, ")", scope: {at, byte_size(text) - at}) do
      {p, 1} -> p + 1
      :nomatch -> at
    end
  end

  defp chars(text, bytes), do: text |> binary_part(0, bytes) |> String.length()

  @doc "A citation as the flat `url_citation` object (Responses shape, the `ket.citations` event)."
  def flat(c),
    do: %{
      "type" => "url_citation",
      "url" => c.url,
      "title" => c.title,
      "start_index" => c.start_index,
      "end_index" => c.end_index
    }

  # --- response shapes ----------------------------------------------------------------------------------------------

  @doc "The answer text of a client body of `format` (text blocks joined)."
  @spec text(atom(), map()) :: String.t()
  def text(format, body) do
    IR.text(Translate.codec(format).decode_response(body).content)
  rescue
    _ -> ""
  end

  @doc "A client body of `format` whose answer text is `text` (the first text part; other text parts emptied)."
  @spec put_text(atom(), map(), String.t()) :: map()
  def put_text(:oa_chat, body, text),
    do: update_first(body, "choices", fn c -> put_in(c, ["message", "content"], text) end)

  def put_text(:oa_resp, body, text) do
    body
    |> update_parts("output", "content", "output_text", text)
    |> then(fn b ->
      if Map.has_key?(b, "output_text"), do: Map.put(b, "output_text", text), else: b
    end)
  end

  def put_text(:an_msg, body, text), do: update_texts(body, "content", text)

  def put_text(:gm_gen, body, text),
    do:
      update_first(body, "candidates", fn c ->
        Map.update(c, "content", %{}, &update_texts(&1, "parts", text))
      end)

  def put_text(_format, body, _text), do: body

  defp update_first(body, key, fun) do
    case body[key] do
      [first | rest] when is_map(first) -> Map.put(body, key, [fun.(first) | rest])
      _ -> body
    end
  end

  # Responses: the first output_text of the message items gets `text`, later ones ""
  defp update_parts(body, items_key, parts_key, type, text) do
    {items, _} =
      Enum.map_reduce(List.wrap(body[items_key]), false, fn
        %{"type" => "message"} = item, done ->
          {parts, done} =
            Enum.map_reduce(List.wrap(item[parts_key]), done, fn
              %{"type" => ^type} = p, false -> {Map.put(p, "text", text), true}
              %{"type" => ^type} = p, true -> {Map.put(p, "text", ""), true}
              p, d -> {p, d}
            end)

          {Map.put(item, parts_key, parts), done}

        item, done ->
          {item, done}
      end)

    Map.put(body, items_key, items)
  end

  # Anthropic content / Gemini parts: the first plain text part gets `text`, later ones are dropped
  defp update_texts(m, key, text) do
    {parts, _} =
      Enum.flat_map_reduce(List.wrap(m[key]), false, fn p, done ->
        cond do
          not plain_text?(p) -> {[p], done}
          done -> {[], true}
          true -> {[Map.put(p, "text", text)], true}
        end
      end)

    Map.put(m, key, parts)
  end

  defp plain_text?(%{"type" => "text"}), do: true

  defp plain_text?(%{"text" => t} = p) when is_binary(t),
    do: not Map.has_key?(p, "type") and p["thought"] != true

  defp plain_text?(_), do: false

  @doc "A client body of `format` with `cites` attached in that format's citation shape."
  @spec attach(atom(), map(), [map()]) :: map()
  def attach(_format, body, []), do: body

  def attach(:oa_chat, body, cites) do
    anns =
      Enum.map(cites, fn c ->
        %{
          "type" => "url_citation",
          "url_citation" => %{
            "url" => c.url,
            "title" => c.title,
            "start_index" => c.start_index,
            "end_index" => c.end_index
          }
        }
      end)

    update_first(body, "choices", fn ch ->
      Map.update(ch, "message", %{"annotations" => anns}, fn m ->
        Map.put(m, "annotations", List.wrap(nil_list(m["annotations"])) ++ anns)
      end)
    end)
  end

  def attach(:oa_resp, body, cites) do
    anns = Enum.map(cites, &flat/1)

    {items, _} =
      Enum.map_reduce(List.wrap(body["output"]), false, fn
        %{"type" => "message"} = item, false ->
          {parts, done} =
            Enum.map_reduce(List.wrap(item["content"]), false, fn
              %{"type" => "output_text"} = p, false ->
                {Map.put(p, "annotations", List.wrap(nil_list(p["annotations"])) ++ anns), true}

              p, d ->
                {p, d}
            end)

          {Map.put(item, "content", parts), done}

        item, done ->
          {item, done}
      end)

    Map.put(body, "output", items)
  end

  def attach(:an_msg, body, cites) do
    text = text(:an_msg, body)

    citations =
      Enum.map(cites, fn c ->
        %{
          "type" => "web_search_result_location",
          "url" => c.url,
          "title" => c.title,
          "cited_text" => String.slice(text, c.start_index, c.end_index - c.start_index),
          "encrypted_index" => ""
        }
      end)

    {content, _} =
      Enum.map_reduce(List.wrap(body["content"]), false, fn
        %{"type" => "text"} = b, false ->
          {Map.put(b, "citations", List.wrap(nil_list(b["citations"])) ++ citations), true}

        b, d ->
          {b, d}
      end)

    Map.put(body, "content", content)
  end

  def attach(:gm_gen, body, cites) do
    text = text(:gm_gen, body)

    chunks = Enum.map(cites, &%{"web" => %{"uri" => &1.url, "title" => &1.title}})

    supports =
      cites
      |> Enum.with_index()
      |> Enum.reject(fn {c, _} -> c.end_index == 0 end)
      |> Enum.map(fn {c, i} ->
        seg = String.slice(text, c.start_index, c.end_index - c.start_index)
        start = byte_size(String.slice(text, 0, c.start_index))

        %{
          "segment" => %{
            "startIndex" => start,
            "endIndex" => start + byte_size(seg),
            "text" => seg
          },
          "groundingChunkIndices" => [i]
        }
      end)

    update_first(body, "candidates", fn c ->
      Map.put(c, "groundingMetadata", %{
        "groundingChunks" => chunks,
        "groundingSupports" => supports
      })
    end)
  end

  def attach(_format, body, _cites), do: body

  defp nil_list(l) when is_list(l), do: l
  defp nil_list(_), do: []

  @doc "The provider's own web citations in an upstream body of `format` (normalized, character offsets)."
  @spec extract(atom(), map()) :: [map()]
  def extract(:oa_chat, body) do
    case body["choices"] do
      [%{"message" => %{"annotations" => anns}} | _] when is_list(anns) ->
        for %{"type" => "url_citation", "url_citation" => %{"url" => u} = c} <- anns,
            is_binary(u),
            do: cite(u, c["title"], c["start_index"], c["end_index"])

      _ ->
        []
    end
  end

  def extract(:oa_resp, body) do
    texts =
      for %{"type" => "message", "content" => parts} when is_list(parts) <-
            List.wrap(body["output"]),
          %{"type" => "output_text"} = p <- parts,
          do: p

    {cites, _} =
      Enum.flat_map_reduce(texts, 0, fn p, offset ->
        anns =
          for %{"type" => "url_citation", "url" => u} = a <- List.wrap(nil_list(p["annotations"])),
              is_binary(u),
              do: cite(u, a["title"], add(a["start_index"], offset), add(a["end_index"], offset))

        {anns, offset + String.length(if(is_binary(p["text"]), do: p["text"], else: ""))}
      end)

    cites
  end

  def extract(:an_msg, body) do
    {cites, _} =
      Enum.flat_map_reduce(List.wrap(body["content"]), 0, fn
        %{"type" => "text", "text" => t} = b, offset when is_binary(t) ->
          len = String.length(t)

          cs =
            for %{"type" => "web_search_result_location", "url" => u} = c <-
                  nil_list(b["citations"]),
                is_binary(u),
                do: cite(u, c["title"], offset, offset + len)

          {cs, offset + len}

        _, offset ->
          {[], offset}
      end)

    cites
  end

  def extract(:gm_gen, body) do
    with [c | _] <- body["candidates"],
         %{} = gm <- c["groundingMetadata"] do
      text = text(:gm_gen, body)
      chunks = nil_list(gm["groundingChunks"])

      for %{"segment" => %{} = seg, "groundingChunkIndices" => [i | _]} <-
            nil_list(gm["groundingSupports"]),
          is_integer(i) and i >= 0,
          %{"web" => %{"uri" => u} = w} <- [Enum.at(chunks, i)],
          is_binary(u) do
        a = byte_chars(text, seg["startIndex"])
        cite(u, w["title"], a, byte_chars(text, seg["endIndex"]))
      end
    else
      _ -> []
    end
  end

  def extract(_format, _body), do: []

  defp cite(url, title, a, b),
    do: %{
      url: url,
      title: if(is_binary(title), do: title, else: url),
      start_index: if(is_integer(a), do: a, else: 0),
      end_index: if(is_integer(b), do: b, else: 0)
    }

  defp add(a, off) when is_integer(a), do: a + off
  defp add(_a, _off), do: nil

  # Gemini segment offsets are UTF-8 bytes
  defp byte_chars(text, n) when is_integer(n) and n >= 0 and n <= byte_size(text),
    do: text |> binary_part(0, n) |> String.length()

  defp byte_chars(_text, _n), do: 0
end
