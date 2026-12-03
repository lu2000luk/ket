defmodule Ket.Exports.CsvTest do
  use ExUnit.Case, async: true

  alias Ket.Exports.Csv

  @jan1 1_767_225_600

  test "shaped columns: ISO times in the zone, numbers raw, formulas defused, RFC 4180 quoting" do
    cols = [
      %{"name" => "Time", "type" => "time"},
      %{"name" => "label", "type" => "text"},
      %{"name" => "n", "type" => "ratio"}
    ]

    rows = [
      [@jan1, "=SUM(A1)", 0.4],
      [@jan1 + 0.5, "a,\"b\"", nil],
      [nil, "-2", 3],
      [@jan1, "@x\ny", true]
    ]

    assert Csv.encode(cols, rows, "Europe/Rome") ==
             "Time,label,n\r\n" <>
               "2026-01-01T01:00:00+01:00,'=SUM(A1),0.4\r\n" <>
               ~s(2026-01-01T01:00:00.500+01:00,"a,""b""",\r\n) <>
               ",-2,3\r\n" <>
               "2026-01-01T01:00:00+01:00,\"'@x\ny\",true\r\n"
  end

  test "plain column names and untyped cells (SQL downloads)" do
    assert Csv.encode(["x", "=h"], [[%{"a" => 1}, "+1"]]) == ~s(x,'=h\r\n"{""a"":1}",+1\r\n)
  end

  test "an unknown zone falls back to UTC" do
    assert Csv.iso(@jan1, "Nowhere/Land") == "2026-01-01T00:00:00Z"
  end
end
