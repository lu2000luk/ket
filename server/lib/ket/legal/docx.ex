defmodule Ket.Legal.Docx do
  @moduledoc """
  The text of a Word document (22 §17), read from the zip in memory: paragraphs, tabs, table rows (cells joined with
  ` | `) and the redline in it. Tracked insertions read as `{+text+}`, deletions as `[-text-]`, a moved passage as
  both, a comment as `[comment: text]` where it is anchored, so a reader sees what the counterparty changed (ECMA-376
  Part 1 §17.13.5: `w:ins`, `w:del` with `w:delText`, `w:moveFrom`, `w:moveTo`). A footnote or endnote reads as
  `[footnote: text]` or `[endnote: text]` at its reference. `clean/1` reads marked text as if every change were
  accepted, `original/1` as if none were.

  Headers, footers, automatic numbers, diagrams and inserted files are not in the text: `warnings` says which of them
  the file has. The file comes from outside, so sizes in it are not believed: the parts read may inflate to `limit`
  bytes together, and the XML is walked once, tag by tag.
  """
  @inserted ~w(ins moveTo)
  @deleted ~w(del moveFrom)
  @notes %{
    "word/comments.xml" => "comment",
    "word/footnotes.xml" => "footnote",
    "word/endnotes.xml" => "endnote"
  }
  @references %{
    "commentReference" => "comment",
    "footnoteReference" => "footnote",
    "endnoteReference" => "endnote"
  }
  # Word writes some dozens of parts; the directory of a hostile zip holds half a million
  @max_entries 5_000

  @doc """
  The text of a DOCX: `{:ok, %{text, revisions, warnings}}` (`revisions`: tracked changes; `warnings`: what the file
  has that is not in the text), `{:error, :too_large}` when it unpacks to more than `limit` bytes, or
  `{:error, message}`.
  """
  @spec text(binary(), pos_integer()) ::
          {:ok, %{text: String.t(), revisions: non_neg_integer(), warnings: [String.t()]}}
          | {:error, :too_large | String.t()}
  def text(bytes, limit) when is_binary(bytes) do
    with {:ok, entries} <- listing(bytes),
         {:ok, parts} <- parts(bytes, entries, limit) do
      {xml, parts} = Map.pop!(parts, "word/document.xml")
      {notes, margins} = Map.split(parts, Map.keys(@notes))
      notes = Enum.map(notes, fn {name, xml} -> notes(xml, @notes[name]) end)
      st = walk(xml, state(notes |> Enum.map(& &1.notes) |> Enum.reduce(%{}, &Map.merge/2)))

      {:ok,
       %{
         text: finish(st.out),
         revisions: Enum.sum_by([st | notes], & &1.revisions),
         warnings: warnings(xml, margins, entries)
       }}
    end
  end

  @doc "Marked text with every tracked change accepted."
  @spec clean(String.t()) :: String.t()
  def clean(text), do: text |> drop("[-", "-]") |> unmark()

  @doc "Marked text with every tracked change rejected."
  @spec original(String.t()) :: String.t()
  def original(text), do: text |> drop("{+", "+}") |> unmark()

  # linear also when nothing is closed, unlike a lazy regex
  defp drop(text, open, close), do: text |> drop([], open, close) |> IO.iodata_to_binary()

  defp drop(text, acc, open, close) do
    with [head, rest] <- :binary.split(text, open),
         [_, tail] <- :binary.split(rest, close) do
      drop(tail, [acc | head], open, close)
    else
      _ -> [acc | text]
    end
  end

  defp unmark(text) do
    text
    |> drop("[comment: ", "]")
    |> String.replace(["{+", "+}", "[-", "-]"], "")
  end

  # --- the archive --------------------------------------------------------------------------------------------------

  # name => {offset of the entry, its compressed size}
  defp listing(bytes) do
    with true <- length(:binary.matches(bytes, "PK\x01\x02")) <= @max_entries,
         {:ok, [_comment | files]} <- :zip.list_dir(bytes) do
      {:ok,
       for(
         {:zip_file, name, _info, _comment, offset, size} <- files,
         into: %{},
         do: {to_string(name), {offset, size}}
       )}
    else
      _ -> {:error, "the file is not a readable DOCX: save it again as .docx or export it as PDF"}
    end
  end

  # the parts that hold text, within `limit` bytes together
  defp parts(_bytes, entries, _limit) when not is_map_key(entries, "word/document.xml"),
    do: {:error, "the file has no word/document.xml: it is not a Word document"}

  defp parts(bytes, entries, limit) do
    names =
      for {name, _} <- entries,
          name == "word/document.xml" or is_map_key(@notes, name) or margin?(name),
          do: name

    names
    |> Enum.reduce_while({:ok, %{}, limit}, fn name, {:ok, parts, left} ->
      case part(bytes, name, entries[name], left) do
        {:ok, xml} -> {:cont, {:ok, Map.put(parts, name, xml), left - byte_size(xml)}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> then(&with {:ok, parts, _left} <- &1, do: {:ok, parts})
  end

  defp margin?(name), do: name =~ ~r"\Aword/(header|footer)\d*\.xml\z"

  defp part(bytes, name, {offset, size}, left) do
    with <<_::binary-size(^offset), "PK", 3, 4, _::binary-4, method::little-16, _::binary-16,
           n::little-16, x::little-16, _::binary-size(n), _::binary-size(x),
           data::binary-size(^size), _::binary>> <- bytes,
         {:ok, xml} <- unpack(method, data, left) do
      if String.valid?(xml), do: {:ok, xml}, else: {:error, "#{name} is not UTF-8"}
    else
      {:error, :too_large} = e -> e
      _ -> {:error, "#{name} cannot be read: the file is damaged"}
    end
  end

  defp unpack(0, data, left),
    do: if(byte_size(data) > left, do: {:error, :too_large}, else: {:ok, data})

  defp unpack(8, data, left) do
    z = :zlib.open()

    try do
      # raw deflate, as zip stores it
      :ok = :zlib.inflateInit(z, -15)
      inflate(z, :zlib.safeInflate(z, data), [], left)
    catch
      :error, _ -> {:error, :damaged}
    after
      :zlib.close(z)
    end
  end

  defp unpack(_method, _data, _left), do: {:error, :damaged}

  defp inflate(z, {status, out}, acc, left) do
    left = left - IO.iodata_length(out)

    cond do
      left < 0 -> {:error, :too_large}
      status == :continue -> inflate(z, :zlib.safeInflate(z, []), [acc | out], left)
      true -> {:ok, IO.iodata_to_binary([acc | out])}
    end
  end

  # --- what is not in the text --------------------------------------------------------------------------------------

  defp warnings(xml, margins, entries) do
    margins =
      for {_, xml} <- margins,
          text = xml |> walk(state(%{})) |> Map.fetch!(:out) |> finish(),
          text != "",
          uniq: true,
          do: inspect(String.slice(text, 0, 200))

    embedded? =
      String.contains?(xml, ":altChunk ") or
        Enum.any?(entries, fn {name, _} ->
          name =~ ~r"\Aword/(diagrams/data|charts/chart|embeddings/)"
        end)

    Enum.reject(
      [
        margins != [] &&
          "headers and footers are not part of the text that was read: " <>
            Enum.join(margins, ", "),
        is_map_key(entries, "word/numbering.xml") &&
          "automatic clause numbers are not part of the text that was read: compare the numbering yourself",
        embedded? && "diagrams, charts or inserted files in the document were not read"
      ],
      &(&1 == false)
    )
  end

  # --- the text -----------------------------------------------------------------------------------------------------

  # `refs`: `{"footnote", id} => text`; `notes`: the same map while a part with notes is read, else nil
  defp state(refs) do
    %{
      out: [],
      text?: false,
      cell?: false,
      # inside mc:Fallback: a text box is stored twice, the fallback repeats it
      skip: 0,
      revisions: 0,
      refs: refs,
      notes: nil,
      note: nil
    }
  end

  defp notes(xml, kind), do: walk(xml, %{state(%{}) | notes: %{}, note: {kind, nil}})

  # `<!-- -->` and CDATA may hold a ">"
  defp walk(xml, st) do
    case :binary.split(xml, "<") do
      [text, "![CDATA[" <> rest] ->
        {cdata, rest} = until(rest, "]]>")
        walk(rest, text |> unescape() |> chars(st) |> then(&chars(cdata, &1)))

      [text, "!--" <> rest] ->
        {_, rest} = until(rest, "-->")
        walk(rest, text |> unescape() |> chars(st))

      [text, rest] ->
        {tag, rest} = until(rest, ">")
        walk(rest, tag |> tag(text |> unescape() |> chars(st)))

      [text] ->
        text |> unescape() |> chars(st)
    end
  end

  defp until(xml, mark) do
    case :binary.split(xml, mark) do
      [head, rest] -> {head, rest}
      [head] -> {head, ""}
    end
  end

  defp chars(text, %{text?: true, skip: 0} = st), do: put(st, text)
  defp chars(_text, st), do: st

  defp tag("/" <> tag, st), do: element(name(tag), "/", false, tag, st)
  defp tag(tag, st), do: element(name(tag), "", String.ends_with?(tag, "/"), tag, st)

  # without the namespace prefix, which a file may choose
  defp name(tag) do
    [name | _] = :binary.split(tag, [" ", "/", "\t", "\n", "\r"])
    name |> :binary.split(":") |> List.last()
  end

  defp finish(out) do
    out
    |> Enum.reverse()
    |> IO.iodata_to_binary()
    # Word splits one change into many runs
    |> String.replace(["+}{+", "-][-"], "")
    # the lookbehind keeps a long run of spaces linear
    |> String.replace(~r/(?<![ \t])[ \t]+\n/, "\n")
    |> String.replace(~r/\n{3,}/, "\n\n")
    |> String.trim()
  end

  defp element("Fallback", "", false, _, st), do: %{st | skip: st.skip + 1}
  defp element("Fallback", "/", _, _, st), do: %{st | skip: max(st.skip - 1, 0)}
  defp element(_, _, _, _, %{skip: n} = st) when n > 0, do: st

  # a note starts and ends with its own text
  defp element(kind, "", false, tag, %{notes: %{}, note: {kind, _}} = st),
    do: %{st | out: [], note: {kind, attr(tag, "id")}}

  defp element(kind, "/", _, _, %{notes: %{} = notes, note: {kind, _} = note} = st),
    do: %{st | out: [], notes: Map.put(notes, note, finish(st.out))}

  defp element(n, "", empty?, _, st) when n in ["t", "delText"], do: %{st | text?: not empty?}
  defp element(n, "/", _, _, st) when n in ["t", "delText"], do: %{st | text?: false}
  # an empty `<w:ins/>` or `<w:del/>` marks a paragraph mark or a table row, not text
  defp element(n, "", false, _, st) when n in @inserted,
    do: %{put(st, "{+") | revisions: st.revisions + 1}

  defp element(n, "", false, _, st) when n in @deleted,
    do: %{put(st, "[-") | revisions: st.revisions + 1}

  defp element(n, "/", _, _, st) when n in @inserted, do: put(st, "+}")
  defp element(n, "/", _, _, st) when n in @deleted, do: put(st, "-]")
  defp element("p", "/", _, _, %{cell?: true} = st), do: put(st, " ")
  defp element("p", "/", _, _, st), do: put(st, "\n\n")
  defp element("tc", "", false, _, st), do: %{st | cell?: true}
  defp element("tc", "/", _, _, st), do: put(%{st | cell?: false}, "| ")
  defp element("tr", "/", _, _, st), do: put(st, "\n")
  defp element("tab", "", _, _, st), do: put(st, " ")
  defp element(n, "", _, _, st) when n in ["br", "cr"], do: put(st, "\n")

  # each note is read once: a file that repeats a reference would multiply its text
  defp element(n, "", _, tag, st) when is_map_key(@references, n) do
    kind = @references[n]

    case Map.pop(st.refs, {kind, attr(tag, "id")}) do
      {text, refs} when text not in [nil, ""] ->
        put(%{st | refs: refs}, "[#{kind}: #{note(kind, text)}]")

      _ ->
        st
    end
  end

  defp element(_, _, _, _, st), do: st

  # `unmark/1` drops a comment up to its first "]"
  defp note("comment", text), do: String.replace(text, ~r/\s*\n\s*|\]/, " ")
  defp note(_, text), do: text

  defp put(st, text), do: %{st | out: [text | st.out]}

  defp attr(tag, name) do
    case Regex.run(~r/[\s:]#{name}\s*=\s*["']([^"']*)["']/, tag) do
      [_, v] -> v
      _ -> nil
    end
  end

  @entities %{"amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'"}

  defp unescape(text) do
    Regex.replace(~r/&(?:(amp|lt|gt|quot|apos)|#(\d{1,7})|#x([0-9a-fA-F]{1,6}));/, text, fn
      _, name, "", "" -> @entities[name]
      _, "", dec, "" -> char(dec, 10)
      _, "", "", hex -> char(hex, 16)
    end)
  end

  defp char(digits, base) do
    case String.to_integer(digits, base) do
      n when n in 0x20..0xD7FF or n in 0xE000..0xFFFD or n in 0x10000..0x10FFFF -> <<n::utf8>>
      _ -> " "
    end
  end
end
