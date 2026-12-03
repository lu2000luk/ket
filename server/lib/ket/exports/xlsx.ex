defmodule Ket.Exports.Xlsx do
  @moduledoc """
  XLSX writer (15 §6.4), in-house over OTP `:zip` (`elixlsx` cannot embed images). A workbook is a list of sheets:

    * `{:table, name, columns, rows}`: typed cells from a shaped table (`columns` as the render worker gives them,
      `%{"name", "type"}`): numbers as numbers, `time` (epoch seconds) as date serials in the workbook zone with a
      date style, `ratio` (0..1) and `pct` (0..100) as percents, booleans, and text as inline strings, so nothing is
      ever a formula; a bold frozen header row, an autofilter and column widths from the first rows. At most
      #{1_000_000} data rows per sheet (Excel's limit is 1 048 576): the rest are dropped and the sheet is reported
      in `truncated`. Rows may be any enumerable (a stream): each sheet's XML is written to a temp file as it goes.
    * `{:image, name, png, {width, height}}`: the PNG anchored at A1 at its pixel size (the Chart sheet).
    * `{:pairs, name, [{label, value}]}`: two columns, labels bold (the Query sheet).

  Sheet names are cleaned of `[]:*?/\\`, cut to 31 characters and made unique. `opts`: `:zone` (time columns,
  default UTC), `:title`, `:creator` (core properties), `:now`, `:max_rows` (at most the default).
  """

  alias Ket.Error

  @max_rows 1_000_000
  @emu 9525
  @ns_main "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
  @ns_r "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
  @ns_pkg "http://schemas.openxmlformats.org/package/2006/relationships"
  @rel "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
  @ct "application/vnd.openxmlformats-officedocument"

  # cellXfs: 0 default, 1 bold header, 2 date and time, 3 percent
  @bold 1
  @date 2
  @percent 3

  @type sheet ::
          {:table, String.t(), [map() | String.t()], Enumerable.t()}
          | {:image, String.t(), binary(), {pos_integer(), pos_integer()}}
          | {:pairs, String.t(), [{String.t(), term()}]}

  @doc "The maximum data rows of a table sheet."
  def max_rows, do: @max_rows

  @doc """
  Writes the workbook of `sheets` to `path`. Returns `{:ok, %{rows: data rows written, truncated: [sheet names]}}`.
  """
  @spec write(Path.t(), [sheet()], keyword()) ::
          {:ok, %{rows: non_neg_integer(), truncated: [String.t()]}} | {:error, Error.t()}
  # dir is a random private dir under System.tmp_dir!/0; `path` is chosen by the calling export code, never input
  # sobelow_skip ["Traversal.FileModule"]
  def write(path, sheets, opts \\ []) when is_list(sheets) and sheets != [] do
    dir = Path.join(System.tmp_dir!(), "ket-xlsx-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir_p!(dir)

    try do
      sheets = Enum.zip(unique_names(Enum.map(sheets, &elem(&1, 1))), sheets)
      {parts, stats} = write_sheets(dir, sheets, opts)
      fixed = package(dir, Enum.map(sheets, &elem(&1, 0)), parts, opts)
      files = Enum.map(fixed ++ Enum.flat_map(parts, & &1.files), &String.to_charlist/1)

      case :zip.create(String.to_charlist(path), files, cwd: String.to_charlist(dir)) do
        {:ok, _} ->
          {:ok, stats}

        {:error, reason} ->
          {:error, Error.new(:internal, "xlsx write failed: #{inspect(reason)}")}
      end
    after
      File.rm_rf(dir)
    end
  end

  # ---- sheets ----

  defp write_sheets(dir, sheets, opts) do
    zone = Keyword.get(opts, :zone, "UTC")
    max_rows = min(Keyword.get(opts, :max_rows, @max_rows), @max_rows)

    sheets
    |> Enum.with_index(1)
    |> Enum.map_reduce(%{rows: 0, truncated: []}, fn {{name, sheet}, i}, acc ->
      part = write_sheet(dir, i, name, sheet, {zone, max_rows})

      acc = %{
        rows: acc.rows + Map.get(part, :rows, 0),
        truncated: if(part[:truncated], do: acc.truncated ++ [name], else: acc.truncated)
      }

      {Map.put(part, :index, i), acc}
    end)
  end

  # fixed part names under the writer's own random temp dir
  # sobelow_skip ["Traversal.FileModule"]
  defp write_sheet(dir, i, _name, {:table, _, columns, rows}, {zone, max_rows}) do
    types = Enum.map(columns, &col_type/1)
    names = Enum.map(columns, &col_name/1)
    letters = Enum.map(0..(max(length(columns), 1) - 1), &letter/1)

    # column widths from the first rows (`rows` is enumerated again below: a list or a re-runnable stream)
    sample = Enum.take(rows, 100)
    file = "xl/worksheets/sheet#{i}.xml"
    full = Path.join(dir, file)
    File.mkdir_p!(Path.dirname(full))

    {n, truncated} =
      File.open!(full, [:write, :binary, :delayed_write], fn io ->
        IO.binwrite(io, [
          ~s(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n),
          ~s(<worksheet xmlns="#{@ns_main}" xmlns:r="#{@ns_r}">),
          ~s(<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" ),
          ~s(activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>),
          cols(names, sample),
          "<sheetData>",
          row_xml(1, Enum.zip([letters, names, List.duplicate(nil, length(names))]), @bold, zone)
        ])

        {n, truncated} = write_rows(io, rows, {letters, types, zone}, max_rows)

        IO.binwrite(io, [
          "</sheetData>",
          ~s(<autoFilter ref="A1:#{List.last(letters)}#{n + 1}"/>),
          "</worksheet>"
        ])

        {n, truncated}
      end)

    %{
      files: [file],
      rows: n,
      truncated: truncated,
      filter: "$A$1:$#{List.last(letters)}$#{n + 1}"
    }
  end

  defp write_sheet(dir, i, _name, {:image, _, png, {w, h}}, _limits) when is_binary(png) do
    files = [
      {"xl/worksheets/sheet#{i}.xml",
       [
         ~s(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n),
         ~s(<worksheet xmlns="#{@ns_main}" xmlns:r="#{@ns_r}"><sheetData/>),
         ~s(<drawing r:id="rId1"/></worksheet>)
       ]},
      {"xl/worksheets/_rels/sheet#{i}.xml.rels",
       rels([{"rId1", "#{@rel}/drawing", "../drawings/drawing#{i}.xml"}])},
      {"xl/drawings/drawing#{i}.xml", drawing(w, h)},
      {"xl/drawings/_rels/drawing#{i}.xml.rels",
       rels([{"rId1", "#{@rel}/image", "../media/image#{i}.png"}])},
      {"xl/media/image#{i}.png", png}
    ]

    put_files(dir, files)
    %{files: Enum.map(files, &elem(&1, 0)), drawing: true}
  end

  defp write_sheet(dir, i, _name, {:pairs, _, pairs}, {zone, _max_rows}) do
    rows =
      pairs
      |> Enum.with_index(1)
      |> Enum.map(fn {{k, v}, r} ->
        [
          ~s(<row r="#{r}">),
          cell("A#{r}", to_string(k), nil, @bold, zone),
          cell("B#{r}", pair_value(v), nil, 0, zone),
          "</row>"
        ]
      end)

    file = "xl/worksheets/sheet#{i}.xml"

    put_files(dir, [
      {file,
       [
         ~s(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n),
         ~s(<worksheet xmlns="#{@ns_main}" xmlns:r="#{@ns_r}">),
         ~s(<cols><col min="1" max="1" width="24" customWidth="1"/>),
         ~s(<col min="2" max="2" width="80" customWidth="1"/></cols>),
         "<sheetData>",
         rows,
         "</sheetData></worksheet>"
       ]}
    ])

    %{files: [file]}
  end

  defp write_rows(io, rows, {letters, types, zone}, max_rows) do
    rows
    |> Stream.with_index(2)
    |> Enum.reduce_while({0, false}, fn
      _, {n, _} when n >= max_rows ->
        {:halt, {n, true}}

      {row, r}, {n, _} ->
        IO.binwrite(io, row_xml(r, Enum.zip([letters, row, types]), 0, zone))
        {:cont, {n + 1, false}}
    end)
  end

  defp pair_value(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp pair_value(v), do: Jason.encode!(v)

  defp row_xml(r, cells, style, zone) do
    [
      ~s(<row r="#{r}">),
      Enum.map(cells, fn {l, v, type} -> cell("#{l}#{r}", v, type, style, zone) end),
      "</row>"
    ]
  end

  defp cell(_ref, nil, _type, _style, _zone), do: []

  defp cell(ref, v, "time", _style, zone) when is_number(v),
    do: ~s(<c r="#{ref}" s="#{@date}"><v>#{serial(v, zone)}</v></c>)

  defp cell(ref, v, "ratio", _style, _zone) when is_number(v),
    do: ~s(<c r="#{ref}" s="#{@percent}"><v>#{num(v)}</v></c>)

  defp cell(ref, v, "pct", _style, _zone) when is_number(v),
    do: ~s(<c r="#{ref}" s="#{@percent}"><v>#{num(v / 100)}</v></c>)

  defp cell(ref, v, _type, style, _zone) when is_number(v),
    do: ~s(<c r="#{ref}"#{s(style)}><v>#{num(v)}</v></c>)

  defp cell(ref, v, _type, style, _zone) when is_boolean(v),
    do: ~s(<c r="#{ref}"#{s(style)} t="b"><v>#{if v, do: 1, else: 0}</v></c>)

  defp cell(ref, v, _type, style, _zone) when is_binary(v),
    do: [
      ~s(<c r="#{ref}"#{s(style)} t="inlineStr"><is><t xml:space="preserve">),
      esc(v),
      "</t></is></c>"
    ]

  defp cell(ref, v, type, style, zone), do: cell(ref, Jason.encode!(v), type, style, zone)

  defp s(0), do: ""
  defp s(style), do: ~s( s="#{style}")

  defp num(v) when is_integer(v), do: Integer.to_string(v)
  defp num(v) when is_float(v), do: :erlang.float_to_binary(v, [:short])

  # Excel serials count days from 1899-12-30 in local (zone-less) time: the wall clock of `zone`
  defp serial(ts, zone) do
    utc = DateTime.from_unix!(round(ts * 1000), :millisecond)

    offset =
      case DateTime.shift_zone(utc, zone) do
        {:ok, z} -> z.utc_offset + z.std_offset
        _ -> 0
      end

    num((ts + offset) / 86_400 + 25_569)
  end

  defp cols([], _), do: []

  defp cols(names, sample) do
    widths =
      names
      |> Enum.with_index()
      |> Enum.map(fn {n, i} ->
        longest =
          Enum.reduce(sample, String.length(to_string(n)), fn row, acc ->
            max(acc, row |> Enum.at(i) |> width())
          end)

        min(60, max(10, longest + 2))
      end)

    [
      "<cols>",
      widths
      |> Enum.with_index(1)
      |> Enum.map(fn {w, i} -> ~s(<col min="#{i}" max="#{i}" width="#{w}" customWidth="1"/>) end),
      "</cols>"
    ]
  end

  defp width(v) when is_binary(v), do: String.length(v)
  defp width(v) when is_number(v), do: 16
  defp width(_), do: 0

  defp drawing(w, h) do
    ~s(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n) <>
      ~s(<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" ) <>
      ~s(xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="#{@ns_r}">) <>
      ~s(<xdr:oneCellAnchor><xdr:from><xdr:col>0</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>0</xdr:row>) <>
      ~s(<xdr:rowOff>0</xdr:rowOff></xdr:from><xdr:ext cx="#{w * @emu}" cy="#{h * @emu}"/>) <>
      ~s(<xdr:pic><xdr:nvPicPr><xdr:cNvPr id="2" name="Chart"/><xdr:cNvPicPr/></xdr:nvPicPr>) <>
      ~s(<xdr:blipFill><a:blip r:embed="rId1"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill>) <>
      ~s(<xdr:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="#{w * @emu}" cy="#{h * @emu}"/></a:xfrm>) <>
      ~s(<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr></xdr:pic><xdr:clientData/>) <>
      ~s(</xdr:oneCellAnchor></xdr:wsDr>)
  end

  # ---- package parts ----

  defp package(dir, names, parts, opts) do
    n = length(names)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0) |> DateTime.truncate(:second)

    sheet_ct =
      Enum.map(1..n, fn i ->
        ~s(<Override PartName="/xl/worksheets/sheet#{i}.xml" ContentType="#{@ct}.spreadsheetml.worksheet+xml"/>)
      end)

    drawing_ct =
      for %{index: i, drawing: true} <- parts,
          do:
            ~s(<Override PartName="/xl/drawings/drawing#{i}.xml" ContentType="#{@ct}.drawing+xml"/>)

    defined =
      for {name, %{index: i, filter: ref}} <- Enum.zip(names, parts) do
        ~s(<definedName name="_xlnm._FilterDatabase" localSheetId="#{i - 1}" hidden="1">) <>
          esc("'" <> String.replace(name, "'", "''") <> "'!" <> ref) <> "</definedName>"
      end

    files = [
      {"[Content_Types].xml",
       [
         xml_head(),
         ~s(<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">),
         ~s(<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>),
         ~s(<Default Extension="xml" ContentType="application/xml"/>),
         ~s(<Default Extension="png" ContentType="image/png"/>),
         ~s(<Override PartName="/xl/workbook.xml" ContentType="#{@ct}.spreadsheetml.sheet.main+xml"/>),
         ~s(<Override PartName="/xl/styles.xml" ContentType="#{@ct}.spreadsheetml.styles+xml"/>),
         ~s(<Override PartName="/docProps/core.xml" ) <>
           ~s(ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>),
         ~s(<Override PartName="/docProps/app.xml" ContentType="#{@ct}.extended-properties+xml"/>),
         sheet_ct,
         drawing_ct,
         "</Types>"
       ]},
      {"_rels/.rels",
       rels([
         {"rId1", "#{@rel}/officeDocument", "xl/workbook.xml"},
         {"rId2",
          "http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties",
          "docProps/core.xml"},
         {"rId3", "#{@rel}/extended-properties", "docProps/app.xml"}
       ])},
      {"docProps/core.xml",
       [
         xml_head(),
         ~s(<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" ),
         ~s(xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" ),
         ~s(xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">),
         "<dc:title>",
         esc(to_string(opts[:title] || "")),
         "</dc:title><dc:creator>",
         esc(to_string(opts[:creator] || "Ket")),
         "</dc:creator>",
         ~s(<dcterms:created xsi:type="dcterms:W3CDTF">#{DateTime.to_iso8601(now)}</dcterms:created>),
         "</cp:coreProperties>"
       ]},
      {"docProps/app.xml",
       [
         xml_head(),
         ~s(<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">),
         "<Application>Ket</Application></Properties>"
       ]},
      {"xl/workbook.xml",
       [
         xml_head(),
         ~s(<workbook xmlns="#{@ns_main}" xmlns:r="#{@ns_r}"><sheets>),
         names
         |> Enum.with_index(1)
         |> Enum.map(fn {name, i} ->
           ~s(<sheet name="#{esc(name)}" sheetId="#{i}" r:id="rId#{i}"/>)
         end),
         "</sheets>",
         if(defined == [], do: [], else: ["<definedNames>", defined, "</definedNames>"]),
         "</workbook>"
       ]},
      {"xl/_rels/workbook.xml.rels",
       rels(
         Enum.map(1..n, &{"rId#{&1}", "#{@rel}/worksheet", "worksheets/sheet#{&1}.xml"}) ++
           [{"rId#{n + 1}", "#{@rel}/styles", "styles.xml"}]
       )},
      {"xl/styles.xml", styles()}
    ]

    put_files(dir, files)
    Enum.map(files, &elem(&1, 0))
  end

  defp styles do
    [
      xml_head(),
      ~s(<styleSheet xmlns="#{@ns_main}">),
      ~s(<numFmts count="1"><numFmt numFmtId="164" formatCode="yyyy-mm-dd hh:mm:ss"/></numFmts>),
      ~s(<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font>),
      ~s(<font><b/><sz val="11"/><name val="Calibri"/></font></fonts>),
      ~s(<fills count="2"><fill><patternFill patternType="none"/></fill>),
      ~s(<fill><patternFill patternType="gray125"/></fill></fills>),
      ~s(<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>),
      ~s(<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>),
      ~s(<cellXfs count="4"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>),
      ~s(<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>),
      ~s(<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>),
      ~s(<xf numFmtId="10" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs>),
      ~s(<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>),
      "</styleSheet>"
    ]
  end

  defp rels(list) do
    [
      xml_head(),
      ~s(<Relationships xmlns="#{@ns_pkg}">),
      Enum.map(list, fn {id, type, target} ->
        ~s(<Relationship Id="#{id}" Type="#{type}" Target="#{target}"/>)
      end),
      "</Relationships>"
    ]
  end

  defp xml_head, do: ~s(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n)

  # every path is one of this module's fixed part names under its own random temp dir
  # sobelow_skip ["Traversal.FileModule"]
  defp put_files(dir, files) do
    for {name, data} <- files do
      full = Path.join(dir, name)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, data)
    end
  end

  # ---- helpers ----

  defp col_name(%{"name" => n}), do: to_string(n)
  defp col_name(n), do: to_string(n)
  defp col_type(%{"type" => t}), do: t
  defp col_type(_), do: nil

  @doc "The column letters of a 0-based index (0 → A, 26 → AA)."
  def letter(i) when i < 26, do: <<?A + i>>
  def letter(i), do: letter(div(i, 26) - 1) <> <<?A + rem(i, 26)>>

  @doc "Sheet names Excel accepts: no `[]:*?/\\`, at most 31 characters, unique (case-insensitive), never empty."
  def unique_names(names) do
    {out, _} =
      Enum.map_reduce(names, MapSet.new(), fn name, seen ->
        base =
          name
          |> to_string()
          |> String.replace(~r/[\[\]:*?\/\\]/, " ")
          |> String.trim()
          |> String.trim("'")
          |> case do
            "" -> "Sheet"
            n -> n
          end

        pick = free(base, seen, 1)
        {pick, MapSet.put(seen, String.downcase(pick))}
      end)

    out
  end

  defp free(base, seen, n) do
    suffix = if n == 1, do: "", else: " (#{n})"
    name = String.slice(base, 0, 31 - String.length(suffix)) <> suffix
    if MapSet.member?(seen, String.downcase(name)), do: free(base, seen, n + 1), else: name
  end

  # XML text: escaped, characters XML 1.0 forbids dropped
  defp esc(v) do
    v
    |> String.replace(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x{FFFE}\x{FFFF}]/u, "")
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end
end
