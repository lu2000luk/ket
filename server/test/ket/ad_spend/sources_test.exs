defmodule Ket.AdSpend.SourcesTest do
  # Object-store and analytics-table spend sources and test mapping end to end (22 §9.6, §28; #542) on every
  # analytics backend of the shared suite (Doris: the table statement's golden in mapping_test.exs, R-25):
  #
  #   * a Bandit fake object store checking SigV4 (S3, R2 and GCS HMAC share it) and Azure Shared Key signatures:
  #     a CSV, XLSX, JSON and NDJSON file each import, unchanged files are skipped by ETag, a changed one is read
  #     again, `latest` reads only the newest file, Azure listings page, a wrong key fails the run;
  #   * a table source with column, constant and expression maps reading the env's events through the SQL editor
  #     (another environment's rows never come in);
  #   * `ad_spend_sources.test_mapping` on a file, an unsaved object store and a table, writing nothing.
  #
  # The app env and Oban are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{AdSpend, Ops}
  alias Ket.AdSpend.{Files, Run, Source, Store}
  alias Ket.Analytics.CH.Editor
  alias Ket.QueryFixture, as: F
  alias Ket.Test.{ConnectorsFixture, FakeObjectStore}

  @fixtures Path.expand("../../support/fixtures/ad_spend", __DIR__)
  @secret String.duplicate("k", 64)
  @map %{
    "fields" => %{
      "date" => %{"column" => "day"},
      "campaign_name" => %{"column" => "campaign.name"},
      "spend" => %{"column" => "metrics.spend"},
      "currency" => %{"column" => "currency"},
      "clicks" => %{"column" => "metrics.clicks"}
    }
  }

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    Application.put_env(:ket, AdSpend,
      conn: F.db_conn(fx),
      sql: [database: fx.db, secret: @secret, conn: fx.r, admin_conn: fx.w]
    )

    Application.put_env(:ket, Ket.ObjectStore, allow_hosts: ["127.0.0.1"], retry_base_ms: 0)

    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
    )

    c = ConnectorsFixture.tenancy()

    on_exit(fn ->
      Application.delete_env(:ket, AdSpend)
      Application.delete_env(:ket, Ket.ObjectStore)
      drop_editor(fx, uuid(c.env))
      drop_editor(fx, uuid(c.staging))
    end)

    Map.merge(c, %{t: %{org_id: c.org, project_id: c.project, env_id: c.env}})
  end

  # ClickHouse editor users are server-global (named per env UUID); DuckDB has none
  defp drop_editor(%{backend: :clickhouse} = fx, env) do
    {:ok, c} = Ch.start_link(F.conn())
    Editor.drop(env, database: fx.db, conn: c)
  end

  defp drop_editor(_, _), do: :ok

  defp uuid(id) do
    {:ok, b} = Ket.ID.decode(id, "env")
    Ecto.UUID.cast!(b)
  end

  defp sync!(c, ref) do
    assert {:ok, %Run{status: "running"} = run} = AdSpend.sync(c.t, ref, "test")
    assert :ok = AdSpend.perform_run(run.id)
    Repo.get!(Run, run.id)
  end

  defp rows!(c, name) do
    {:ok, s} = AdSpend.get(c.t, name)
    {:ok, rows} = Store.rows(c.env, s.id)

    parity(
      Enum.map(rows, &Map.take(&1, [:date, :campaign_name, :spend_micros, :currency, :clicks]))
    )
  end

  # the fixture of `format` with its November dates moved to `month`
  defp file("xlsx", month), do: xlsx(file("csv", month))

  defp file(format, month),
    do:
      @fixtures
      |> Path.join("spend.#{format}")
      |> File.read!()
      |> String.replace("2026-11", month)

  # a one-sheet workbook of a CSV text, every cell an inline string but the numbers
  defp xlsx(csv) do
    {:ok, rows} = Files.csv(csv)

    xml =
      rows
      |> Enum.reject(&(&1 == []))
      |> Enum.with_index(1)
      |> Enum.map_join(fn {cells, r} ->
        ~s(<row r="#{r}">#{cells |> Enum.with_index() |> Enum.map_join(&cell(&1, r))}</row>)
      end)

    sheet =
      ~s(<?xml version="1.0" encoding="UTF-8"?><worksheet><sheetData>#{xml}</sheetData></worksheet>)

    {:ok, {_, zip}} = :zip.create(~c"x.xlsx", [{~c"xl/worksheets/sheet1.xml", sheet}], [:memory])
    zip
  end

  defp cell({v, i}, r) do
    ref = "#{<<?A + i>>}#{r}"

    if v =~ ~r/\A\d+(\.\d+)?\z/,
      do: ~s(<c r="#{ref}"><v>#{v}</v></c>),
      else: ~s(<c r="#{ref}" t="inlineStr"><is><t>#{v}</t></is></c>)
  end

  defp gets(fake), do: for({:get, k} <- FakeObjectStore.log(fake), do: k)

  test "S3 (SigV4): every format imports; unchanged files are skipped; a changed one is read again; latest",
       c do
    fake = FakeObjectStore.start(:s3, key: "AKSPEND", secret: "s3-secret")
    on_exit(fn -> FakeObjectStore.stop(fake) end)

    for {format, month} <- [
          {"csv", "2026-07"},
          {"xlsx", "2026-08"},
          {"json", "2026-09"},
          {"ndjson", "2026-10"}
        ],
        do: FakeObjectStore.put(fake, "spend", "exports/#{month}.#{format}", file(format, month))

    FakeObjectStore.put(fake, "spend", "exports/readme.txt", "not spend")
    FakeObjectStore.put(fake, "spend", "other/2026-06.csv", file("csv", "2026-06"))

    assert {:ok, %{kind: "object_store", has_credentials: true, file: %{"pick" => "all"}} = view} =
             Ops.run("ad_spend_sources.create", c.admin, %{
               env_id: c.env,
               name: "bucket",
               kind: "object_store",
               platform: "tiktok_ads",
               file: %{
                 provider: "s3",
                 endpoint: fake.endpoint,
                 bucket: "spend",
                 prefix: "exports/",
                 glob: "2026-*",
                 pick: "all"
               },
               credentials: %{access_key_id: "AKSPEND", secret_access_key: "s3-secret"},
               column_map: @map
             })

    refute inspect(view) =~ "s3-secret"
    assert %Source{credentials_enc: enc} = Repo.get!(Source, view.id)
    refute enc =~ "s3-secret"

    run = sync!(c, "bucket")
    assert %{status: "ok", stats: %{"files" => 4, "written" => 8, "listed" => 4}} = run

    assert gets(fake) ==
             Enum.map(
               ~w(2026-07.csv 2026-08.xlsx 2026-09.json 2026-10.ndjson),
               &("exports/" <> &1)
             )

    rows = rows!(c, "bucket")
    assert length(rows) == 8

    assert Enum.map(rows, &Date.to_iso8601(&1.date))
           |> Enum.map(&String.slice(&1, 0, 7))
           |> Enum.uniq() ==
             ~w(2026-07 2026-08 2026-09 2026-10)

    assert Enum.all?(rows, &(&1.campaign_name == "Winter Sale"))

    assert Enum.find(rows, &(&1.date == ~D[2026-08-01])) |> Map.take([:spend_micros, :clicks]) ==
             %{spend_micros: 12_500_000, clicks: 40}

    # nothing changed: listed, nothing read
    assert %{status: "ok", stats: %{"files" => 0, "skipped" => "unchanged"}} = sync!(c, "bucket")
    assert length(gets(fake)) == 4

    # a changed file is read again and replaces its dates
    FakeObjectStore.put(
      fake,
      "spend",
      "exports/2026-10.ndjson",
      String.replace(file("ndjson", "2026-10"), "12.5", "99")
    )

    assert %{stats: %{"files" => 1}} = sync!(c, "bucket")
    assert List.last(gets(fake)) == "exports/2026-10.ndjson"
    assert Enum.find(rows!(c, "bucket"), &(&1.date == ~D[2026-10-01])).spend_micros == 99_000_000

    # latest: only the newest matching file
    assert {:ok, _} =
             Ops.run("ad_spend_sources.update", c.admin, %{
               env_id: c.env,
               id: "bucket",
               file: %{
                 provider: "s3",
                 endpoint: fake.endpoint,
                 bucket: "spend",
                 prefix: "exports/",
                 glob: "2026-*",
                 pick: "latest"
               }
             })

    FakeObjectStore.put(fake, "spend", "exports/2026-11.csv", file("csv", "2026-11"))

    FakeObjectStore.put(fake, "spend", "exports/2026-05.csv", file("csv", "2026-05"),
      at: ~U[2020-01-01 00:00:00Z]
    )

    assert %{stats: %{"files" => 1}} = sync!(c, "bucket")
    assert List.last(gets(fake)) == "exports/2026-11.csv"
    refute "exports/2026-05.csv" in gets(fake)
    assert %{stats: %{"files" => 0}} = sync!(c, "bucket")

    # a wrong secret fails the run (the fake recomputes the signature)
    {:ok, _} =
      AdSpend.create(
        c.t,
        %{
          "name" => "bad-key",
          "kind" => "object_store",
          "file" => %{"provider" => "gcs", "endpoint" => fake.endpoint, "bucket" => "spend"},
          "credentials" => %{"access_key_id" => "AKSPEND", "secret_access_key" => "wrong"},
          "column_map" => @map
        },
        "test"
      )

    assert %{status: "error", error: error} = sync!(c, "bad-key")
    assert error =~ "403" or error =~ "SignatureDoesNotMatch"
  end

  test "Azure Blob (Shared Key): paged listings, each format imports, a wrong key fails", c do
    key = Base.encode64("azure-account-key")
    fake = FakeObjectStore.start(:azure, account: "acct", key: key, page_size: 2)
    on_exit(fn -> FakeObjectStore.stop(fake) end)

    for {format, month} <- [{"csv", "2026-07"}, {"json", "2026-08"}, {"ndjson", "2026-09"}],
        do: FakeObjectStore.put(fake, "spend", "exports/#{month}.#{format}", file(format, month))

    attrs = fn name, k ->
      %{
        "name" => name,
        "kind" => "object_store",
        "file" => %{
          "provider" => "azure",
          "endpoint" => fake.endpoint,
          "bucket" => "spend",
          "prefix" => "exports/",
          "pick" => "all"
        },
        "credentials" => %{"account" => "acct", "key" => k},
        "column_map" => @map
      }
    end

    {:ok, _} = AdSpend.create(c.t, attrs.("azure", key), "test")

    assert %{status: "ok", stats: %{"files" => 3, "written" => 6, "listed" => 3}} =
             sync!(c, "azure")

    assert length(rows!(c, "azure")) == 6
    assert %{stats: %{"files" => 0}} = sync!(c, "azure")

    {:ok, _} = AdSpend.create(c.t, attrs.("azure-bad", Base.encode64("wrong")), "test")
    assert %{status: "error", error: error} = sync!(c, "azure-bad")
    assert error =~ "403"

    assert {:error, %{code: :invalid_input}} =
             AdSpend.create(c.t, %{attrs.("x", key) | "credentials" => %{}}, "test")
  end

  test "a table source with column, constant and expression maps writes the same rows on every backend",
       c do
    day = Date.utc_today() |> Date.add(-3) |> Date.to_iso8601()

    seed = fn env, names ->
      rows =
        for {name, i} <- Enum.with_index(names, 1),
            do: {"d#{i}", i, name, "#{day} 10:00:0#{i}", env: env}

      F.events(c.fx, rows)
    end

    seed.(uuid(c.env), ~w(signup signup signup purchase purchase))
    seed.(uuid(c.staging), ~w(zzother))

    map = %{
      "fields" => %{
        "date" => %{"expr" => "toDate(timestamp)"},
        "campaign_name" => %{"column" => "event"},
        "spend" => %{"expr" => "length(event) * 0.5"},
        "clicks" => %{"expr" => "1"},
        "currency" => %{"const" => "USD"},
        "platform" => %{"const" => "warehouse"}
      }
    }

    assert {:ok, %{kind: "table", table: %{"table" => "events"}}} =
             Ops.run("ad_spend_sources.create", c.admin, %{
               env_id: c.env,
               name: "warehouse",
               kind: "table",
               table: %{table: "events"},
               column_map: map
             })

    assert %{status: "ok", stats: %{"rows_read" => 5, "written" => 2, "from" => nil}} =
             sync!(c, "warehouse")

    assert [
             %{campaign_name: "purchase", spend_micros: 8_000_000, clicks: 2, currency: "USD"},
             %{campaign_name: "signup", spend_micros: 9_000_000, clicks: 3}
           ] = Enum.sort_by(rows!(c, "warehouse"), & &1.campaign_name)

    # the second run reads the restatement window only and gives the same rows
    assert %{status: "ok", stats: %{"from" => from}} = sync!(c, "warehouse")
    assert from != nil
    assert length(rows!(c, "warehouse")) == 2

    assert {:ok, %{input: "table", valid: 5, blocking: false, rows: [_, _]}} =
             Ops.run("ad_spend_sources.test_mapping", c.admin, %{
               env_id: c.env,
               source: "warehouse"
             })

    assert {:error, %{code: :invalid_input}} =
             AdSpend.create(
               c.t,
               %{
                 "name" => "t2",
                 "kind" => "table",
                 "table" => %{"table" => "events"},
                 "column_map" => %{"fields" => %{"spend" => %{"expr" => "1; SELECT 2"}}}
               },
               "test"
             )
  end

  test "test_mapping previews a file and an unsaved object store and writes nothing", c do
    csv = File.read!(Path.join(@fixtures, "spend.csv")) <> "2026-11-03,Winter Sale,abc,USD,1\n"

    assert {:ok,
            %{
              input: "upload",
              rows_read: 3,
              valid: 2,
              blocking: true,
              errors: [%{field: "spend", count: 1}]
            } = p} =
             Ops.run("ad_spend_sources.test_mapping", c.admin, %{
               env_id: c.env,
               content: Base.encode64(csv),
               column_map: @map
             })

    assert p.totals == [%{currency: "EUR", spend: 8.0}, %{currency: "USD", spend: 12.5}]

    assert {:ok, %{blocking: true, error: "column \"nope\" (spend) is not in the file"}} =
             Ops.run("ad_spend_sources.test_mapping", c.admin, %{
               env_id: c.env,
               content: Base.encode64(csv),
               column_map: put_in(@map, ["fields", "spend"], %{"column" => "nope"})
             })

    fake = FakeObjectStore.start(:s3, key: "AK", secret: "SK")
    on_exit(fn -> FakeObjectStore.stop(fake) end)
    FakeObjectStore.put(fake, "spendb", "x/2026-09.json", file("json", "2026-09"))
    FakeObjectStore.put(fake, "spendb", "x/2026-10.ndjson", file("ndjson", "2026-10"))

    assert {:ok,
            %{
              input: "object_store",
              file: "x/2026-10.ndjson",
              valid: 2,
              date_range: %{from: "2026-10-01"}
            }} =
             Ops.run("ad_spend_sources.test_mapping", c.admin, %{
               env_id: c.env,
               kind: "object_store",
               file: %{provider: "r2", endpoint: fake.endpoint, bucket: "spendb", prefix: "x/"},
               credentials: %{access_key_id: "AK", secret_access_key: "SK"},
               column_map: @map
             })

    assert Repo.aggregate(Source, :count) == 0

    assert {:ok, []} =
             AdSpend.query(c.t, %{from: "2026-01-01", to: "2026-12-31", group_by: ["date"]})
  end
end
