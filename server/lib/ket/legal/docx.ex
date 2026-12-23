defmodule Ket.Legal.Docx do
  @moduledoc """
  The text of a Word document (22 §17), over OTP `:zip`: paragraphs, tabs, table rows (cells joined with ` | `) and the
  redline in it. Tracked insertions read as `{+text+}`, deletions as `[-text-]`, a moved passage as both, a comment as
  `[comment: text]` where it is anchored, so a reader sees what the counterparty changed (ECMA-376 Part 1 §17.13.5:
  `w:ins`, `w:del` with `w:delText`, `w:moveFrom`, `w:moveTo`). `clean/1` reads marked text as if every change were
  accepted, `original/1` as if none were.

  Headers, footers, footnotes, images and automatic list numbers are left out. A part of the archive is read only when
  it is at most #{div(64 * 1_048_576, 1_048_576)} MiB unpacked.
  """
  @max_part 64 * 1_048_576
  @token ~r/<(\/?)(?:\w+:)?(p|t|delText|ins|del|moveFrom|moveTo|tab|br|cr|tc|tr|commentReference)(?=[\s\/>])([^>]*)>|<[^>]*>|[^<]+/
  @inserted ~w(ins moveTo)
  @deleted ~w(del moveFrom)

  @doc "The text of a DOCX: `{:ok, %{text, revisions}}` (`revisions`: tracked changes) or `{:error, message}`."
  @spec text(binary()) ::
          {:ok, %{text: String.t(), revisions: non_neg_integer()}} | {:error, String.t()}
  def text(bytes) when is_binary(bytes) do
    with {:ok, sizes} <- listing(bytes),
         {:ok, xml} <- part(bytes, sizes, "word/document.xml") do
      {:ok, read(xml, comments(bytes, sizes))}
    end
  end

  @doc "Marked text with every tracked change accepted."
  @spec clean(String.t()) :: String.t()
  def clean(text), do: text |> drop(~r/\[-.*?-\]/s) |> unmark()

  @doc "Marked text with every tracked change rejected."
  @spec original(String.t()) :: String.t()
  def original(text), do: text |> drop(~r/\{\+.*?\+\}/s) |> unmark()

  defp drop(text, marked), do: Regex.replace(marked, text, "")

  defp unmark(text) do
    text
    |> drop(~r/\[comment: [^\]]*\]/)
    |> String.replace(["{+", "+}", "[-", "-]"], "")
  end

  defp listing(bytes) do
    case :zip.list_dir(bytes) do
      {:ok, [_comment | files]} ->
        {:ok,
         for(
           {:zip_file, name, info, _, _, _} <- files,
           into: %{},
           do: {to_string(name), elem(info, 1)}
         )}

      _ ->
        {:error, "the file is not a readable DOCX: save it again as .docx or export it as PDF"}
    end
  end

  # the unpacked size is checked against @max_part from the zip directory before the part is extracted
  # sobelow_skip ["DOS.Zip"]
  defp part(bytes, sizes, name) do
    case sizes[name] do
      nil ->
        {:error, "the file has no #{name}: it is not a Word document"}

      size when size > @max_part ->
        {:error, "#{name} is over #{div(@max_part, 1_048_576)} MiB unpacked"}

      _ ->
        case :zip.unzip(bytes, [:memory, {:file_list, [String.to_charlist(name)]}]) do
          {:ok, [{_, data}]} -> utf8(data, name)
          _ -> {:error, "#{name} cannot be read: the file is damaged"}
        end
    end
  end

  defp utf8(data, name) do
    if String.valid?(data), do: {:ok, data}, else: {:error, "#{name} is not UTF-8"}
  end

  defp comments(bytes, sizes) do
    with true <- is_map_key(sizes, "word/comments.xml"),
         {:ok, xml} <- part(bytes, sizes, "word/comments.xml") do
      for [_, attrs, body] <-
            Regex.scan(~r/<(?:\w+:)?comment\s([^>]*)>(.*?)<\/(?:\w+:)?comment>/s, xml),
          id = attr(attrs, "id"),
          into: %{},
          do: {id, body |> read(%{}) |> Map.fetch!(:text) |> String.replace(~r/\s*\n\s*|\]/, " ")}
    else
      _ -> %{}
    end
  end

  defp read(xml, comments) do
    st = %{out: [], text?: false, cell?: false, revisions: 0, comments: comments}

    # a text box is stored twice: the fallback repeats it
    st =
      Regex.replace(~r/<mc:Fallback\b.*?<\/mc:Fallback>/s, xml, "")
      |> then(&Regex.scan(@token, &1))
      |> Enum.reduce(st, &token/2)

    text =
      st.out
      |> Enum.reverse()
      |> IO.iodata_to_binary()
      # Word splits one change into many runs
      |> String.replace(["+}{+", "-][-"], "")
      |> String.replace(~r/[ \t]+\n/, "\n")
      |> String.replace(~r/\n{3,}/, "\n\n")
      |> String.trim()

    %{text: text, revisions: st.revisions}
  end

  # `[all, "/" | "", name, attributes]` for the elements read, `[text]` or `[other tag]` else
  defp token([_, close, name, rest], st),
    do: element(name, close, String.ends_with?(rest, "/"), rest, st)

  defp token(["<" <> _], st), do: st
  defp token([text], %{text?: true} = st), do: put(st, unescape(text))
  defp token([_], st), do: st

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

  defp element("commentReference", "", _, attrs, st) do
    case st.comments[attr(attrs, "id")] do
      nil -> st
      text -> put(st, "[comment: #{text}]")
    end
  end

  defp element(_, _, _, _, st), do: st

  defp put(st, text), do: %{st | out: [text | st.out]}

  defp attr(attrs, name) do
    case Regex.run(~r/(?:\A|[\s:])#{name}="([^"]*)"/, attrs) do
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
