defmodule Ket.AI.Translate do
  @moduledoc """
  Chat translation between the built-in formats (04 §5): `ingress → IR → egress` for requests, `egress → IR →
  ingress` for responses and errors, and `Ket.AI.Translate.Stream` for SSE. One codec per format
  (`Ket.AI.Translate.{OAChat, OAResp, ANMsg, GMGen}`); `adjust/5` applies the capability rules of §5.3 and the
  parameter support matrix (`Ket.AI.ParamMatrix`, ADR-34) to the IR between the two.

  Modes (`ket-translation`, §2.2, OD-64): `:strict` (default), `:lenient` (default for `ket.auto`) and
  `:strict_params`. Sampling params the target does not take are dropped in `:strict` and `:lenient` (listed in
  `x-ket-dropped-params`) and refused in `:strict_params` or with `provider.require_parameters`; efforts are
  clamped to the target's levels (`x-ket-clamped-params`; the catalog row's `effort_levels` over the matrix's), and
  refused (`400 invalid_input`) in `:strict_params`; lossy features (`capabilities/0` cells `:no`) are `400 unsupported_feature`
  unless the mode is `:lenient`, which drops them with a `ket-warning`.

  Multimodal inputs (04 §25.5, #170): audio, video and document parts are checked per target by `accepts?/3` (the
  egress format, the matrix flags `audio_input` / `video_input` / `file_input` and the catalog row's `audio` /
  `video` / `pdf` capabilities). A part the target cannot take is lossy: `400 unsupported_feature` in strict mode
  (documents name the `file-parser` plugin), dropped in lenient mode, where the proxy also runs the file-parser
  (`pdf-text`) first so base64 documents reach the model as text.

  `custom` providers never come here (their script converts, §4.4), nor do other model kinds (§24).
  """
  alias Ket.AI.{Formats, IR, ParamMatrix, Usage}
  alias Ket.AI.IR.Request
  alias Ket.AI.Translate.{ANMsg, GMGen, OAChat, OAResp}
  alias Ket.Error

  @formats [:oa_chat, :oa_resp, :an_msg, :gm_gen]
  @fetch_max 20 * 1024 * 1024
  # one request's inlining budget: distinct URLs, total bytes, wall time (review D #74)
  @fetch_urls 16
  @fetch_total 40 * 1024 * 1024
  @fetch_ms 60_000

  @type mode :: :strict | :lenient | :strict_params
  @type notes :: %{dropped: [String.t()], clamped: [String.t()], warnings: [String.t()]}
  # `capabilities`: the catalog row's (nil when the model has no row: unchecked)
  @type target :: %{
          required(:api_type) => atom(),
          required(:upstream_model) => String.t(),
          required(:slug) => String.t(),
          optional(:capabilities) => [String.t()] | nil,
          # the catalog row's data (`effort_levels`, `default_effort` replace the matrix's)
          optional(:catalog) => map() | nil
        }

  @doc "The chat formats this module translates between."
  def formats, do: @formats

  @doc "The codec module of a chat format."
  @spec codec(atom()) :: module()
  def codec(:oa_chat), do: OAChat
  def codec(:oa_resp), do: OAResp
  def codec(:an_msg), do: ANMsg
  def codec(:gm_gen), do: GMGen

  @doc """
  The egress format for `ingress` against a target serving `target_formats` natively (§5.1): the ingress format
  when served (passthrough), else the target's preferred (first) translatable format, else nil.
  """
  @spec pick_format(atom(), [atom()]) :: atom() | nil
  def pick_format(ingress, target_formats) do
    if ingress in target_formats,
      do: ingress,
      else: Enum.find(target_formats, &(&1 in @formats))
  end

  @doc "The translation mode of a `ket-translation` header value (`model` `ket.auto` defaults to lenient)."
  @spec mode(String.t() | nil, String.t() | nil) :: mode()
  def mode("lenient", _model), do: :lenient
  def mode("strict-params", _model), do: :strict_params
  def mode("strict", _model), do: :strict
  def mode(_, "ket.auto"), do: :lenient
  def mode(_, _model), do: :strict

  @doc """
  Feature support by egress format (§5.3), the matrix `adjust/5` enforces and the docs page renders: `:yes`
  (translated 1:1), `:warn` (translated with a `ket-warning`) or `:no` (`400 unsupported_feature`, dropped in
  lenient mode). Sampling and reasoning params are per model (`Ket.AI.ParamMatrix`).
  """
  @spec capabilities() :: [{String.t(), %{atom() => :yes | :warn | :no}}]
  def capabilities do
    all = fn v -> Map.new(@formats, &{&1, v}) end

    [
      {"System prompt (leading)", all.(:yes)},
      {"Mid-conversation system message", %{all.(:yes) | an_msg: :warn, gm_gen: :warn}},
      {"Text, tool definitions, tool calls, tool results", all.(:yes)},
      {"Images (base64, URL)", all.(:yes)},
      {"Image `detail`", %{all.(:yes) | an_msg: :warn, gm_gen: :warn}},
      {"PDF / documents (base64)", all.(:yes)},
      {"Documents by URL (fetched and inlined for OpenAI Chat, except OpenRouter, and Gemini)",
       all.(:yes)},
      {"Provider file ids (cross-format)", all.(:no)},
      {"Audio input (base64; URLs fetched and inlined)",
       %{all.(:yes) | an_msg: :no, oa_resp: :no}},
      {"Video input (URL or base64; models with video input)",
       %{all.(:yes) | an_msg: :no, oa_resp: :no}},
      {"Structured output (JSON schema)", all.(:yes)},
      {"JSON mode (`json_object`)", %{all.(:yes) | an_msg: :no}},
      {"Parallel tool-call control", %{all.(:yes) | gm_gen: :warn}},
      {"Built-in / server tools (cross-format)", all.(:no)},
      {"`n > 1` (cross-format)", all.(:no)},
      {"Reasoning replay (same family only)", all.(:yes)},
      {"Cache markers (dropped where the target caches implicitly)", all.(:yes)}
    ]
  end

  # --- requests -----------------------------------------------------------------------------------------------------

  @doc """
  Decodes a parsed ingress request (`Ket.AI.Formats.request/0`) to the IR: `{:ok, ir, warnings}`. Gemini bodies are
  decoded here (passthrough never decodes them).
  """
  @spec decode(map()) :: {:ok, Request.t(), [String.t()]} | {:error, Error.t()}
  def decode(%{format: :gm_gen} = req) do
    case Usage.decode(req.raw) do
      %{} = body -> guard(fn -> GMGen.decode_request(body, req.model, req.stream) end)
      _ -> {:error, Error.new(:invalid_input, "the body is not a JSON object")}
    end
  end

  # Interactions (#166) is Google's own API: passthrough only
  def decode(%{format: :gm_int}),
    do:
      {:error,
       Error.new(
         :unsupported_feature,
         "Interactions requests are not translated: send them to a Google target with the Interactions API"
       )}

  def decode(%{format: f, body: %{} = body}), do: guard(fn -> codec(f).decode_request(body) end)
  def decode(_req), do: {:error, Error.new(:invalid_input, "the body is not a JSON object")}

  @doc """
  Translates a parsed ingress request for `target` speaking `egress`: decode, `adjust/5`, encode. Returns the
  upstream body, the adjusted IR and the notes for the response headers.
  """
  @spec request(map(), atom(), target(), mode()) ::
          {:ok, %{body: map(), ir: Request.t(), notes: notes()}} | {:error, Error.t()}
  def request(req, egress, target, mode) do
    with {:ok, ir, warns} <- decode(req), do: request_ir(ir, warns, req, egress, target, mode)
  end

  @doc "`request/4` from an already decoded (and transformed, `Ket.AI.Transforms`) IR with its decode warnings."
  @spec request_ir(Request.t(), [String.t()], map(), atom(), target(), mode()) ::
          {:ok, %{body: map(), ir: Request.t(), notes: notes()}} | {:error, Error.t()}
  def request_ir(ir, warns, req, egress, target, mode) do
    ir = %{ir | model: target.upstream_model, stream: req.stream}

    with {:ok, ir, notes} <- adjust(ir, req.format, egress, target, mode) do
      notes = %{notes | warnings: Enum.uniq(warns ++ notes.warnings)}
      encode(ir, egress, target, notes)
    end
  end

  @doc "Encodes an (adjusted) IR for `egress`."
  @spec encode(Request.t(), atom(), target(), notes()) ::
          {:ok, %{body: map(), ir: Request.t(), notes: notes()}} | {:error, Error.t()}
  def encode(ir, egress, target, notes \\ %{dropped: [], clamped: [], warnings: []}) do
    ctx = %{
      api_type: target.api_type,
      flags: ParamMatrix.flags(target.api_type, target.upstream_model, target[:catalog])
    }

    case guard(fn -> {codec(egress).encode_request(ir, ctx), []} end) do
      {:ok, body, _} -> {:ok, %{body: body, ir: ir, notes: notes}}
      {:error, _} = e -> e
    end
  end

  @doc """
  The body of a `count_tokens` call translated to `egress` (`:an_msg` → `/v1/messages/count_tokens`,
  `:gm_gen` → `:countTokens` with a `generateContentRequest`).
  """
  @spec count_request(map(), atom(), target()) :: {:ok, map()} | {:error, Error.t()}
  def count_request(req, egress, target) do
    with {:ok, %{body: body}} <- request(%{req | stream: false}, egress, target, :lenient) do
      case egress do
        :an_msg ->
          {:ok, Map.take(body, ~w(model messages system tools tool_choice thinking))}

        :gm_gen ->
          inner = Map.take(body, ~w(contents systemInstruction tools toolConfig generationConfig))

          {:ok,
           %{
             "generateContentRequest" =>
               Map.put(inner, "model", "models/" <> target.upstream_model)
           }}
      end
    end
  end

  @doc "A `count_tokens` response of `egress` as `ingress`'s shape."
  @spec count_response(atom(), atom(), binary()) :: {:ok, iodata()} | {:error, Error.t()}
  def count_response(egress, ingress, raw) do
    n =
      case {egress, Usage.decode(raw)} do
        {:gm_gen, %{"totalTokens" => n}} when is_integer(n) -> n
        {_, %{"input_tokens" => n}} when is_integer(n) -> n
        _ -> nil
      end

    cond do
      n == nil ->
        {:error, Error.new(:upstream_error, "the provider's token count is not readable")}

      ingress == :gm_gen ->
        {:ok, :json.encode(%{"totalTokens" => n})}

      true ->
        {:ok, :json.encode(%{"input_tokens" => n})}
    end
  end

  # untrusted bodies: a malformed field is the client's 400, never a 500
  @malformed [
    FunctionClauseError,
    CaseClauseError,
    MatchError,
    ArgumentError,
    KeyError,
    BadMapError,
    Protocol.UndefinedError
  ]

  defp guard(fun) do
    {ir, warns} = fun.()
    {:ok, ir, warns}
  rescue
    _e in @malformed ->
      {:error,
       Error.new(:invalid_input, "the request has a malformed field that cannot be translated")}
  catch
    {:ket_translate, %Error{} = e} -> {:error, e}
  end

  # --- adjust (§5.3 rules + the parameter matrix) ---------------------------------------------------------------------

  @doc """
  Applies the cross-format rules of §5.3 and the parameter matrix of `target`'s model to `ir` (ingress format
  `from`, egress `to`): `{:ok, ir, notes}` or `{:error, unsupported_feature}`.
  """
  @spec adjust(Request.t(), atom(), atom(), target(), mode()) ::
          {:ok, Request.t(), notes()} | {:error, Error.t()}
  def adjust(%Request{} = ir, from, to, target, mode) do
    st = %{
      ir: ir,
      from: from,
      to: to,
      target: target,
      mode: mode,
      flags: ParamMatrix.flags(target.api_type, target.upstream_model, target[:catalog]),
      notes: %{dropped: [], clamped: [], warnings: []}
    }

    steps = [
      &file_ids/1,
      &audio/1,
      &video/1,
      &documents/1,
      &server_tools/1,
      &candidates/1,
      &json_object/1,
      &detail/1,
      &parallel/1,
      &mid_system/1,
      &inline_urls/1,
      &cache_markers/1,
      &sampling/1,
      &reasoning/1,
      &forced_tool_choice/1
    ]

    Enum.reduce_while(steps, {:ok, st}, fn step, {:ok, st} ->
      case step.(st) do
        {:ok, st} -> {:cont, {:ok, st}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, st} -> {:ok, st.ir, st.notes}
      e -> e
    end
  end

  defp warn(st, w), do: put_in(st.notes.warnings, st.notes.warnings ++ [w])
  defp dropped(st, p), do: put_in(st.notes.dropped, st.notes.dropped ++ [p])
  defp clamped(st, p), do: put_in(st.notes.clamped, st.notes.clamped ++ [p])

  # a lossy feature: 400 unless lenient, which drops it with a warning
  defp lossy(st, feature, message, drop) do
    if st.mode == :lenient do
      {:ok, st |> drop.() |> warn("dropped=" <> feature)}
    else
      {:error,
       Error.new(
         :unsupported_feature,
         "#{message} (#{st.target.slug} serves #{st.to}); send ket-translation: lenient to drop it"
       )}
    end
  end

  defp map_blocks(ir, fun) do
    msgs = Enum.map(ir.messages, fn msg -> %{msg | content: blocks(msg.content, fun)} end)
    %{ir | system: blocks(ir.system, fun), messages: msgs}
  end

  defp blocks(list, fun) do
    Enum.flat_map(list, fn
      {:tool_result, id, name, inner, err} -> [{:tool_result, id, name, blocks(inner, fun), err}]
      b -> fun.(b)
    end)
  end

  defp any_block?(ir, pred), do: Enum.any?(all_blocks(ir), pred)

  # every block, tool results' inner blocks in place of the result
  defp all_blocks(ir) do
    (ir.system ++ Enum.flat_map(ir.messages, & &1.content))
    |> Enum.flat_map(fn
      {:tool_result, _, _, inner, _} -> inner
      b -> [b]
    end)
  end

  defp file_id?({kind, %{file_id: _}, _}) when kind in [:image, :document], do: true
  defp file_id?({kind, %{file_id: _}}) when kind in [:audio, :video], do: true

  # shortcut: Ket's own file ids (/ai/v1/files, 04 §25.6) are not resolved yet; they land with #166
  defp file_id?(_), do: false

  defp file_ids(%{from: same, to: same} = st), do: {:ok, st}

  defp file_ids(st) do
    if any_block?(st.ir, &file_id?/1),
      do:
        lossy(
          st,
          "file_id",
          "provider file ids cannot be used across formats",
          &drop_blocks(&1, fn b -> file_id?(b) end)
        ),
      else: {:ok, st}
  end

  # kind => {its parameter matrix flag, its catalog capability}
  @input_parts %{
    audio: {:audio_input, "audio"},
    video: {:video_input, "video"},
    file: {:file_input, "pdf"}
  }

  @doc """
  Whether `target` takes `kind` (`:audio | :video | :file`) input parts when sent `format` (04 §25.5): the format
  has the part, the parameter matrix flag is on and the catalog row lists the capability (`audio`, `video`, `pdf`;
  unchecked when the model has no row). OpenRouter takes files for every model (it parses them itself).
  """
  @spec accepts?(:audio | :video | :file, atom(), target()) :: boolean()
  def accepts?(:file, _format, %{api_type: :openrouter}), do: true

  def accepts?(kind, format, target) do
    {flag, cap} = Map.fetch!(@input_parts, kind)
    flags = ParamMatrix.flags(target.api_type, target.upstream_model)
    caps = Map.get(target, :capabilities)

    (kind == :file or format in [:oa_chat, :gm_gen]) and Map.fetch!(flags, flag) and
      (caps == nil or cap in caps)
  end

  defp model_name(st), do: "#{st.target.slug}/#{st.target.upstream_model}"

  defp audio?(b), do: match?({:audio, _}, b)

  defp audio(st) do
    no_audio = not accepts?(:audio, st.to, st.target)

    if no_audio and any_block?(st.ir, &audio?/1),
      do:
        lossy(
          st,
          "audio_input",
          "audio input is not supported",
          &drop_blocks(&1, fn b -> audio?(b) end)
        ),
      else: {:ok, st}
  end

  defp video?(b), do: match?({:video, _}, b)

  defp video(st) do
    if any_block?(st.ir, &video?/1) and not accepts?(:video, st.to, st.target),
      do:
        lossy(
          st,
          "video_input",
          "video input is not supported by #{model_name(st)}",
          &drop_blocks(&1, fn b -> video?(b) end)
        ),
      else: {:ok, st}
  end

  defp document?(b), do: match?({:document, _, _}, b)

  @doc "Whether `req` decodes and carries a base64 document (what the file-parser fallback parses, 04 §25.5)."
  @spec documents?(map()) :: boolean()
  def documents?(req) do
    case decode(req) do
      {:ok, ir, _} -> any_block?(ir, &match?({:document, %{data: _}, _}, &1))
      _ -> false
    end
  end

  defp documents(st) do
    if any_block?(st.ir, &document?/1) and not accepts?(:file, st.to, st.target),
      do:
        lossy(
          st,
          "file_input",
          ~s(file input is not supported by #{model_name(st)}; add plugins: [{"id": "file-parser"}] ) <>
            "to send its text",
          &drop_blocks(&1, fn b -> document?(b) end)
        ),
      else: {:ok, st}
  end

  defp drop_blocks(st, pred), do: %{st | ir: map_blocks(st.ir, &keep_unless(&1, pred))}
  defp keep_unless(b, pred), do: if(pred.(b), do: [], else: [b])

  defp server_tools(st) do
    {keep, foreign} = Enum.split_with(st.ir.server_tools, fn {f, _} -> f == st.to end)

    if foreign == [],
      do: {:ok, st},
      else:
        lossy(
          st,
          "server_tools",
          "built-in / server tools only work with their own provider format",
          fn st ->
            %{st | ir: %{st.ir | server_tools: keep}}
          end
        )
  end

  defp candidates(%{from: same, to: same} = st), do: {:ok, st}

  defp candidates(st) do
    if is_integer(st.ir.n) and st.ir.n > 1,
      do: lossy(st, "n", "n > 1 is only supported natively", &%{&1 | ir: %{&1.ir | n: nil}}),
      else: {:ok, %{st | ir: %{st.ir | n: nil}}}
  end

  defp json_object(%{to: :an_msg, ir: %{response_format: :json_object}} = st),
    do:
      lossy(st, "json_object", "JSON mode without a schema is not supported", fn st ->
        %{st | ir: %{st.ir | response_format: nil}}
      end)

  defp json_object(st), do: {:ok, st}

  defp detail(%{to: to} = st) when to in [:oa_chat, :oa_resp], do: {:ok, st}

  defp detail(st) do
    if any_block?(st.ir, &match?({:image, %{detail: d}, _} when is_binary(d), &1)) do
      ir =
        map_blocks(st.ir, fn
          {:image, src, c} -> [{:image, Map.delete(src, :detail), c}]
          b -> [b]
        end)

      {:ok, warn(%{st | ir: ir}, "detail_dropped")}
    else
      {:ok, st}
    end
  end

  defp parallel(%{to: :gm_gen, ir: %{parallel_tools: p}} = st) when is_boolean(p),
    do: {:ok, warn(%{st | ir: %{st.ir | parallel_tools: nil}}, "parallel_tool_calls_ignored")}

  defp parallel(st), do: {:ok, st}

  defp mid_system(st) do
    merge = st.to == :gm_gen or (st.to == :an_msg and not st.flags.mid_conversation_system)

    if merge and Enum.any?(st.ir.messages, &(&1.role == :system)) do
      {sys, rest} = Enum.split_with(st.ir.messages, &(&1.role == :system))
      ir = %{st.ir | system: st.ir.system ++ Enum.flat_map(sys, & &1.content), messages: rest}
      {:ok, warn(%{st | ir: ir}, "system_merged")}
    else
      {:ok, st}
    end
  end

  # Gemini takes no URLs for images/documents/audio and OpenAI Chat none for documents/audio: Ket fetches and
  # inlines (§5.3, §25.5); OpenRouter takes document URLs, video URLs go as they are
  defp inline_urls(%{to: to} = st) when to in [:gm_gen, :oa_chat] do
    kinds =
      cond do
        to == :gm_gen -> [:image, :document, :audio]
        st.target.api_type == :openrouter -> [:audio]
        true -> [:document, :audio]
      end

    fetch? = &url_block?(&1, kinds)

    cond do
      # OpenAI-compatible servers (vLLM) fetch video_url themselves: only web schemes and data URLs pass through Ket
      to == :oa_chat and any_block?(st.ir, &local_video?/1) ->
        {:error, Error.new(:invalid_input, "video URLs must be http(s) or base64 data URLs")}

      any_block?(st.ir, fetch?) ->
        inline_all(st, fetch?)

      true ->
        {:ok, st}
    end
  end

  defp inline_urls(st), do: {:ok, st}

  defp local_video?({:video, %{url: url}}) when is_binary(url),
    do: not String.starts_with?(String.downcase(url), ["https://", "http://"])

  defp local_video?(_b), do: false

  defp url_block?({k, %{url: url}, _}, kinds) when is_binary(url), do: k in kinds
  defp url_block?({:audio, %{url: url}}, kinds) when is_binary(url), do: :audio in kinds
  defp url_block?(_b, _kinds), do: false

  defp inline_all(st, fetch?) do
    urls =
      for b <- all_blocks(st.ir),
          fetch?.(b),
          {kind, url} = block_url(b),
          IR.data_url(url) == nil,
          do: {url, kind}

    urls = Enum.uniq_by(urls, &elem(&1, 0))

    if length(urls) > @fetch_urls,
      do: IR.fail!(:invalid_input, "at most #{@fetch_urls} media URLs can be inlined per request")

    fetched = fetch_all(urls, System.monotonic_time(:millisecond) + @fetch_ms, @fetch_total, %{})
    {:ok, %{st | ir: map_blocks(st.ir, &if(fetch?.(&1), do: [inline(&1, fetched)], else: [&1]))}}
  catch
    {:ket_translate, e} -> {:error, e}
  end

  defp inline({kind, %{url: url} = src, cache}, fetched) do
    data = IR.data_url(url) || Map.fetch!(fetched, url)
    {kind, src |> Map.delete(:url) |> Map.merge(data), cache}
  end

  defp inline({:audio, %{url: url} = src}, fetched) do
    data = IR.data_url(url) || Map.fetch!(fetched, url)
    src = src |> Map.delete(:url) |> Map.merge(data)
    {:audio, Map.put(src, :format, IR.audio_format(src.mime))}
  end

  defp block_url({kind, %{url: url}, _}), do: {kind, url}
  defp block_url({:audio, %{url: url}}), do: {:audio, url}

  defp fetch_all([], _deadline, _budget, acc), do: acc

  defp fetch_all([{url, kind} | rest], deadline, budget, acc) do
    ms = deadline - System.monotonic_time(:millisecond)
    if ms <= 0, do: IR.fail!(:invalid_input, "inlining the request's media URLs took too long")
    %{data: d} = data = fetch(url, kind, ms, min(@fetch_max, budget))
    fetch_all(rest, deadline, budget - div(byte_size(d) * 3, 4), Map.put(acc, url, data))
  end

  # public addresses only: `allow_hosts` exempts provider hosts, not URLs a (possibly untrusted) caller picks;
  # `media_allow_hosts` is its own list (tests, an internal media server)
  defp fetch(url, kind, ms, max_body) do
    opts = [
      timeout: min(ms, 15_000),
      max_body: max_body,
      overflow: :error,
      allow_hosts: Keyword.get(Application.get_env(:ket, Ket.AI, []), :media_allow_hosts, [])
    ]

    case Ket.Egress.request("GET", url, [], "", opts) do
      {:ok, %{status: 200, headers: headers, body: body}} ->
        %{data: Base.encode64(body), mime: mime(List.keyfind(headers, "content-type", 0), kind)}

      {:error, :too_large} ->
        IR.fail!(
          :payload_too_large,
          "the media at #{url} is over the inline cap (20 MB per file, 40 MB per request)"
        )

      _ ->
        IR.fail!(:invalid_input, "could not fetch #{url} to inline it for the provider")
    end
  end

  defp mime({_, v}, _kind), do: v |> String.split(";") |> hd() |> String.trim()
  defp mime(nil, :image), do: "image/png"
  defp mime(nil, :audio), do: "audio/wav"
  defp mime(nil, _kind), do: "application/pdf"

  # explicit cache markers go only where they mean something: Anthropic, and OpenRouter (which forwards them);
  # OpenAI and Gemini cache prefixes implicitly (04 §8.3; Gemini cachedContents are #77's)
  defp cache_markers(%{to: :an_msg} = st), do: {:ok, st}
  defp cache_markers(%{to: :oa_chat, target: %{api_type: :openrouter}} = st), do: {:ok, st}

  defp cache_markers(st) do
    ir =
      map_blocks(st.ir, fn
        {:text, t, _} -> [{:text, t, nil}]
        {:image, s, _} -> [{:image, s, nil}]
        {:document, s, _} -> [{:document, s, nil}]
        b -> [b]
      end)

    tools = Enum.map(ir.tools, &Map.put(&1, :cache, nil))
    {:ok, %{st | ir: %{ir | tools: tools, cache: %{ir.cache | auto: nil}}}}
  end

  # --- the parameter matrix ---------------------------------------------------------------------------------------

  @egress_sampling %{
    oa_resp: [:temperature, :top_p, :top_logprobs],
    an_msg: [:temperature, :top_p, :top_k, :stop]
  }

  defp sampling(st) do
    allowed =
      case Map.fetch(@egress_sampling, st.to) do
        {:ok, list} -> Enum.filter(list, &(&1 in st.flags.sampling))
        :error -> st.flags.sampling
      end

    unsupported = st.ir.sampling |> Map.keys() |> Enum.reject(&(&1 in allowed)) |> Enum.sort()
    strict = st.mode == :strict_params or st.ir.require_parameters

    cond do
      unsupported == [] ->
        {:ok, %{st | ir: %{st.ir | require_parameters: st.ir.require_parameters or strict}}}

      strict ->
        {:error,
         Error.new(
           :unsupported_feature,
           "#{Enum.join(unsupported, ", ")} not supported by #{st.target.upstream_model} on #{st.target.slug} " <>
             "(strict-params / provider.require_parameters)"
         )}

      true ->
        ir = %{st.ir | sampling: Map.drop(st.ir.sampling, unsupported)}
        {:ok, Enum.reduce(unsupported, %{st | ir: ir}, &dropped(&2, Atom.to_string(&1)))}
    end
  end

  defp reasoning(st) do
    r = st.ir.reasoning
    adjusted = effort(st, r.effort)

    # strict-params: an effort the model does not list is the client's 400, not a silent clamp
    if st.mode == :strict_params and length(adjusted.notes.clamped) > length(st.notes.clamped),
      do:
        {:error,
         ParamMatrix.effort_error(r.effort, st.flags.effort_levels, st.target.upstream_model)},
      else: budget(adjusted, adjusted.ir.reasoning.max_tokens)
  end

  defp set_reasoning(st, fields),
    do: %{st | ir: %{st.ir | reasoning: Map.merge(st.ir.reasoning, fields)}}

  defp effort(st, nil), do: st

  defp effort(st, :none) do
    levels = st.flags.effort_levels

    cond do
      :none in levels ->
        st

      st.flags.thinking_required and levels != [] ->
        low = levels |> Enum.reject(&(&1 == :none)) |> hd()
        st |> set_reasoning(%{effort: low}) |> clamped("reasoning_effort=#{low}")

      st.flags.thinking_required and st.flags.budget_tokens ->
        st
        |> set_reasoning(%{effort: nil, max_tokens: ParamMatrix.budget(:minimal)})
        |> clamped("reasoning_effort=minimal")

      levels == [] and not st.flags.budget_tokens ->
        set_reasoning(st, %{effort: nil})

      true ->
        st
    end
  end

  defp effort(st, e) do
    levels = Enum.reject(st.flags.effort_levels, &(&1 == :none))

    cond do
      levels != [] ->
        c = ParamMatrix.clamp_effort(e, levels)
        st = set_reasoning(st, %{effort: c})
        if c == e, do: st, else: clamped(st, "reasoning_effort=#{c}")

      st.flags.budget_tokens and st.to != :oa_resp ->
        tokens = st.ir.reasoning.max_tokens || ParamMatrix.budget(e)
        set_reasoning(st, %{effort: nil, max_tokens: tokens})

      true ->
        st |> set_reasoning(%{effort: nil}) |> dropped("reasoning_effort")
    end
  end

  defp budget(st, nil), do: {:ok, st}
  # the Responses API takes efforts only
  defp budget(%{flags: %{budget_tokens: true}, to: to} = st, _n) when to != :oa_resp,
    do: {:ok, st}

  defp budget(st, n) do
    levels = Enum.reject(st.flags.effort_levels, &(&1 == :none))

    if levels == [] do
      {:ok, st |> set_reasoning(%{max_tokens: nil}) |> dropped("reasoning.max_tokens")}
    else
      e =
        ParamMatrix.clamp_effort(
          st.ir.reasoning.effort || ParamMatrix.effort_for_budget(n),
          levels
        )

      {:ok,
       st |> set_reasoning(%{effort: e, max_tokens: nil}) |> clamped("reasoning.max_tokens=#{e}")}
    end
  end

  defp forced_tool_choice(%{flags: %{forced_tool_choice: false}, ir: %{tool_choice: c}} = st)
       when c == :required or (is_tuple(c) and elem(c, 0) == :tool) do
    if st.mode == :lenient do
      tools = Enum.map(st.ir.tools, &%{&1 | strict: true})
      {:ok, clamped(%{st | ir: %{st.ir | tool_choice: :auto, tools: tools}}, "tool_choice=auto")}
    else
      {:error,
       Error.new(
         :unsupported_feature,
         "#{st.target.upstream_model} rejects a forced tool_choice; send ket-translation: lenient to use auto"
       )}
    end
  end

  defp forced_tool_choice(st), do: {:ok, st}

  # --- responses ----------------------------------------------------------------------------------------------------

  @doc "A non-streamed upstream body of `egress` as `ingress`'s body."
  @spec response(atom(), atom(), binary()) :: {:ok, iodata()} | {:error, Error.t()}
  def response(egress, ingress, raw) do
    case Usage.decode(raw) do
      %{} = body ->
        try do
          {:ok, :json.encode(codec(ingress).encode_response(codec(egress).decode_response(body)))}
        rescue
          _e in @malformed ->
            {:error, Error.new(:upstream_error, "the provider's response cannot be translated")}
        catch
          # the provider already answered (and billed): a shape Ket cannot map is an upstream error, not the client's
          {:ket_translate, e} ->
            {:error,
             Error.new(
               :upstream_error,
               "the provider's response cannot be translated: " <> e.message
             )}
        end

      _ ->
        {:error, Error.new(:upstream_error, "the provider's response is not JSON")}
    end
  end

  @doc """
  An upstream error body of `egress` (status `status`) in `ingress`'s envelope (§2.4), keeping the provider's
  message and status.
  """
  @spec error(atom(), atom(), pos_integer(), binary(), String.t()) :: iodata()
  def error(egress, ingress, status, raw, rid) do
    msg =
      case Usage.decode(raw) do
        %{"error" => %{"message" => m}} when is_binary(m) -> m
        %{"error" => m} when is_binary(m) -> m
        %{"message" => m} when is_binary(m) -> m
        _ -> "status #{status}"
      end

    e = %{Error.new(:upstream_error, "provider (#{egress}): " <> msg) | status: status}
    Formats.error(ingress, e, rid)
  end
end
