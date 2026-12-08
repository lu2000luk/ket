defmodule Ket.AdSpend.MappingPreviewTest do
  # The pure parts of object-store and table sources and test mapping (22 §9.6, #542): JSON and NDJSON reads,
  # format sniffing, {expr} maps only for tables, the table statement and its expression checks (and the Doris
  # rewrite of it), globs and the ETag pick, and the preview's per-field errors, totals and blocking flag.
  use ExUnit.Case, async: true

  alias Ket.AdSpend.{Bucket, Files, MappingPreview, Table}
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Test.Golden

  @dir Path.expand("../../support/fixtures/ad_spend", __DIR__)
  @fx %{reporting: "USD", rates: %{"EUR" => 1.25}}
  @defaults %{platform: "tiktok_ads", currency: nil, level: "campaign"}
  @map %{
    "fields" => %{
      "date" => %{"column" => "day"},
      "campaign_name" => %{"column" => "campaign.name"},
      "spend" => %{"column" => "metrics.spend"},
      "currency" => %{"column" => "currency"},
      "clicks" => %{"column" => "metrics.clicks"}
    }
  }

  test "JSON (top-level or under data) and NDJSON read through a column map with dotted keys" do
    for {file, format} <- [{"spend.json", :json}, {"spend.ndjson", :ndjson}] do
      content = File.read!(Path.join(@dir, file))
      assert Files.format(content) == format
      assert {:ok, [a, b], []} = Files.read(content, @map)
      assert a["date"] == ~D[2026-11-01] and a["campaign_name"] == "Winter Sale"
      assert a["spend"] == "12.5" and a["clicks"] == "40" and b["currency"] == "EUR"
    end

    wrapped =
      Jason.encode!(%{
        "data" => [
          %{"day" => "2026-11-03", "campaign" => %{"name" => "X"}, "metrics" => %{"spend" => 1}}
        ]
      })

    assert {:ok, [r], []} = Files.read(wrapped, @map, "json")
    assert r["spend"] == "1" and r["campaign_name"] == "X"
    assert {:error, "the JSON holds no array" <> _} = Files.read(~s({"x": 1}), @map, "json")

    assert {:error, "line 2 is not a JSON object"} =
             Files.read(~s({"a":1}\n[1]\n), @map, "ndjson")

    assert Files.format_of_name("spend/2026-11.JSONL") == "ndjson"
    assert Files.format_of_name("a.tsv") == "csv" and Files.format_of_name("a.bin") == nil
  end

  test "{expr} fields are for table sources only; table columns are identifiers, expressions are checked" do
    expr = %{"fields" => %{"spend" => %{"expr" => "cost_micros / 1e6"}}}

    assert {:error, "column_map field spend: {expr} is for table sources only"} =
             Files.validate_map(expr)

    assert :ok = Files.validate_map(expr, "table")

    assert {:error, _} =
             Files.validate_map(%{"fields" => %{"spend" => %{"column" => "a", "const" => 1}}})

    assert {:error, "column_map field campaign_name: table columns" <> _} =
             Table.validate_fields(%{"campaign_name" => %{"column" => "Campaign Name"}})

    for bad <- ["1; DROP TABLE x", "a -- b", "a /* b */", "(a", "a)", "'a", "a # b"],
        do: assert({:error, _} = Table.expr_ok(bad), bad)

    assert :ok = Table.expr_ok("if(x = ')', 1, (2))")
    assert {:error, _} = Table.validate_ref(%{"table" => "a; b"})
    assert :ok = Table.validate_ref(%{"table" => "warehouse.ad_costs"})
  end

  test "the table statement selects mapped columns and expressions over the window; Doris rewrites it" do
    map = %{
      "fields" => %{
        "date" => %{"expr" => "toDate(timestamp)"},
        "campaign_name" => %{"column" => "event"},
        "spend" => %{"expr" => "length(event) * 0.5"},
        "currency" => %{"const" => "USD"}
      }
    }

    assert {:ok, sql, %{"currency" => "USD"}} = Table.statement(%{"table" => "events"}, map)

    assert sql ==
             "SELECT event AS campaign_name, toDate((toDate(timestamp))) AS date, " <>
               "(length(event) * 0.5) AS spend FROM events WHERE toDate((toDate(timestamp))) >= {from:Date} " <>
               "AND toDate((toDate(timestamp))) <= {to:Date}"

    doris = IO.iodata_to_binary(Dialect.rewrite(Dialect.Doris, sql))
    assert Compat.unsupported(doris) == []
    Golden.text!("doris", "ad_spend", "table_source.sql", doris <> "\n")

    assert {:error, "the column map needs spend"} =
             Table.statement(%{"table" => "events"}, %{
               "fields" => %{"date" => %{"column" => "d"}}
             })
  end

  test "globs match below the prefix; the pick skips imported ETags and too large files" do
    assert "2026-11.csv" =~ Bucket.glob("*.csv")
    refute "a/2026-11.csv" =~ Bucket.glob("*.csv")
    assert "a/b/2026-11.csv" =~ Bucket.glob("**.csv")
    assert "x1.csv" =~ Bucket.glob("x?.csv") and not ("x12.csv" =~ Bucket.glob("x?.csv"))
    refute "a.csvx" =~ Bucket.glob("a.csv")

    f = fn k, e, size -> %{key: k, etag: e, size: size, last_modified: k} end
    listed = [f.("a", "1", 10), f.("b", "2", 10), f.("c", "3", Bucket.max_file() + 1)]
    assert {[%{key: "b"}], [%{key: "c"}]} = Bucket.pick(listed, %{"a" => "1"}, "all")
    assert {[], _} = Bucket.pick(listed, %{"b" => "2"}, "latest")
    assert {[%{key: "b"}], _} = Bucket.pick(listed, %{"b" => "old"}, "latest")

    assert {:ok, %{"pick" => "latest", "glob" => "*", "prefix" => ""}} =
             Bucket.validate(%{provider: "gcs", bucket: "spend"})

    assert {:error, "an r2 file needs account_id or endpoint"} =
             Bucket.validate(%{"provider" => "r2", "bucket" => "spend"})

    assert {:error, _} = Bucket.validate(%{"provider" => "ftp", "bucket" => "spend"})

    assert {:error, _} =
             Bucket.validate_credentials("azure", %{"account" => "a", "key" => "not base64!"})

    assert :ok =
             Bucket.validate_credentials("s3", %{
               "access_key_id" => "a",
               "secret_access_key" => "b"
             })
  end

  test "the preview: normalized rows, per-field errors with samples, totals, currencies and blocking" do
    csv = """
    day,campaign,spend,currency
    2026-11-01,Winter,10,USD
    2026-11-02,Winter,2.5,EUR
    2026-11-03,Winter,abc,USD
    2026-13-40,Winter,1,USD
    2026-11-04,Winter,1,XXX
    2026-11-04,,1,USD
    """

    map = %{
      "fields" => %{
        "date" => %{"column" => "day"},
        "campaign_name" => %{"column" => "campaign"},
        "spend" => %{"column" => "spend"},
        "currency" => %{"column" => "currency"}
      }
    }

    p =
      MappingPreview.preview(Files.read(csv, map), @defaults, @fx, %{input: "upload", file: nil})

    assert p.rows_read == 6 and p.valid == 2 and p.rejected == 4 and p.blocking

    assert [
             %{date: "2026-11-01", spend: 10.0, currency: "USD"},
             %{spend: 2.5, spend_reporting: 3.125}
           ] = p.rows

    assert p.date_range == %{from: "2026-11-01", to: "2026-11-02"}
    assert p.currencies == ["EUR", "USD"]
    assert p.totals == [%{currency: "EUR", spend: 2.5}, %{currency: "USD", spend: 10.0}]

    errors = Map.new(p.errors, &{&1.field, &1})
    assert %{count: 1, samples: [%{line: 4, reason: "spend must be a number"}]} = errors["spend"]
    assert %{count: 1, samples: [%{line: 5}]} = errors["date"]
    assert %{count: 1, samples: [%{reason: "no FX rate from XXX to USD"}]} = errors["currency"]
    assert %{count: 1} = errors["campaign_id"]

    clean =
      MappingPreview.preview(
        Files.read(Enum.take(String.split(csv, "\n"), 3) |> Enum.join("\n"), map),
        @defaults,
        @fx
      )

    refute clean.blocking

    assert %{blocking: true, error: "the column map needs" <> _, rows: []} =
             MappingPreview.preview(Files.read(csv, %{"fields" => %{}}), @defaults, @fx)

    assert MappingPreview.field("platform_conversion_value must be a number") ==
             "platform_conversion_value"

    assert MappingPreview.field("something else") == "row"
  end
end
