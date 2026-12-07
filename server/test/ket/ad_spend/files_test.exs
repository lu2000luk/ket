defmodule Ket.AdSpend.FilesTest do
  # Spend files (22 §9.3, §9.6): every upload preset parses its platform-export fixture (title rows above the
  # header, thousands separators, Total and footer rows), XLSX through the same map, column-map validation and the
  # row normalisation behind uploads, sheets and `utils.adSpend.upsert`.
  use ExUnit.Case, async: true

  alias Ket.AdSpend.{Files, Rows}

  @dir Path.expand("../../support/fixtures/ad_spend", __DIR__)
  @fx %{reporting: "USD", rates: %{"EUR" => 1.25}}
  @defaults %{platform: "upload", currency: "USD", level: "ad_group"}

  for preset <- ~w(google_ads meta_ads linkedin_ads tiktok_ads microsoft_ads reddit_ads) do
    test "preset #{preset} parses its fixture" do
      content = File.read!(Path.join(@dir, "#{unquote(preset)}.csv"))
      assert {:ok, rows, errors} = Files.read(content, %{"preset" => unquote(preset)})

      # Microsoft's export ends with a copyright line in the date column: reported, not imported
      if unquote(preset) == "microsoft_ads",
        do: assert([%{line: 9, reason: "date " <> _}] = errors),
        else: assert(errors == [])

      assert [first, second] = rows
      assert first["date"] == ~D[2026-11-01] and second["date"] == ~D[2026-11-02]
      assert first["platform"] == unquote(preset)
      assert Decimal.equal?(Decimal.new(first["spend"]), Decimal.new("1234.5"))
      assert first["impressions"] == "10000" and first["clicks"] == "250"

      {[a, b], []} = Rows.normalize(rows, @defaults, @fx)
      assert a.spend_micros == 1_234_500_000 and b.spend_micros == 99_990_000
      assert a.impressions == 10_000 and a.clicks == 250
      assert a.campaign_name == "Winter Sale" or a.campaign_name == "Q4 Pipeline"
      assert a.campaign_id != "" and a.ad_group_id != ""
      assert a.platform_conversions == 12.0

      if a.currency == "EUR",
        do: assert(a.spend_reporting_micros == 1_543_125_000),
        else: assert(a.spend_reporting_micros == a.spend_micros)
    end
  end

  test "an XLSX workbook (shared strings, numbers, a date serial) reads through the same map" do
    sheet = """
    <?xml version="1.0" encoding="UTF-8"?><worksheet><sheetData>
    <row r="1"><c r="A1" t="s"><v>0</v></c></row>
    <row r="2"><c r="A2" t="s"><v>1</v></c><c r="B2" t="s"><v>2</v></c><c r="C2" t="s"><v>3</v></c><c r="E2" t="inlineStr"><is><t>Currency</t></is></c></row>
    <row r="3"><c r="A3"><v>46327</v></c><c r="B3" t="s"><v>4</v></c><c r="C3"><v>12.5</v></c><c r="E3" t="inlineStr"><is><t>EUR</t></is></c></row>
    <row r="4"><c r="A4" t="s"><v>5</v></c><c r="C4"><v>12.5</v></c></row>
    </sheetData></worksheet>
    """

    strings = """
    <?xml version="1.0" encoding="UTF-8"?><sst><si><t>Spend report</t></si><si><t>Day</t></si>
    <si><t>Campaign</t></si><si><t>Cost</t></si><si><r><t>Winter </t></r><r><t>&amp; Sale</t></r></si><si><t>Total</t></si></sst>
    """

    {:ok, {_, zip}} =
      :zip.create(
        ~c"x.xlsx",
        [{~c"xl/worksheets/sheet1.xml", sheet}, {~c"xl/sharedStrings.xml", strings}],
        [:memory]
      )

    assert Files.format(zip) == :xlsx
    map = %{"preset" => "google_ads", "fields" => %{"currency" => %{"column" => "Currency"}}}
    assert {:ok, [row], []} = Files.read(zip, map)
    assert row["date"] == ~D[2026-11-01]
    assert row["campaign_name"] == "Winter & Sale"
    assert row["spend"] == "12.5" and row["currency"] == "EUR" and row["_line"] == 3
  end

  test "decimal comma, a day-first format and a semicolon file" do
    csv =
      "Datum;Kampagne;Kosten\n31.12.2026;Winter;1.234,50\n01.01.2027;Winter;--\n32.01.2027;Winter;1\n"

    map = %{
      "fields" => %{
        "date" => %{"column" => "Datum"},
        "campaign_name" => %{"column" => "kampagne"},
        "spend" => %{"column" => "Kosten"}
      },
      "decimal" => ",",
      "date_format" => "DD.MM.YYYY"
    }

    assert :ok = Files.validate_map(map)
    assert {:ok, [a, b], [%{line: 4}]} = Files.read(csv, map)
    assert a["spend"] == "1234.50" and a["date"] == ~D[2026-12-31]
    assert b["spend"] == "0"
    {[r, _], []} = Rows.normalize([a, b], @defaults, @fx)
    assert r.campaign_id == "name:Winter"
  end

  test "column maps are validated and missing columns are named" do
    assert {:error, "unknown preset" <> _} = Files.validate_map(%{"preset" => "myspace_ads"})
    assert {:error, _} = Files.validate_map(%{"fields" => %{"spendz" => %{"column" => "x"}}})
    assert {:error, _} = Files.validate_map(%{"date_format" => "YY"})
    assert {:error, "the column map needs" <> _} = Files.read("a,b\n", %{"fields" => %{}})
    assert {:error, "no header row" <> _} = Files.read("a,b\n1,2\n", %{"preset" => "google_ads"})
    assert {:error, _} = Files.read(<<0xFF, 0xFE, 0>>, %{"preset" => "google_ads"})
  end

  test "rows are rejected with a reason, merged by key and converted to the reporting currency" do
    rows = [
      %{"date" => "2026-12-01", "spend" => 10, "currency" => "EUR", "campaign_id" => "c1"},
      %{"date" => "2026-12-01", "spend" => "5.5", "currency" => "EUR", "campaign_id" => "c1"},
      %{"date" => "2026-12-01", "spend" => 1, "currency" => "XXX", "campaign_id" => "c1"},
      %{"date" => "nope", "spend" => 1, "campaign_id" => "c1"},
      %{"date" => "2026-12-01", "spend" => 1}
    ]

    {[row], rejected} = Rows.normalize(rows, @defaults, @fx)
    assert row.spend_micros == 15_500_000 and row.spend_reporting_micros == 19_375_000
    assert Enum.map(rejected, & &1.index) == [2, 3, 4]
  end
end
