defmodule Ket.Exports.Grid do
  @moduledoc """
  The layout of a dashboard export (15 §6.1, #289): tiles placed as the dashboard grid places them, cut into pages
  and drawn as one SVG.

    * `place/1`: the 12-column grid's placement (CSS grid auto-placement, sparse: each tile at the first free spot
      at or after the previous one, so a narrow tile can sit beside a tall one), `w` 1..12 columns and `h` rows of
      #{104} px with #{16} px gaps, as `apps/web` draws them.
    * `pages/3`: page breaks for the PDF: a break only falls at a row boundary no tile crosses, so a tile is never
      split; bands of rows fill pages in grid order, a band taller than a page gets a page of its own and is scaled
      to fit. The first page leaves room for the cover header.
    * `svg/2`: the whole grid as one image under a cover header (name, meta line, hidden tiles): charts are the
      render worker's SVGs placed in their tiles, tables and text tiles are drawn as text.
  """

  @row 104
  @gap 16
  @cols 12
  @header 44
  @pad 16
  @line 18

  @type placement :: %{
          tile: map,
          col: non_neg_integer,
          row: non_neg_integer,
          w: pos_integer,
          h: pos_integer
        }

  @doc "Row height and gap in px."
  def row_px, do: @row
  def gap_px, do: @gap

  @doc "Each tile's grid cell (`col`, `row`, `w`, `h`), in tile order."
  @spec place([map]) :: [placement]
  def place(tiles) do
    {out, _taken, _cursor} =
      Enum.reduce(tiles, {[], MapSet.new(), {0, 0}}, fn t, {out, taken, cursor} ->
        w = clamp(t["w"], @cols)
        h = clamp(t["h"], 8)
        {row, col} = free(taken, cursor, w, h)
        cells = for r <- row..(row + h - 1), c <- col..(col + w - 1), do: {r, c}
        p = %{tile: t, col: col, row: row, w: w, h: h}
        {[p | out], MapSet.union(taken, MapSet.new(cells)), {row, col + w}}
      end)

    Enum.reverse(out)
  end

  defp clamp(n, max) when is_integer(n), do: n |> max(1) |> min(max)
  defp clamp(_n, max), do: max

  # the first spot at or after the cursor (row-major) where a w × h area is free
  defp free(taken, {row, col}, w, h) do
    cond do
      col + w > @cols -> free(taken, {row + 1, 0}, w, h)
      fits?(taken, row, col, w, h) -> {row, col}
      true -> free(taken, {row, col + 1}, w, h)
    end
  end

  defp fits?(taken, row, col, w, h),
    do:
      not Enum.any?(
        for(r <- row..(row + h - 1), c <- col..(col + w - 1), do: {r, c}),
        &(&1 in taken)
      )

  @doc "Rows the placements span."
  @spec rows([placement]) :: non_neg_integer
  def rows(ps), do: ps |> Enum.map(&(&1.row + &1.h)) |> Enum.max(fn -> 0 end)

  @doc "The px height of `n` grid rows."
  @spec rows_px(non_neg_integer) :: non_neg_integer
  def rows_px(0), do: 0
  def rows_px(n), do: n * @row + (n - 1) * @gap

  @doc "A placement's px box `{x, y, w, h}` in a grid `width` px wide (y from the grid's top)."
  @spec box(placement, number) :: {float, non_neg_integer, float, non_neg_integer}
  def box(p, width) do
    cw = (width - (@cols - 1) * @gap) / @cols
    {p.col * (cw + @gap), p.row * (@row + @gap), p.w * cw + (p.w - 1) * @gap, rows_px(p.h)}
  end

  @doc """
  Pages of `placements` for a page whose content holds `capacity` grid px (after scaling to the page width) and
  `first` grid px on page 1 (below the cover). Each page is `%{rows: {from, to}, tiles: [placement], fit: f}`:
  the tiles whose rows are in `from..to-1`, and `fit` ≤ 1 the extra scale of a band taller than a page.
  """
  @spec pages([placement], pos_integer, non_neg_integer) :: [map]
  def pages(placements, capacity, first) do
    placements
    |> bands()
    |> pack(capacity, first)
    |> Enum.map(fn {from, to, fit} ->
      %{
        rows: {from, to},
        tiles: Enum.filter(placements, &(&1.row >= from and &1.row < to)),
        fit: fit
      }
    end)
  end

  # the unbreakable row spans: a boundary b is a break when no tile starts above it and ends below it
  defp bands([]), do: []

  defp bands(ps) do
    total = rows(ps)

    breaks =
      for b <- 1..(total - 1)//1, not Enum.any?(ps, &(&1.row < b and &1.row + &1.h > b)), do: b

    edges = [0 | breaks] ++ [total]
    Enum.zip(edges, tl(edges))
  end

  defp pack(bands, capacity, first) do
    {pages, open} = Enum.reduce(bands, {[], nil}, &add_band(&1, &2, capacity, first))
    pages = if open, do: [close(open) | pages], else: pages
    Enum.reverse(pages)
  end

  defp add_band({from, to}, {pages, open}, capacity, first) do
    h = rows_px(to - from)
    # page 1 holds `first` px below the cover, every other page `capacity`
    room = if pages == [], do: first, else: capacity

    case open do
      nil when h <= room -> {pages, {from, to, h}}
      # taller than a page: a page of its own, scaled to fit
      nil -> {[{from, to, max(room, 1) / h} | pages], nil}
      {f, _t, used} when used + @gap + h <= room -> {pages, {f, to, used + @gap + h}}
      _ -> add_band({from, to}, {[close(open) | pages], nil}, capacity, first)
    end
  end

  defp close({from, to, _used}), do: {from, to, 1.0}

  # ---- SVG ----

  @themes %{
    "light" => %{
      bg: "#ffffff",
      fg: "#18181b",
      muted: "#71717a",
      border: "#e4e4e7",
      tile: "#ffffff"
    },
    "dark" => %{
      bg: "#0c0a09",
      fg: "#fafaf9",
      muted: "#a8a29e",
      border: "#292524",
      tile: "#1c1917"
    }
  }

  @doc """
  The grid as one SVG `width` px wide. `blocks`: `[%{placement, title, body}]` where `body` is `{:svg, svg}` (a
  chart drawn at the tile's body size, `body_size/2`), `{:table, columns, rows}`, `{:text, text}` or `nil`.
  `opts`: `:width` (default 1200), `:theme` (`"light"` | `"dark"`), `:title`, `:meta` (one line), `:hidden`
  (titles of tiles left out). Returns `{svg, height}`.
  """
  @spec svg([map], keyword) :: {String.t(), pos_integer}
  def svg(blocks, opts) do
    width = opts[:width] || 1200
    c = @themes[opts[:theme]] || @themes["light"]
    hidden = opts[:hidden] || []
    cover = cover_px(hidden)
    gw = width - 2 * @pad
    rows = blocks |> Enum.map(& &1.placement) |> rows()
    height = cover + rows_px(rows) + @pad

    head = [
      text(@pad, 30, opts[:title] || "", c.fg, 18, "600"),
      text(@pad, 52, opts[:meta] || "", c.muted, 12),
      if(hidden == [],
        do: [],
        else: text(@pad, 70, "Hidden: " <> Enum.join(hidden, ", "), c.muted, 12)
      )
    ]

    tiles =
      blocks
      |> Enum.with_index()
      |> Enum.map(fn {b, i} ->
        {x, y, w, h} = box(b.placement, gw)
        tile(b, i, {@pad + x, cover + y, w, h}, c)
      end)

    body = [
      ~s(<svg xmlns="http://www.w3.org/2000/svg" width="#{width}" height="#{height}" viewBox="0 0 #{width} #{height}">),
      ~s(<rect width="100%" height="100%" fill="#{c.bg}"/>),
      head,
      tiles,
      "</svg>"
    ]

    {IO.iodata_to_binary(body), height}
  end

  @doc "The px height of the cover header above the grid."
  @spec cover_px([String.t()]) :: pos_integer
  def cover_px([]), do: 72
  def cover_px(_hidden), do: 90

  @doc "The px size `{w, h}` of a tile's body (below its header) in a grid `width` px wide."
  @spec body_size(placement, number) :: {pos_integer, pos_integer}
  def body_size(p, width) do
    {_x, _y, w, h} = box(p, width - 2 * @pad)
    {max(16, trunc(w) - 2 * @pad), max(16, h - @header - @pad)}
  end

  defp tile(b, i, {x, y, w, h}, c) do
    clip = "t#{i}"
    bx = x + @pad
    by = y + @header

    [
      ~s(<clipPath id="#{clip}"><rect x="#{n(x)}" y="#{y}" width="#{n(w)}" height="#{h}" rx="8"/></clipPath>),
      ~s|<g clip-path="url(##{clip})">|,
      ~s(<rect x="#{n(x)}" y="#{y}" width="#{n(w)}" height="#{h}" rx="8" fill="#{c.tile}" stroke="#{c.border}"/>),
      text(bx, y + 27, b.title || "", c.fg, 13, "600"),
      content(b.body, bx, by, w - 2 * @pad, h - @header - @pad, c),
      "</g>"
    ]
  end

  defp content({:svg, svg}, x, y, _w, _h, _c),
    do: [~s|<g transform="translate(#{n(x)},#{y})">|, strip_prolog(svg), "</g>"]

  defp content({:table, cols, rows}, x, y, w, h, c) do
    n = max(1, div(h, @line))
    widths = col_x(length(cols), w)
    head = row_text(Enum.map(cols, &name/1), widths, x, y + 12, c.muted)

    lines =
      rows
      |> Enum.take(n - 1)
      |> Enum.with_index(1)
      |> Enum.map(fn {r, k} ->
        row_text(Enum.map(r, &cell/1), widths, x, y + 12 + k * @line, c.fg)
      end)

    [head | lines]
  end

  defp content({:text, md}, x, y, w, h, c) do
    per = max(8, trunc(w / 7))

    md
    |> String.split(~r/\R/)
    |> Enum.map(&String.replace(&1, ~r/^\s*(#+|[-*]|>)\s*/, ""))
    |> Enum.flat_map(&wrap(&1, per))
    |> Enum.take(max(1, div(h, @line)))
    |> Enum.with_index()
    |> Enum.map(fn {l, k} -> text(x, y + 12 + k * @line, l, c.fg, 12) end)
  end

  defp content(_none, _x, _y, _w, _h, _c), do: []

  defp col_x(0, _w), do: []
  defp col_x(k, w), do: for(i <- 0..(k - 1), do: i * w / k)

  defp row_text(cells, xs, x, y, color) do
    Enum.zip_with(cells, xs, fn v, cx -> text(x + cx, y, v, color, 11) end)
  end

  defp name(%{"name" => n}), do: to_string(n)
  defp name(n), do: to_string(n)

  defp cell(nil), do: ""
  defp cell(v) when is_float(v), do: :erlang.float_to_binary(v, [:compact, decimals: 4])
  defp cell(v) when is_binary(v) or is_number(v) or is_boolean(v), do: to_string(v)
  defp cell(v), do: Jason.encode!(v)

  defp wrap("", _per), do: [""]

  defp wrap(line, per) do
    line
    |> String.split(" ")
    |> Enum.reduce([""], fn word, [cur | rest] ->
      cond do
        cur == "" -> [word | rest]
        String.length(cur) + 1 + String.length(word) <= per -> [cur <> " " <> word | rest]
        true -> [word, cur | rest]
      end
    end)
    |> Enum.reverse()
  end

  defp text(x, y, s, color, size, weight \\ "400"),
    do:
      ~s(<text x="#{n(x)}" y="#{y}" fill="#{color}" font-family="Inter, Arial, sans-serif" font-size="#{size}" font-weight="#{weight}">#{esc(s)}</text>)

  defp strip_prolog(svg), do: String.replace(svg, ~r/\A\s*<\?xml[^>]*\?>\s*/, "")

  defp esc(s) do
    s
    |> to_string()
    |> String.slice(0, 300)
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  defp n(v) when is_float(v), do: :erlang.float_to_binary(v, decimals: 1)
  defp n(v), do: to_string(v)
end
