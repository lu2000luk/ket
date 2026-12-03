defmodule Ket.Ops.Reports.Files do
  @moduledoc """
  The files of a report run (15 §6.8, #290), built from its frozen document, never re-querying: the run's deliveries
  (`Ket.Ops.Reports.Runner`) and `reports.export` use them.

    * `mask/2`: the PII rule of a run: PII-tagged breakdown labels of insight tiles become `[pii n]` (as
      `insights.export` masks); SQL tiles carry no property tags, so their rows are left out (the tile becomes a
      `pii_hidden` error, as shares hide SQL tiles, OD-26), and other column results mask the cells of columns named
      like a PII-tagged property.
    * `charts/2`: each tile's chart as SVG (the render worker, as `insights.export` draws it), at most 20.
    * `file/3`: `xlsx` (a sheet per tile with data plus Query), `zip` (one CSV per tile) or `svg` (the whole run as
      one image on the dashboard grid, at most 16 384 px tall).

  Tables come from the shared shaper (`Ket.Ops.Insights.Export.rows/2`): SQL tiles in Elixir, insight tiles through
  the render worker; a tile the shaper cannot read is named as failed in the Query sheet and drawn as its error.
  """

  alias Ket.Error
  alias Ket.Exports.{Csv, Grid, Xlsx}
  alias Ket.Ops.Insights.Export, as: InsightExport

  @types %{
    "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "svg" => "image/svg+xml",
    "zip" => "application/zip",
    "png" => "image/png",
    "pdf" => "application/pdf"
  }
  @width 1200
  @max_px 16_384
  @max_charts 20
  @chart {960, 400}

  @doc "The content type of a file extension."
  @spec content_type(String.t()) :: String.t()
  def content_type(ext), do: @types[ext] || "application/octet-stream"

  # ---- masking ----

  @doc """
  `doc` with its tiles masked for the PII-tagged property `keys` (nil or [] leaves it as is); a masked document
  carries `"masked" => true`.
  """
  @spec mask(map, [String.t()] | nil) :: map
  def mask(doc, keys) when keys in [nil, []], do: doc

  def mask(doc, keys) do
    doc
    |> Map.update("tiles", [], fn tiles -> Enum.map(tiles, &mask_tile(&1, keys)) end)
    |> Map.put("masked", true)
  end

  defp mask_tile(%{"kind" => "sql", "result" => _} = t, _keys) do
    t
    |> Map.delete("result")
    |> Map.put("error", %{"code" => "pii_hidden", "message" => "SQL rows cannot be PII-masked"})
  end

  defp mask_tile(%{"result" => %{"columns" => cols, "rows" => rows} = r} = t, keys)
       when is_list(cols) and is_list(rows) do
    idx = for {c, i} <- Enum.with_index(cols), is_map(c), c["name"] in keys, do: i

    if idx == [],
      do: t,
      else: Map.put(t, "result", Map.put(r, "rows", pii_rows(rows, idx)))
  end

  defp mask_tile(%{"result" => %{} = r, "breakdown_prop" => p} = t, keys) when is_binary(p) do
    spec = %{
      "mask" => keys,
      "source" => %{"type" => "ast", "query" => %{"breakdown" => %{"prop" => p}}}
    }

    Map.put(t, "result", InsightExport.mask(r, spec))
  end

  defp mask_tile(t, _keys), do: t

  # one `[pii n]` label per distinct value, so rows stay apart
  defp pii_rows(rows, idx) do
    {rows, _} = Enum.map_reduce(rows, %{}, &pii_row(&1, &2, idx))
    rows
  end

  defp pii_row(row, acc, idx) do
    row
    |> List.wrap()
    |> Enum.with_index()
    |> Enum.map_reduce(acc, fn {v, i}, acc ->
      if i in idx and not is_nil(v), do: label(v, acc), else: {v, acc}
    end)
  end

  defp label(v, acc) do
    case acc do
      %{^v => l} -> {l, acc}
      _ -> {"[pii #{map_size(acc) + 1}]", Map.put(acc, v, "[pii #{map_size(acc) + 1}]")}
    end
  end

  # ---- charts ----

  @doc """
  The chart of each tile with a result, as `%{title, name, data}` (SVG), in tile order, at most 20; a tile that
  draws no chart (a number, a table) or fails to draw is left out. `opts`: `:chart` (`fn spec, result ->
  {:ok, svg} | {:error, _} end`, default the render worker), `:theme`.
  """
  @spec charts(map, keyword) :: [map]
  def charts(doc, opts \\ []) do
    chart = opts[:chart] || (&InsightExport.chart/2)

    (doc["tiles"] || [])
    |> Enum.filter(&is_map(&1["result"]))
    |> Enum.reduce_while([], fn t, acc ->
      if length(acc) >= @max_charts,
        do: {:halt, acc},
        else: {:cont, drawn(chart, t, doc, opts, acc)}
    end)
    |> Enum.reverse()
  end

  defp drawn(chart, t, doc, opts, acc) do
    case chart.(spec(t, doc, opts, @chart), input(t)) do
      {:ok, svg} when is_binary(svg) ->
        [%{title: title(t), name: "chart-#{length(acc) + 1}.svg", data: svg} | acc]

      _ ->
        acc
    end
  end

  # ---- files ----

  @doc """
  The run as one file: `format` `xlsx`, `zip` (CSV per tile) or `svg`. `{:ok, %{body, rows, tiles}}`.
  `opts`: `:chart` (as `charts/2`), `:theme`, `:env_name`.
  """
  @spec file(map, String.t(), keyword) :: {:ok, map} | {:error, Error.t()}
  def file(doc, "xlsx", opts) do
    blocks = blocks(doc, opts, false)

    sheets =
      for(%{data: {:table, c, r, _}, title: ti} <- blocks, do: {:table, ti, c, r}) ++
        [{:pairs, "Query", pairs(doc, blocks, opts)}]

    with {:ok, body} <- workbook(sheets, zone: zone(doc), title: name(doc)),
         do: {:ok, %{body: body, rows: rows(blocks), tiles: length(blocks)}}
  end

  def file(doc, "zip", opts) do
    blocks = blocks(doc, opts, false)

    entries =
      for {%{data: {:table, c, r, _}, title: ti}, i} <- Enum.with_index(blocks, 1),
          do: {String.to_charlist("#{i}-#{safe(ti)}.csv"), Csv.encode(c, r, zone(doc))}

    case entries do
      [] ->
        {:error, Error.new(:invalid_input, "no tile of this run has a table to export")}

      _ ->
        {:ok, {_, bin}} = :zip.create(~c"report.zip", entries, [:memory])
        {:ok, %{body: bin, rows: rows(blocks), tiles: length(blocks)}}
    end
  end

  def file(doc, "svg", opts) do
    blocks = blocks(doc, opts, true)
    h = Grid.cover_px([]) + Grid.rows_px(Grid.rows(Enum.map(blocks, & &1.placement))) + 16

    if h > @max_px do
      {:error,
       Error.new(
         :invalid_input,
         "the run is #{h} px tall, over the #{@max_px} px of one image: export it as xlsx or csv"
       )}
    else
      drawn = Enum.map(blocks, &Map.put(&1, :body, body(&1)))

      {svg, _h} =
        Grid.svg(drawn,
          width: @width,
          theme: opts[:theme] || "light",
          title: name(doc),
          meta: meta(doc, opts)
        )

      {:ok, %{body: svg, rows: nil, tiles: length(blocks)}}
    end
  end

  def file(_doc, format, _opts),
    do: {:error, Error.new(:invalid_input, "a report file is xlsx, zip or svg, not #{format}")}

  @doc "A file name from a report name: letters, digits, space and ._- (at most 80)."
  @spec safe(String.t() | nil) :: String.t()
  def safe(name) do
    base =
      (name || "report")
      |> String.replace(~r/[^A-Za-z0-9._\- ]+/, "-")
      |> String.trim("-")
      |> String.trim()
      |> String.slice(0, 80)

    if base =~ ~r/\A[A-Za-z0-9]/, do: base, else: "report"
  end

  # each tile's title, placement, data (`{:table, cols, rows, truncated}`, `{:text, md}`, `{:error, m}` or nil)
  # and, with `charts?`, its chart drawn at the tile's body size
  defp blocks(doc, opts, charts?) do
    chart = opts[:chart] || (&InsightExport.chart/2)

    (doc["tiles"] || [])
    |> Grid.place()
    |> Enum.map(fn p ->
      t = p.tile
      svg = if charts? and is_map(t["result"]), do: chart_of(chart, t, doc, opts, p)

      %{placement: p, title: title(t), data: data(t, doc, opts), chart: svg}
    end)
  end

  defp chart_of(chart, t, doc, opts, p) do
    case chart.(spec(t, doc, opts, Grid.body_size(p, @width)), input(t)) do
      {:ok, svg} when is_binary(svg) -> svg
      _ -> nil
    end
  end

  defp data(%{"type" => "text"} = t, _doc, _opts), do: {:text, t["text"] || ""}
  defp data(%{"error" => %{"message" => m}}, _doc, _opts), do: {:error, m}

  defp data(%{"result" => %{}} = t, doc, opts) do
    case InsightExport.rows(spec(t, doc, opts, @chart), input(t)) do
      {:ok, {cols, rows, truncated}} -> {:table, cols, rows, truncated}
      {:error, %Error{message: m}} -> {:error, m}
      _ -> {:error, "the tile could not be read"}
    end
  rescue
    _ -> {:error, "the tile could not be read"}
  end

  defp data(_t, _doc, _opts), do: nil

  defp body(%{chart: svg}) when is_binary(svg), do: {:svg, svg}
  defp body(%{data: {:table, cols, rows, _}}), do: {:table, cols, rows}
  defp body(%{data: {:text, md}}), do: {:text, md}
  defp body(%{data: {:error, m}}), do: {:text, m}
  defp body(_b), do: nil

  # the frozen tile as an `insights.export` spec (the shaper and the chart read `source` and `options`)
  defp spec(t, doc, opts, {w, h}) do
    %{
      "source" => %{
        "type" => if(sql?(t), do: "sql", else: "ast"),
        "viz" => t["viz"] || t["insight_viz"]
      },
      "format" => "json",
      "options" => %{
        "theme" => opts[:theme] || "light",
        "locale" => "en-US",
        "timezone" => zone(doc),
        "width" => w,
        "height" => h,
        "scale" => 1,
        "shape" => "wide",
        "include" => %{}
      }
    }
  end

  defp sql?(%{"result" => %{"columns" => _, "rows" => _}}), do: true
  defp sql?(_t), do: false

  # the SQL shaper reads atom keys; insight results go to the worker as JSON either way
  defp input(%{"result" => %{"columns" => c, "rows" => r}}), do: %{columns: c, rows: r}
  defp input(%{"result" => r}), do: r

  defp title(t), do: t["title"] || t["insight_name"] || t["type"] || "Tile"

  defp rows(blocks), do: Enum.sum(for %{data: {:table, _, r, _}} <- blocks, do: length(r))

  defp name(doc), do: get_in(doc, ["report", "name"]) || "Report"
  defp zone(doc), do: doc["timezone"] || "UTC"

  defp meta(doc, opts) do
    [
      opts[:env_name],
      get_in(doc, ["window", "label"]),
      zone(doc),
      if(doc["masked"], do: "PII masked"),
      "ran #{String.slice(to_string(doc["ran_at"]), 0, 16)} UTC"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp pairs(doc, blocks, opts) do
    w = doc["window"] || %{}

    [
      {"Report", name(doc)},
      {"Id", get_in(doc, ["report", "id"]) || ""},
      {"Environment", opts[:env_name]},
      {"Window", w["label"] || ""},
      {"From", to_string(w["from"] || "")},
      {"To", to_string(w["to"] || "")},
      {"Time zone", zone(doc)},
      {"PII masked", doc["masked"] == true},
      {"Tiles", length(blocks)},
      {"Truncated", Enum.any?(blocks, &match?(%{data: {:table, _, _, true}}, &1))},
      {"Failed tiles",
       blocks |> Enum.filter(&match?(%{data: {:error, _}}, &1)) |> Enum.map_join(", ", & &1.title)},
      {"Ran at", to_string(doc["ran_at"] || "")},
      {"Generated at", DateTime.to_iso8601(DateTime.utc_now())},
      {"Ket version", to_string(Application.spec(:ket, :vsn))}
    ]
  end

  # `path` is a random name under System.tmp_dir!/0 made here, never input
  # sobelow_skip ["Traversal.FileModule"]
  defp workbook(sheets, opts) do
    path =
      Path.join(
        System.tmp_dir!(),
        "ket-report-#{Base.encode16(:crypto.strong_rand_bytes(8))}.xlsx"
      )

    try do
      with {:ok, _} <- Xlsx.write(path, sheets, opts), do: File.read(path)
    after
      File.rm(path)
    end
  end
end
