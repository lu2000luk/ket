defmodule Ket.Exports.XlsxTest do
  # Round trips through a fixture reader (15 §6.4): every part is well-formed XML, cells come back typed, text is an
  # inline string (never a formula), the chart image part is linked, truncation is reported.
  use ExUnit.Case, async: true

  alias Ket.Exports.Xlsx

  @jan1 1_767_225_600
  # a 1×1 PNG
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
       )

  # xmerl (OTP) checks that every part is well-formed XML; Mix keeps undeclared OTP apps off the code path
  setup_all do
    Mix.ensure_application!(:xmerl)
    :ok
  end

  setup do
    path =
      Path.join(System.tmp_dir!(), "ket-xlsx-test-#{System.unique_integer([:positive])}.xlsx")

    on_exit(fn -> File.rm(path) end)
    %{path: path}
  end

  defp read(path) do
    {:ok, files} = :zip.unzip(String.to_charlist(path), [:memory])
    Map.new(files, fn {name, data} -> {to_string(name), data} end)
  end

  defp well_formed!(parts) do
    for {name, data} <- parts, String.ends_with?(name, [".xml", ".rels"]) do
      {_doc, rest} = :xmerl_scan.string(String.to_charlist(data), quiet: true)
      assert rest == [], name
    end
  end

  test "Data, Chart and Query sheets", %{path: path} do
    cols = [
      %{"name" => "Time", "type" => "time"},
      %{"name" => "Label", "type" => "text"},
      %{"name" => "Users", "type" => "number"},
      %{"name" => "Rate", "type" => "ratio"},
      %{"name" => "Kept", "type" => "pct"},
      %{"name" => "Flag", "type" => "text"}
    ]

    rows = [
      [@jan1, "=HYPERLINK(\"x\")", 12, 0.4, 70, true],
      [@jan1 + 86_400, "a & <b>\u0001", nil, nil, nil, false]
    ]

    assert {:ok, %{rows: 2, truncated: []}} =
             Xlsx.write(
               path,
               [
                 {:table, "Data", cols, rows},
                 {:image, "Chart", @png, {960, 540}},
                 {:pairs, "Query", [{"Name", "Signups"}, {"Filters", %{"a" => 1}}]}
               ],
               zone: "UTC",
               title: "Signups"
             )

    parts = read(path)
    well_formed!(parts)

    for p <-
          ~w([Content_Types].xml _rels/.rels xl/workbook.xml xl/styles.xml xl/worksheets/sheet1.xml
                xl/worksheets/sheet2.xml xl/worksheets/sheet3.xml xl/drawings/drawing2.xml
                xl/drawings/_rels/drawing2.xml.rels xl/media/image2.png docProps/core.xml),
        do: assert(Map.has_key?(parts, p), p)

    assert parts["xl/media/image2.png"] == @png
    assert parts["xl/drawings/drawing2.xml"] =~ ~s(cx="#{960 * 9525}")
    assert parts["xl/worksheets/_rels/sheet2.xml.rels"] =~ "../drawings/drawing2.xml"

    data = parts["xl/worksheets/sheet1.xml"]
    refute data =~ "<f>"
    # header bold and frozen, autofilter over the data
    assert data =~ ~s(<c r="A1" s="1" t="inlineStr"><is><t xml:space="preserve">Time</t></is></c>)
    assert data =~ ~s(state="frozen")
    assert data =~ ~s(<autoFilter ref="A1:F3"/>)
    # dates are serials with the date style, ratios and percentages percent-styled 0..1
    assert data =~ ~s(<c r="A2" s="2"><v>46023.0</v></c>)

    assert data =~
             ~s|<c r="B2" t="inlineStr"><is><t xml:space="preserve">=HYPERLINK(&quot;x&quot;)</t>|

    assert data =~ ~s(<c r="C2"><v>12</v></c>)
    assert data =~ ~s(<c r="D2" s="3"><v>0.4</v></c>)
    assert data =~ ~s(<c r="E2" s="3"><v>0.7</v></c>)
    assert data =~ ~s(<c r="F2" t="b"><v>1</v></c>)
    # escaped, the control character dropped, empty cells left out
    assert data =~ "a &amp; &lt;b&gt;</t>"
    refute data =~ ~s(r="C3")

    assert parts["xl/workbook.xml"] =~ ~s(<sheet name="Query" sheetId="3" r:id="rId3"/>)
    assert parts["xl/workbook.xml"] =~ "_xlnm._FilterDatabase"
    assert parts["xl/worksheets/sheet3.xml"] =~ "{&quot;a&quot;:1}"
    assert parts["docProps/core.xml"] =~ "<dc:title>Signups</dc:title>"
  end

  test "dates use the wall clock of the zone", %{path: path} do
    cols = [%{"name" => "t", "type" => "time"}]
    {:ok, _} = Xlsx.write(path, [{:table, "D", cols, [[@jan1]]}], zone: "Europe/Rome")
    # 01:00 local = 1/24 of a day
    assert read(path)["xl/worksheets/sheet1.xml"] =~ ~r{<v>46023\.0416666666\d*</v>}
  end

  test "rows past the limit are dropped and reported; streams are written as they come", %{
    path: path
  } do
    rows = Stream.map(1..10, &[&1])

    assert {:ok, %{rows: 3, truncated: ["Big"]}} =
             Xlsx.write(path, [{:table, "Big", ["n"], rows}], max_rows: 3)

    sheet = read(path)["xl/worksheets/sheet1.xml"]
    assert sheet =~ ~s(<row r="4">)
    refute sheet =~ ~s(<row r="5">)
  end

  test "sheet names: cleaned, at most 31 characters, unique ignoring case" do
    long = String.duplicate("x", 40)

    assert Xlsx.unique_names(["Data", "data", "a/b:c", "", long, long]) ==
             [
               "Data",
               "data (2)",
               "a b c",
               "Sheet",
               String.duplicate("x", 31),
               String.duplicate("x", 27) <> " (2)"
             ]
  end

  test "column letters" do
    assert Enum.map([0, 25, 26, 51, 52, 701, 702], &Xlsx.letter/1) ==
             ~w(A Z AA AZ BA ZZ AAA)
  end
end
