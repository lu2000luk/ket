defmodule Ket.Messaging.AudienceLists.Xlsx do
  @moduledoc """
  A minimal XLSX reader for audience lists (22 §4.2), over OTP `:zip` (the writer is `Ket.Exports.Xlsx`): the cell
  text of one worksheet, row by row. Shared strings (plain or rich text runs), inline strings, formula string
  results, booleans and numbers (their stored text) are read; styles, dates and formulas are not evaluated, so a
  date cell yields its serial number. A cell's place comes from its `r` reference, so empty cells keep the column
  positions. The sheet is picked by its 1-based position in the workbook (`workbook.xml` and its relationships).

  Limits: the archive's parts are read only when each is at most #{div(512 * 1_048_576, 1_048_576)} MiB unpacked
  (a zip bomb stops at the listing); at most 16 384 columns.
  """
  @max_part 512 * 1_048_576
  @max_cols 16_384

  @doc "The rows of sheet `n` as `{row_number, [cell_text]}`: `{:ok, list}` or `{:error, message}`."
  @spec rows(binary(), pos_integer()) ::
          {:ok, [{pos_integer(), [String.t()]}]} | {:error, String.t()}
  def rows(bytes, n \\ 1) when is_binary(bytes) do
    with {:ok, sizes} <- listing(bytes),
         {:ok, path} <- sheet_path(bytes, sizes, n),
         {:ok, shared} <- shared(bytes, sizes),
         {:ok, xml} <- part(bytes, sizes, path) do
      {:ok, parse_rows(xml, shared)}
    end
  end

  defp listing(bytes) do
    case :zip.list_dir(bytes) do
      {:ok, [_comment | files]} ->
        sizes =
          for {:zip_file, name, info, _, _, _} <- files,
              into: %{},
              do: {to_string(name), elem(info, 1)}

        {:ok, sizes}

      _ ->
        {:error, "not a readable XLSX file"}
    end
  end

  # the unpacked size of every part is checked against @max_part from the zip directory before it is extracted
  # sobelow_skip ["DOS.Zip"]
  defp part(bytes, sizes, name) do
    case sizes[name] do
      nil ->
        {:error, "the XLSX file has no #{name}"}

      size when size > @max_part ->
        {:error, "#{name} is larger than #{div(@max_part, 1_048_576)} MiB unpacked"}

      _ ->
        case :zip.unzip(bytes, [:memory, {:file_list, [String.to_charlist(name)]}]) do
          {:ok, [{_, data}]} -> {:ok, data}
          _ -> {:error, "#{name} cannot be read"}
        end
    end
  end

  defp sheet_path(bytes, sizes, n) do
    with {:ok, wb} <- part(bytes, sizes, "xl/workbook.xml") do
      rels =
        case part(bytes, sizes, "xl/_rels/workbook.xml.rels") do
          {:ok, xml} -> relationships(xml)
          _ -> %{}
        end

      sheets = Regex.scan(~r/<(?:\w+:)?sheet\b[^>]*>/, wb) |> Enum.map(&hd/1)

      case Enum.at(sheets, n - 1) do
        nil -> {:error, "the workbook has no sheet #{n}"}
        tag -> {:ok, target(tag, rels, n)}
      end
    end
  end

  defp relationships(xml) do
    for [tag] <- Regex.scan(~r/<(?:\w+:)?Relationship\b[^>]*>/, xml),
        id = attr(tag, "Id"),
        t = attr(tag, "Target"),
        id && t,
        into: %{},
        do: {id, t}
  end

  defp target(tag, rels, n) do
    rid = attr(tag, "r:id") || attr(tag, "id")

    case rels[rid] do
      "/" <> abs -> abs
      rel when is_binary(rel) -> "xl/" <> rel
      nil -> "xl/worksheets/sheet#{n}.xml"
    end
  end

  defp attr(tag, name) do
    case Regex.run(~r/\s#{Regex.escape(name)}="([^"]*)"/, tag) do
      [_, v] -> unescape(v)
      _ -> nil
    end
  end

  defp shared(bytes, sizes) when is_map_key(sizes, "xl/sharedStrings.xml") do
    with {:ok, xml} <- part(bytes, sizes, "xl/sharedStrings.xml") do
      items =
        Regex.scan(~r/<si>(.*?)<\/si>/s, xml, capture: :all_but_first)
        |> Enum.map(fn [si] -> texts(si) end)

      {:ok, List.to_tuple(items)}
    end
  end

  defp shared(_bytes, _sizes), do: {:ok, {}}

  # the text runs of a string item (`<t>` directly or inside `<r>` runs), phonetic runs (`<rPh>`) left out
  defp texts(xml) do
    xml
    |> then(&Regex.replace(~r/<rPh\b.*?<\/rPh>/s, &1, ""))
    |> then(&Regex.scan(~r/<t(?:\s[^>]*)?>(.*?)<\/t>|<t(?:\s[^>]*)?\/>/s, &1))
    |> Enum.map_join(fn
      [_, t] -> unescape(t)
      _ -> ""
    end)
  end

  defp parse_rows(xml, shared) do
    Regex.scan(~r/<row\b([^>]*?)(?:\/>|>(.*?)<\/row>)/s, xml)
    |> Enum.with_index(1)
    |> Enum.map(fn {m, i} ->
      attrs = Enum.at(m, 1)
      body = Enum.at(m, 2) || ""

      n =
        with r when is_binary(r) <- attr(" " <> attrs, "r"),
             {v, ""} <- Integer.parse(r),
             do: v,
             else: (_ -> i)

      {n, cells(body, shared)}
    end)
  end

  defp cells(body, shared) do
    Regex.scan(~r/<c\b([^>]*?)(?:\/>|>(.*?)<\/c>)/s, body)
    |> Enum.reduce({%{}, 0}, fn m, {acc, next} ->
      tag = " " <> Enum.at(m, 1)
      inner = Enum.at(m, 2) || ""
      col = col_index(attr(tag, "r")) || next
      {Map.put(acc, col, value(attr(tag, "t"), inner, shared)), col + 1}
    end)
    |> then(fn {acc, _} -> positioned(acc) end)
  end

  # cells by column index, the gaps as ""
  defp positioned(acc) when map_size(acc) == 0, do: []

  defp positioned(acc),
    do: for(i <- 0..min(Enum.max(Map.keys(acc)), @max_cols - 1), do: Map.get(acc, i, ""))

  defp value("s", inner, shared) do
    with [_, v] <- Regex.run(~r/<v>(.*?)<\/v>/s, inner),
         {i, ""} <- Integer.parse(String.trim(v)),
         true <- i < tuple_size(shared) do
      elem(shared, i)
    else
      _ -> ""
    end
  end

  defp value("inlineStr", inner, _shared), do: texts(inner)
  defp value("b", inner, _), do: if(v(inner) == "1", do: "TRUE", else: "FALSE")
  defp value(_t, inner, _shared), do: v(inner)

  defp v(inner) do
    case Regex.run(~r/<v>(.*?)<\/v>/s, inner) do
      [_, v] -> unescape(v)
      _ -> ""
    end
  end

  # "AB12" -> 27 (0-based)
  defp col_index(nil), do: nil

  defp col_index(ref) do
    case Regex.run(~r/\A([A-Z]{1,3})\d*\z/, ref) do
      [_, letters] ->
        letters
        |> String.to_charlist()
        |> Enum.reduce(0, fn c, acc -> acc * 26 + (c - ?A + 1) end)
        |> Kernel.-(1)

      _ ->
        nil
    end
  end

  defp unescape(s) do
    Regex.replace(~r/&(amp|lt|gt|quot|apos|#\d+|#x[0-9A-Fa-f]+);/, s, fn
      _, "amp" -> "&"
      _, "lt" -> "<"
      _, "gt" -> ">"
      _, "quot" -> "\""
      _, "apos" -> "'"
      _, "#x" <> hex -> codepoint(String.to_integer(hex, 16))
      _, "#" <> dec -> codepoint(String.to_integer(dec))
    end)
  end

  defp codepoint(n) when n in 0..0x10FFFF and n not in 0xD800..0xDFFF, do: <<n::utf8>>
  defp codepoint(_), do: ""
end
