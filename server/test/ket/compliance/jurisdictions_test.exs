defmodule Ket.Compliance.JurisdictionsTest do
  # Deadlines per jurisdiction (14 §14.1, §14.3) and the property drop of a sensitive-data limit per dialect
  use ExUnit.Case, async: true

  alias Ket.Analytics.Dialect.{CH, Doris, DuckDB}
  alias Ket.Compliance.Jurisdictions, as: J

  # a Friday
  @from ~U[2026-12-04 10:00:00.000000Z]

  test "deadlines: days, business days, a form's own" do
    assert J.deadline("access", "gdpr", @from) == DateTime.add(@from, 30, :day)
    assert J.deadline("erase", "ccpa", @from) == DateTime.add(@from, 45, :day)
    assert J.deadline("access", "lgpd", @from) == DateTime.add(@from, 15, :day)
    assert J.deadline("opt_out_sale", "ccpa", @from) == ~U[2026-12-25 10:00:00.000000Z]
    own = %{"access" => %{"gdpr" => %{"days" => 1, "business" => true}}}
    assert J.deadline("access", "gdpr", @from, own) == ~U[2026-12-07 10:00:00.000000Z]

    assert J.notices(DateTime.add(@from, 5, :day), @from) == [
             {"overdue", DateTime.add(@from, 5, :day)}
           ]

    assert [{"due_soon", soon}, {"overdue", _}] = J.notices(DateTime.add(@from, 30, :day), @from)
    assert soon == DateTime.add(@from, 23, :day)
  end

  test "regions" do
    assert Enum.map(
             ["DE-BY", "GB", "CH", "US-CA", "US-VA", "BR", "CA-QC", "JP", nil],
             &J.of_region/1
           ) ==
             ~w(gdpr uk_gdpr ch_fadp ccpa us_state lgpd pipeda other other)
  end

  test "json_drop per dialect" do
    keys = ["a", "b.c", "it's"]

    assert CH.json_drop("p", ["a", "b.c"], false) ==
             ~s|JSONMergePatch(toJSONString(p), '{"a":null,"b%2Ec":null}')|

    assert CH.json_drop("p", ["a"], true) ==
             ~s|if(isValidJSON(p), JSONMergePatch(p, '{"a":null}'), p)|

    assert CH.json_drop("p", keys, false) =~ ~S|it\'s|

    assert DuckDB.json_drop("p", ["a"], false) == ~s|json_merge_patch(p, '{"a":null}')|

    assert DuckDB.json_drop("p", ["it's"], true) ==
             ~s|CASE WHEN json_valid(p) THEN CAST(json_merge_patch(p, '{"it''s":null}') AS VARCHAR) ELSE p END|

    assert Doris.json_drop("p", ["a", "b.c"], false) ==
             ~s|cast(json_remove(cast(p AS JSON), '$."a"', '$."b.c"') AS VARIANT)|

    assert Doris.json_drop("p", ["a"], true) ==
             ~s|if(json_valid(p) = 1, cast(json_remove(cast(p AS JSON), '$."a"') AS STRING), p)|
  end
end
