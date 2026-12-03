defmodule Ket.Exports.GridTest do
  # the dashboard export layout (15 §6.1, #289): grid placement as the dashboard draws it, page breaks that never
  # split a tile, the one-image SVG
  use ExUnit.Case, async: true

  alias Ket.Exports.Grid

  # xmerl (OTP) checks the SVG is well-formed; Mix keeps undeclared OTP apps off the code path
  setup_all do
    Mix.ensure_application!(:xmerl)
    :ok
  end

  defp tile(id, w, h), do: %{"id" => id, "type" => "text", "text" => id, "w" => w, "h" => h}

  test "tiles flow left to right and wrap; a narrow tile fills the gap beside a tall one" do
    ps = Grid.place([tile("a", 6, 4), tile("b", 6, 2), tile("c", 6, 2), tile("d", 12, 1)])

    assert Enum.map(ps, &{&1.tile["id"], &1.col, &1.row}) == [
             {"a", 0, 0},
             {"b", 6, 0},
             {"c", 6, 2},
             {"d", 0, 4}
           ]

    assert Grid.rows(ps) == 5
    # out-of-range sizes are clamped to the grid
    assert [%{w: 12, h: 8}] = Grid.place([tile("x", 40, 99)])
  end

  test "a 20-tile dashboard breaks between rows no tile crosses, in grid order" do
    # 20 tiles: pairs of half-width tiles 3 rows tall, every fifth a full-width 2-row tile
    tiles =
      for i <- 1..20,
          do: if(rem(i, 5) == 0, do: tile("t#{i}", 12, 2), else: tile("t#{i}", 6, 3))

    ps = Grid.place(tiles)
    # a page holds 7 rows (7 × 104 + 6 × 16 = 824 px), page 1 under the cover 5 rows
    pages = Grid.pages(ps, Grid.rows_px(7), Grid.rows_px(5))

    # every tile on exactly one page, in order, never split
    assert pages |> Enum.flat_map(& &1.tiles) |> Enum.map(& &1.tile["id"]) ==
             Enum.map(ps, & &1.tile["id"])

    for %{rows: {from, to}, tiles: ts, fit: fit} <- pages do
      assert fit == 1.0
      for p <- ts, do: assert(p.row >= from and p.row + p.h <= to)
      assert Grid.rows_px(to - from) <= Grid.rows_px(7)
    end

    assert hd(pages).rows == {0, 3}
    assert Enum.map(pages, & &1.rows) |> List.last() |> elem(1) == Grid.rows(ps)
  end

  test "a band taller than a page gets a page of its own, scaled to fit" do
    ps = Grid.place([tile("a", 12, 1), tile("tall", 12, 8), tile("b", 12, 1)])
    pages = Grid.pages(ps, Grid.rows_px(4), Grid.rows_px(4))

    assert [%{rows: {0, 1}, fit: 1.0}, %{rows: {1, 9}, fit: fit}, %{rows: {9, 10}, fit: 1.0}] =
             pages

    assert_in_delta fit, Grid.rows_px(4) / Grid.rows_px(8), 0.0001
    assert Grid.pages([], 100, 100) == []
  end

  test "the SVG draws a cover, the hidden tiles, escaped text, tables and nested charts" do
    ps = Grid.place([tile("a", 6, 2), tile("b", 6, 2), tile("c", 12, 3)])

    blocks = [
      %{placement: Enum.at(ps, 0), title: "Notes <&>", body: {:text, "# Hello\n- one & two"}},
      %{
        placement: Enum.at(ps, 1),
        title: "Events",
        body: {:table, [%{"name" => "event"}, %{"name" => "n"}], [["signup", 3], ["=cmd", 1.5]]}
      },
      %{
        placement: Enum.at(ps, 2),
        title: "Chart",
        body:
          {:svg, ~s(<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg"><rect/></svg>)}
      }
    ]

    {svg, h} =
      Grid.svg(blocks, title: "Growth", meta: "Prod · 7d", hidden: ["AI spend"], theme: "dark")

    assert h == Grid.cover_px(["AI spend"]) + Grid.rows_px(5) + 16
    assert svg =~ ~s(height="#{h}")
    assert svg =~ "Growth"
    assert svg =~ "Hidden: AI spend"
    assert svg =~ "Notes &lt;&amp;&gt;"
    assert svg =~ ">Hello<"
    assert svg =~ "one &amp; two"
    assert svg =~ ">signup<" and svg =~ ">=cmd<" and svg =~ ">1.5<"
    refute svg =~ "<?xml"
    assert svg =~ "#0c0a09"
    # well-formed XML
    assert {_doc, []} = :xmerl_scan.string(:binary.bin_to_list(svg), quiet: true)
  end
end
