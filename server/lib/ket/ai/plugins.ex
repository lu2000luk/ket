defmodule Ket.AI.Plugins do
  @moduledoc """
  Request plugins (04 §25.2, OpenRouter shape): the chat body field `plugins: [{id, ...}]`, read from OpenAI Chat,
  OpenAI Responses and Anthropic Messages bodies (Gemini bodies are not decoded) and removed before the body goes
  upstream. Ids:

    * `web` (`Ket.AI.Plugins.Web`): `max_results` (1–20, default 5), `search_prompt`, `engine` (`native`, a search
      provider slug or kind, or unset: native when the target supports it, else the project's first usable search
      provider), `web_search_options.search_context_size` (`low | medium | high`).
    * `file-parser` (`Ket.AI.Plugins.FileParser`): `pdf.engine` (or `engine`) `native | pdf-text | ocr`,
      `max_pages` (1–500, default 100), `model` (the vision model or alias `ocr` uses).
    * `response-healing` (`Ket.AI.Plugins.Healing`): `retry` (0–3, default 1) re-asks after an unrepairable answer.

  Every plugin takes `enabled: false` (ignored then). An unknown id or a malformed option is `400 invalid_input`
  (`details.reason = "invalid_plugin"`).

  `prepare/3` runs before the upstream call: it picks the web engine, runs an external search and the file parser
  (both edit the request through the IR, `Ket.AI.IR`) and reads the response format healing checks. `respond/4`
  runs on a whole client body: citations as `url_citation` annotations in the client's shape, then healing (which
  can ask the proxy to re-ask). Streams (`tap_feed/2`, `stream_events/2`) get the final `ket.citations` and
  `ket.healing` SSE events after the upstream end.
  """
  alias Ket.AI.{IR, Translate}
  alias Ket.AI.Plugins.{FileParser, Healing, Web}
  alias Ket.Error

  @ids %{"web" => :web, "file-parser" => :file_parser, "response-healing" => :healing}
  @tap_max 1_048_576

  @type t :: %{
          web: map() | nil,
          file_parser: map() | nil,
          healing: map() | nil,
          raw: %{atom() => map()},
          ids: [String.t()]
        }

  @doc "The plugin ids Ket implements."
  def ids, do: Map.keys(@ids)

  # --- parse --------------------------------------------------------------------------------------------------------

  @doc """
  Reads and removes `plugins` from a decoded chat body: `{:ok, plugins | nil, body}` or `invalid_input`. A body
  that is not a map (Gemini) is returned unchanged.
  """
  @spec parse(map() | nil) :: {:ok, t() | nil, map() | nil} | {:error, Error.t()}
  def parse(%{"plugins" => list} = body) when is_list(list) do
    body = Map.delete(body, "plugins")

    if length(list) > 10 do
      invalid("plugins takes at most 10 entries")
    else
      list
      |> Enum.reduce_while({:ok, %{web: nil, file_parser: nil, healing: nil, raw: %{}}}, fn p,
                                                                                            {:ok,
                                                                                             acc} ->
        case plugin(p) do
          {:ok, nil} ->
            {:cont, {:ok, acc}}

          {:ok, {key, opts}} ->
            {:cont, {:ok, acc |> Map.put(key, opts) |> put_in([:raw, key], p)}}

          {:error, _} = e ->
            {:halt, e}
        end
      end)
      |> case do
        {:ok, %{raw: raw}} when map_size(raw) == 0 ->
          {:ok, nil, body}

        {:ok, acc} ->
          {:ok,
           Map.put(
             acc,
             :ids,
             for({id, k} <- @ids, Map.has_key?(acc.raw, k), do: id) |> Enum.sort()
           ), body}

        e ->
          e
      end
    end
  end

  def parse(%{"plugins" => :null} = body), do: {:ok, nil, Map.delete(body, "plugins")}
  def parse(%{"plugins" => _}), do: invalid("plugins must be a list of {id, ...} objects")
  def parse(body), do: {:ok, nil, body}

  defp plugin(%{"enabled" => false}), do: {:ok, nil}

  defp plugin(%{"id" => id} = p) when is_binary(id) do
    # JSON null options are absent ones
    p = Map.reject(p, fn {_, v} -> v == :null end)

    case Map.fetch(@ids, id) do
      {:ok, :web} ->
        with {:ok, o} <- Web.options(p), do: {:ok, {:web, o}}

      {:ok, :file_parser} ->
        with {:ok, o} <- FileParser.options(p), do: {:ok, {:file_parser, o}}

      {:ok, :healing} ->
        with {:ok, o} <- Healing.options(p), do: {:ok, {:healing, o}}

      :error ->
        invalid("unknown plugin #{inspect(String.slice(id, 0, 64))} (#{Enum.join(ids(), ", ")})")
    end
  end

  defp plugin(_), do: invalid("every plugins entry is an object with an id")

  @doc """
  `plugins` with the file-parser on its default `pdf-text` engine when the request has none: the lenient fallback for
  targets without file input (04 §25.5, `Ket.AI.Translate.accepts?/3`).
  """
  @spec with_file_parser(t() | nil) :: t()
  def with_file_parser(nil),
    do: with_file_parser(%{web: nil, file_parser: nil, healing: nil, raw: %{}, ids: []})

  def with_file_parser(%{file_parser: nil} = pl),
    do: %{
      pl
      | file_parser: %{engine: :pdf_text, max_pages: 100, model: nil},
        ids: Enum.sort(["file-parser" | pl.ids])
    }

  def with_file_parser(pl), do: pl

  @doc false
  def invalid(msg), do: {:error, Error.new(:invalid_input, msg, %{reason: "invalid_plugin"})}

  # --- before the upstream call -------------------------------------------------------------------------------------

  @doc """
  Prepares a request's plugins. `info`: `api_type`, `egress` (the chat format the target is sent), `ingress`,
  `upstream_model`, `capabilities` (the catalog row's), `search` (compiled search providers), `snap`, `key_kind`.

  Returns the run: `ir` (the edited IR when a plugin changed the request, else nil), `native_web` (true when the
  target searches itself), `sources` (external results), `healing` (`%{retry, format}` or nil), `forward` (the raw
  plugins an OpenRouter target gets), `usage` (the OCR calls' usage) and `meta` (telemetry: `plugins`,
  `web_engine`, `search_requests`, `search_cost_micros`, `files_parsed`).
  """
  @spec prepare(t(), map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def prepare(pl, req, info) do
    run = %{
      ir: nil,
      base_ir: nil,
      web_opts: pl.web,
      native_web: false,
      sources: nil,
      healing: nil,
      forward: [],
      usage: nil,
      meta: %{
        plugins: pl.ids,
        web_engine: nil,
        search_requests: 0,
        search_cost_micros: 0,
        files_parsed: 0
      }
    }

    with {:ok, web} <- Web.engine(pl.web, info),
         {:ok, fp} <- FileParser.engine(pl.file_parser, info),
         {:ok, run} <- decode(run, req, web, fp, pl.healing),
         {:ok, run} <- run_files(run, fp, info),
         {:ok, run} <- run_web(run, web, pl, info) do
      # the request is re-encoded from the IR only when a plugin really changed it
      edited? = run.meta.files_parsed > 0 or match?([_ | _], run.sources)

      {:ok,
       %{
         run
         | forward: forward(pl, web, fp, info),
           ir: if(edited?, do: run.ir),
           base_ir: if(edited?, do: run.ir, else: run.base_ir)
       }}
    end
  end

  # the IR is decoded only when a plugin needs it
  defp decode(run, req, web, fp, healing) do
    need? = match?({:external, _}, web) or (fp != nil and fp.engine != :native) or healing != nil

    if need? do
      with {:ok, ir, _warns} <- Translate.decode(req) do
        healing = healing && Healing.setup(healing, ir.response_format)
        edit? = match?({:external, _}, web) or (fp != nil and fp.engine != :native)
        {:ok, %{run | ir: if(edit?, do: ir), base_ir: ir, healing: healing}}
      end
    else
      {:ok, run}
    end
  end

  defp run_files(run, nil, _info), do: {:ok, run}
  defp run_files(run, %{engine: :native}, _info), do: {:ok, run}

  defp run_files(run, fp, info) do
    with {:ok, ir, n, usage} <- FileParser.run(run.ir, fp, info),
         do: {:ok, %{run | ir: ir, usage: usage, meta: %{run.meta | files_parsed: n}}}
  end

  defp run_web(run, nil, _pl, _info), do: {:ok, run}

  defp run_web(run, :native, _pl, _info),
    do: {:ok, %{run | native_web: true, meta: %{run.meta | web_engine: "native"}}}

  defp run_web(run, {:external, sp}, pl, info) do
    meta = %{run.meta | web_engine: "#{sp.kind}:#{sp.slug}"}

    # the request as the client sent it: parsed file text never becomes the query
    case Web.query_text(run.base_ir) do
      "" ->
        {:ok, %{run | sources: [], meta: meta}}

      q ->
        with {:ok, results} <- search(sp, q, pl.web.max_results, info.key_kind) do
          ir = Web.inject(run.ir, results, pl.web.search_prompt)

          {:ok,
           %{
             run
             | ir: ir,
               sources: results,
               meta: %{meta | search_requests: 1, search_cost_micros: sp.price_micros}
           }}
        end
    end
  end

  # a public key's caller is an untrusted end user: no provider status or egress detail in its error
  defp search(sp, q, max, key_kind) do
    case Ket.AI.Search.query(sp, q, max) do
      {:error, %Error{} = e} when key_kind == :pk ->
        {:error, %{e | message: "the web search failed", details: %{}}}

      other ->
        other
    end
  end

  # OpenRouter runs its own plugins: the native web search and the native file parser are forwarded to it
  defp forward(pl, web, fp, %{api_type: :openrouter}) do
    [
      if(web == :native, do: pl.raw[:web]),
      if(fp != nil and fp.engine == :native, do: pl.raw[:file_parser])
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp forward(_pl, _web, _fp, _info), do: []

  @doc """
  The upstream body with what native plugins add: the target's own web search tool (`Ket.AI.Plugins.Web.native/4`)
  and the plugins forwarded to OpenRouter.
  """
  @spec upstream_body(map() | nil, map(), map()) :: map() | nil
  def upstream_body(body, run, info) when is_map(body) do
    body =
      if run.native_web,
        do: Web.native(body, info.api_type, info.egress, run.web_opts),
        else: body

    case run.forward do
      [] -> body
      fs -> Map.update(body, "plugins", fs, fn existing -> List.wrap(existing) ++ fs end)
    end
  end

  def upstream_body(body, _run, _info), do: body

  # --- whole responses ------------------------------------------------------------------------------------------------

  @doc """
  Post-processes a whole client body (`ingress` shape; `raw` the upstream bytes in `egress`): citations, then
  healing. `{:ok, body, %{healed}}`, or `{:reask, ir}` when healing failed and a retry is left (the proxy sends
  `ir` to the same target).
  """
  @spec respond(map(), atom(), atom(), binary(), iodata()) ::
          {:ok, iodata(), map()} | {:reask, IR.Request.t()}
  def respond(run, ingress, egress, raw, out) do
    case Ket.AI.Usage.decode(IO.iodata_to_binary(out)) do
      %{} = body ->
        body = cite(run, ingress, egress, raw, body)

        case heal(run, ingress, body) do
          {:ok, body, healed} -> {:ok, :json.encode(body), %{healed: healed}}
          {:reask, _} = r -> r
        end

      _ ->
        {:ok, out, %{healed: false}}
    end
  end

  defp cite(%{sources: [_ | _] = sources}, ingress, _egress, _raw, body),
    do: Web.attach(ingress, body, Web.cites(Web.text(ingress, body), sources))

  # a native search translated across formats: the provider's own citations, in the client's shape
  defp cite(%{native_web: true}, ingress, egress, raw, body) when ingress != egress do
    case Ket.AI.Usage.decode(raw) do
      %{} = up ->
        case Web.extract(egress, up) do
          [] -> body
          cites -> Web.attach(ingress, body, cites)
        end

      _ ->
        body
    end
  end

  defp cite(_run, _ingress, _egress, _raw, body), do: body

  defp heal(%{healing: nil}, _ingress, body), do: {:ok, body, false}

  defp heal(%{healing: h} = run, ingress, body) do
    text = Web.text(ingress, body)

    case if(text == "", do: {:ok, ""}, else: Healing.heal(text, h.format)) do
      {:ok, ^text} ->
        {:ok, body, false}

      {:ok, fixed} ->
        {:ok, Web.put_text(ingress, body, fixed), true}

      {:error, why} ->
        if h.retry > 0 and run.base_ir != nil,
          do: {:reask, Healing.reask(run.base_ir, text, why)},
          else: {:ok, body, false}
    end
  end

  # --- streams --------------------------------------------------------------------------------------------------------

  @doc "Whether a stream needs `tap_feed/2` (external citations or healing)."
  @spec tap?(map() | nil) :: boolean()
  def tap?(nil), do: false
  def tap?(run), do: match?([_ | _], run.sources) or run.healing != nil

  @doc "A text tap over the upstream SSE of `format` (the egress codec's stream decoder)."
  @spec tap_new(atom()) :: map()
  def tap_new(format),
    do: %{
      codec: Translate.codec(format),
      dec: Translate.codec(format).decoder(),
      tail: "",
      event: nil,
      data: [],
      text: [],
      size: 0,
      overflow: false
    }

  @doc "Feeds upstream bytes to the tap."
  @spec tap_feed(map(), binary()) :: map()
  def tap_feed(t, bin) do
    lines = :binary.split(t.tail <> bin, "\n", [:global])
    {lines, [tail]} = Enum.split(lines, -1)
    # an over-long line is not an event the codecs decode; drop it
    tail = if byte_size(tail) > @tap_max, do: "", else: tail
    Enum.reduce(lines, %{t | tail: tail}, &line/2)
  end

  defp line(l, t) do
    case String.trim_trailing(l, "\r") do
      "" -> dispatch(t)
      "event:" <> name -> %{t | event: String.trim(name)}
      "data:" <> d -> %{t | data: [String.trim_leading(d, " ") | t.data]}
      _ -> t
    end
  end

  defp dispatch(%{data: []} = t), do: %{t | event: nil}

  defp dispatch(t) do
    data = t.data |> Enum.reverse() |> Enum.join("\n")
    parsed = if data == "[DONE]", do: :done, else: Ket.AI.Usage.decode(data)

    {evs, dec} =
      try do
        t.codec.decode_event(t.event, parsed, t.dec)
      rescue
        _ -> {[], t.dec}
      end

    texts = for {:text, s} <- evs, is_binary(s), do: s
    size = t.size + Enum.reduce(texts, 0, &(byte_size(&1) + &2))

    if size > @tap_max,
      do: %{t | dec: dec, data: [], event: nil, overflow: true},
      else: %{t | dec: dec, data: [], event: nil, text: [t.text | texts], size: size}
  end

  @doc """
  The SSE events written after a tapped stream's end: `event: ket.citations` (`{annotations}`, the normalized
  `url_citation` objects) and `event: ket.healing` (`{healed, valid, object, error}`). Returns `{iodata, healed?}`.
  """
  @spec stream_events(map(), map()) :: {iodata(), boolean()}
  def stream_events(run, t) do
    # a last event without its trailing blank line still counts
    t = t |> then(&line(&1.tail, %{&1 | tail: ""})) |> dispatch()
    text = IO.iodata_to_binary(t.text)
    overflow = t.overflow

    cites =
      case run.sources do
        [_ | _] = s ->
          ev("ket.citations", %{"annotations" => Enum.map(Web.cites(text, s), &Web.flat/1)})

        _ ->
          []
      end

    {healing, healed} =
      case run.healing do
        nil ->
          {[], false}

        # no answer text (tool calls only), as on a whole body: nothing to heal
        _h when text == "" and not overflow ->
          {[], false}

        # the tap kept only a prefix: repairing it would invent an object
        _h when overflow ->
          {ev("ket.healing", %{
             "healed" => false,
             "valid" => false,
             "error" => "the answer is too long to heal"
           }), false}

        h ->
          case Healing.heal(text, h.format) do
            {:ok, fixed} ->
              # the repaired object, as JSON text (`:json` null stays null)
              {ev("ket.healing", %{
                 "healed" => fixed != text,
                 "valid" => true,
                 "object" => Ket.AI.Usage.decode(fixed)
               }), fixed != text}

            {:error, why} ->
              {ev("ket.healing", %{"healed" => false, "valid" => false, "error" => why}), false}
          end
      end

    {[cites, healing], healed}
  end

  defp ev(name, data), do: ["event: ", name, "\ndata: ", :json.encode(data), "\n\n"]
end
