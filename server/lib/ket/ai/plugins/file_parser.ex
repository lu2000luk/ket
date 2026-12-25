defmodule Ket.AI.Plugins.FileParser do
  @moduledoc """
  The `file-parser` plugin (04 §25.2): document parts (base64 or data URL) become text for targets without native
  file input. Engines:

    * `native`: the document is sent as is (the default when the target reads files: Anthropic, Gemini,
      OpenRouter, or a catalog row with the `pdf` capability);
    * `pdf-text` (the default otherwise): `Ket.Native.pdf_text/3` (lopdf) on the first `max_pages` pages, at most
      512 KB of text; `text/*` documents are decoded as UTF-8;
    * `ocr`: the document is sent to `model` (a vision model or alias of this environment, through
      `Ket.AI.Plugins.Call`) with a transcription prompt; its usage is added to the request's.

  Parsed text is cached by the file's sha256 and the engine (`ai_file_parse_cache`, `Ket.AI.FileParse`; the OCR
  engine keys on its model) for 7 days (`Ket.AI.Jobs.FileParsePrune`). Documents by URL or provider file id are
  left as they are. A PDF that does not parse is `400 invalid_input` (`details.reason = "file_unparseable"`).
  """
  import Ecto.Query

  alias Ket.AI.{FileParse, IR}
  alias Ket.AI.Plugins
  alias Ket.AI.Plugins.Call
  alias Ket.{Error, Repo}

  @engines %{"native" => :native, "pdf-text" => :pdf_text, "ocr" => :ocr}
  @max_text 512 * 1024
  @ttl_s 7 * 86_400
  @ocr_prompt "Transcribe all the text of this document, in reading order. Answer with the text only."

  @doc false
  def options(p) do
    o = option_values(p)

    with :ok <- check(o.engine != :bad, "file-parser: engine is native, pdf-text or ocr"),
         :ok <-
           check(
             is_integer(o.max_pages) and o.max_pages in 1..500,
             "file-parser: max_pages is an integer from 1 to 500"
           ),
         :ok <- check(model_name?(o.model), "file-parser: model is a model or alias name"),
         :ok <-
           check(
             o.engine != :ocr or o.model != nil,
             "file-parser: the ocr engine needs model (a vision model or alias)"
           ),
         do: {:ok, o}
  end

  defp option_values(p) do
    engine = (is_map(p["pdf"]) && p["pdf"]["engine"]) || p["engine"]

    %{
      engine: engine && Map.get(@engines, engine, :bad),
      max_pages: p["max_pages"] || 100,
      model: p["model"]
    }
  end

  defp check(true, _msg), do: :ok
  defp check(false, msg), do: Plugins.invalid(msg)

  defp model_name?(nil), do: true
  defp model_name?(m), do: is_binary(m) and byte_size(m) <= 256

  @doc "The options with the engine decided for the target in `info` (`{:ok, nil}` without the plugin)."
  @spec engine(map() | nil, map()) :: {:ok, map() | nil}
  def engine(nil, _info), do: {:ok, nil}
  def engine(%{engine: e} = o, _info) when e != nil, do: {:ok, o}

  def engine(o, info) do
    native? =
      info.api_type in [:anthropic, :google, :openrouter] or "pdf" in (info.capabilities || [])

    {:ok, %{o | engine: if(native?, do: :native, else: :pdf_text)}}
  end

  @doc "Replaces the IR's parseable documents with their text: `{:ok, ir, parsed_count, ocr_usage}`."
  @spec run(IR.Request.t(), map(), map()) ::
          {:ok, IR.Request.t(), non_neg_integer(), map() | nil} | {:error, Error.t()}
  def run(ir, o, info) do
    st = %{n: 0, usage: nil}

    {system, st} = blocks(ir.system, o, info, st)

    {messages, st} =
      Enum.map_reduce(ir.messages, st, fn m, st ->
        {content, st} = blocks(m.content, o, info, st)
        {%{m | content: content}, st}
      end)

    {:ok, %{ir | system: system, messages: messages}, st.n, st.usage}
  catch
    {:file_parser, %Error{} = e} -> {:error, e}
  end

  defp blocks(list, o, info, st) do
    Enum.map_reduce(list, st, fn
      {:document, %{data: data} = src, cache}, st when is_binary(data) ->
        case parse(src, o, info) do
          nil ->
            {{:document, src, cache}, st}

          {text, usage} ->
            {{:text, label(src) <> text, cache}, %{st | n: st.n + 1, usage: add(st.usage, usage)}}
        end

      {:tool_result, id, name, inner, err}, st ->
        {inner, st} = blocks(inner, o, info, st)
        {{:tool_result, id, name, inner, err}, st}

      b, st ->
        {b, st}
    end)
  end

  defp label(%{filename: f}) when is_binary(f) and f != "", do: "[#{f}]\n"
  defp label(_), do: ""

  defp parse(src, o, info) do
    mime = src[:mime] || "application/pdf"

    case Base.decode64(src.data, ignore: :whitespace) do
      {:ok, bytes} ->
        parse_bytes(bytes, mime, o, info)

      :error ->
        throw({:file_parser, Error.new(:invalid_input, "a document's base64 data is malformed")})
    end
  end

  defp parse_bytes(bytes, mime, o, info) do
    cond do
      String.starts_with?(mime, "text/") -> {text_doc(bytes), nil}
      mime == "application/pdf" and o.engine == :pdf_text -> {pdf_text(bytes, o.max_pages), nil}
      mime == "application/pdf" and o.engine == :ocr -> ocr(bytes, mime, o, info)
      true -> nil
    end
  end

  defp text_doc(bytes) do
    t = if String.valid?(bytes), do: bytes, else: :unicode.characters_to_binary(bytes, :latin1)
    cut(t)
  end

  defp cut(t) when byte_size(t) <= @max_text, do: t
  defp cut(t), do: valid_prefix(binary_part(t, 0, @max_text))

  # a cut inside a UTF-8 sequence drops its leading bytes
  defp valid_prefix(b) do
    if b == "" or String.valid?(b), do: b, else: valid_prefix(binary_part(b, 0, byte_size(b) - 1))
  end

  @doc "The text of a PDF (cached by sha256): the first `max_pages` pages, at most 512 KB."
  @spec pdf_text(binary(), pos_integer()) :: String.t()
  def pdf_text(bytes, max_pages) do
    cached(bytes, "pdf-text:#{max_pages}", fn ->
      case native_pdf_text(bytes, max_pages) do
        {:ok, text, _pages, _read, _truncated} ->
          text

        {:error, _} ->
          throw(
            {:file_parser,
             Error.new(:invalid_input, "a PDF document could not be parsed", %{
               reason: "file_unparseable"
             })}
          )
      end
    end)
  end

  @doc """
  The text of a PDF without the cache, for a file that must not be kept (22 §17): `cut` is `:pages` when it has more
  than `max_pages`, `:text` when it has more than `max_bytes` of text, else nil.
  """
  @spec extract(binary(), pos_integer(), pos_integer()) ::
          {:ok, String.t(), :pages | :text | nil} | {:error, Error.t()}
  def extract(bytes, max_pages, max_bytes) do
    case native_pdf_text(bytes, max_pages, max_bytes) do
      {:ok, text, pages, _read, truncated} ->
        {:ok, text, cut_by(pages > max_pages, truncated)}

      {:error, _} ->
        {:error,
         Error.new(
           :invalid_input,
           "the PDF could not be read: it is damaged or password-protected; export it again",
           %{reason: "file_unparseable"}
         )}
    end
  end

  defp cut_by(true, _truncated), do: :pages
  defp cut_by(_, true), do: :text
  defp cut_by(_, _), do: nil

  # a NIF panic (lopdf on a hostile file) is raised as an ErlangError: that file is unparseable, not a 500.
  # shortcut: no inflate-size or time bound inside lopdf; move the parse to a bounded Port if bombs become an issue
  defp native_pdf_text(bytes, max_pages, max_bytes \\ @max_text) do
    Ket.Native.pdf_text(bytes, max_pages, max_bytes)
  rescue
    _ -> {:error, :panic}
  end

  defp ocr(bytes, mime, o, info) do
    # per environment: the same alias names different models in other projects and environments
    key = "ocr:#{info.env_id}:" <> o.model

    case lookup(sha(bytes), key) do
      {:ok, text} ->
        {text, nil}

      :miss ->
        ir = %IR.Request{
          messages: [
            %{
              role: :user,
              content: [
                {:document, %{data: Base.encode64(bytes), mime: mime}, nil},
                {:text, @ocr_prompt, nil}
              ]
            }
          ]
        }

        case Call.complete(info.snap, o.model, info.key_kind, ir) do
          {:ok, text, usage} ->
            text = cut(text)
            store(sha(bytes), key, text)
            {text, usage}

          {:error, %Error{} = e} ->
            throw({:file_parser, %{e | message: "file-parser ocr (#{o.model}): " <> e.message}})
        end
    end
  end

  defp add(nil, u), do: u
  defp add(u, nil), do: u

  defp add(a, b),
    do: Map.merge(a, b, fn _k, x, y -> if is_number(x) and is_number(y), do: x + y, else: x end)

  # --- cache ----------------------------------------------------------------------------------------------------

  defp sha(bytes), do: :crypto.hash(:sha256, bytes)

  defp cached(bytes, engine, fun) do
    h = sha(bytes)

    case lookup(h, engine) do
      {:ok, text} ->
        text

      :miss ->
        text = fun.()
        store(h, engine, text)
        text
    end
  end

  defp lookup(h, engine) do
    since = DateTime.add(DateTime.utc_now(), -@ttl_s, :second)

    case Repo.one(
           from(c in FileParse,
             where: c.sha256 == ^h and c.engine == ^engine and c.inserted_at > ^since,
             select: c.text
           )
         ) do
      nil -> :miss
      text -> {:ok, text}
    end
  end

  # a cache write that loses a race (or fails) costs a re-parse, never the request
  defp store(h, engine, text) do
    Repo.insert(
      %FileParse{sha256: h, engine: engine, text: text, inserted_at: DateTime.utc_now()},
      on_conflict: {:replace, [:text, :inserted_at]},
      conflict_target: [:sha256, :engine]
    )

    :ok
  rescue
    _ -> :ok
  end

  @doc "Deletes cache rows older than 7 days (`Ket.AI.Jobs.FileParsePrune`); the count deleted."
  @spec prune() :: non_neg_integer()
  def prune do
    since = DateTime.add(DateTime.utc_now(), -@ttl_s, :second)
    {n, _} = Repo.delete_all(from(c in FileParse, where: c.inserted_at <= ^since))
    n
  end
end
