defmodule Ket.Ops.InsightsExportTest do
  # `insights.export` (15 §6.5–§6.7): SQL sources against real ClickHouse (no render worker needed), the sync and
  # async paths, limits and audit; insight AST sources (masking, SVG, the creator's own exr_ row) need the render
  # worker on workerd and are tagged :workerd. Node-global state (boot ch_url, storage root, Oban): not async.
  use Ket.AnalyticsCase, repo: true, backends: [:clickhouse]

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Analytics.CH.Editor, as: Users
  alias Ket.Audit.Entry
  alias Ket.Ops.Insights.Export
  alias Ket.QueryFixture, as: F
  alias Ket.Scripts.Runtime
  alias Ket.Tenancy.{Member, ProjectGrant}

  @moduletag :tmp_dir
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @secret String.duplicate("k", 64)

  setup_all do
    fx = F.setup_db()
    {:ok, r} = Ch.start_link(F.conn())
    boot = Application.get_env(:ket, :boot, [])

    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(boot,
        ch_url: "http://ket:ket@#{@host}:18123/#{fx.db}",
        secret_key_base: @secret
      )
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    %{fx: fx, r: r}
  end

  setup %{fx: fx, r: r, tmp_dir: tmp} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "prod",
        name: "Prod",
        kind: :production
      })

    {:ok, bin} = Ket.ID.decode(env.id, "env")
    {:ok, uuid} = Ecto.UUID.load(bin)

    F.events(fx, [
      {"x1", 1, "op_event", "2026-03-01 10:00:00", env: uuid, props: %{"email" => "a@x.io"}},
      {"x2", 2, "op_event", "2026-03-01 11:00:00", env: uuid, props: %{"email" => "b@x.io"}},
      {"x3", 2, "=cmd", "2026-03-01 12:00:00", env: uuid}
    ])

    on_exit(fn ->
      {:ok, c} = Ch.start_link(F.conn())
      Users.drop(uuid, database: fx.db, conn: c)
    end)

    member = Repo.insert!(%Member{email: "m@b.c"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    # project_admin: sql:read, pii:read and data:export; viewer: insights:read and sql:read only
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: member.id, role: "project_admin"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})
    actor = fn m -> %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"} end

    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
    )

    Application.put_env(:ket, Ket.Storage, root: tmp)
    Application.put_env(:ket, Ket.Pipelines, read_conn: r, admin_conn: fx.w)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      Application.delete_env(:ket, Ket.Pipelines)
      Application.delete_env(:ket, Export)
    end)

    %{
      env: env,
      prj: p,
      member: actor.(member),
      viewer: actor.(viewer),
      o: [conn: r, admin_conn: fx.w]
    }
  end

  @sql "SELECT event, count() AS n FROM events GROUP BY event ORDER BY event"

  defp export(c, actor, input),
    do: Ops.run("insights.export", actor, Map.put(input, "env_id", c.env.id), c.o)

  defp file(%{content_base64: b64}), do: Base.decode64!(b64)

  defp audits(c) do
    Repo.all(
      from(a in Entry,
        where: a.op == "read:insights.export" and a.env_id == ^c.env.id,
        select: a.changes
      )
    )
  end

  test "registered as the plan says: insights:read, env scope, REST route, read audit" do
    assert {:ok, op} = Ops.fetch("insights.export")

    assert {op.permission, op.scope, op.risk, op.http, op.audit_read} ==
             {"insights:read", :environment, :read,
              {:post, "/api/v1/environments/:env_id/insights/export"}, true}
  end

  test "a SQL source as CSV, JSON and XLSX: typed, defused, linked, one audit row each", c do
    q = %{"sql" => %{"query" => @sql}, "inline" => true}

    assert {:ok, %{status: "done", content_type: "text/csv", rows: 2, truncated: false} = out} =
             export(c, c.member, Map.put(q, "format", "csv"))

    # a text cell that a spreadsheet would run is defused; numbers stay numbers
    assert file(out) == "event,n\r\n'=cmd,1\r\nop_event,2\r\n"
    assert out.url =~ "/api/v1/objects/"
    assert "exr_" <> _ = out.export_id
    assert out.name == "query.csv"

    assert {:ok, json} = export(c, c.member, Map.put(q, "format", "json"))

    assert %{
             "columns" => [
               %{"name" => "event", "type" => "text"},
               %{"name" => "n", "type" => "number"}
             ],
             "rows" => [["=cmd", 1], ["op_event", 2]],
             "truncated" => false
           } = Jason.decode!(file(json))

    assert {:ok, xlsx} =
             export(c, c.member, Map.merge(q, %{"format" => "xlsx", "title" => "By event"}))

    assert xlsx.name == "By event.xlsx"
    {:ok, parts} = :zip.unzip(file(xlsx), [:memory])
    parts = Map.new(parts, fn {name, body} -> {to_string(name), body} end)
    assert parts["xl/worksheets/sheet1.xml"] =~ ~s(<v>2</v>)
    assert parts["xl/worksheets/sheet1.xml"] =~ ~s(t="inlineStr"><is><t xml:space="preserve">=cmd)
    assert parts["xl/workbook.xml"] =~ ~s(name="Query")

    assert parts["xl/worksheets/sheet2.xml"] =~
             @sql |> String.replace("<", "&lt;") |> String.slice(0, 20)

    # one sensitive-read row per export: format, the SQL hash (never the text), rows, outcome
    sha = :sha256 |> :crypto.hash(@sql) |> Base.encode16(case: :lower)
    rows = audits(c)
    assert length(rows) == 3
    assert Enum.all?(rows, &(&1["source"] == [nil, %{"sql_sha256" => sha}]))

    assert Enum.map(rows, & &1["format"]) |> Enum.sort() == [
             [nil, "csv"],
             [nil, "json"],
             [nil, "xlsx"]
           ]

    refute Jason.encode!(rows) =~ "GROUP BY"

    # the creator's file is its exr_ row: listed and downloadable again
    assert {:ok, %{status: :succeeded, format: :csv, rows: 2, source_kind: "insight_file"}} =
             Ops.run("exports.get_adhoc", c.member, %{env_id: c.env.id, id: out.export_id})
  end

  test "SQL needs sql:read and pii:read; one source; png/pdf, size and zone are checked", c do
    assert {:error, %Error{code: :forbidden, message: "raw SQL results need pii:read"}} =
             export(c, c.viewer, %{"sql" => %{"query" => @sql}, "format" => "csv"})

    assert {:error, %Error{code: :invalid_input}} = export(c, c.member, %{"format" => "csv"})

    assert {:error, %Error{code: :invalid_input}} =
             export(c, c.member, %{
               "sql" => %{"query" => @sql},
               "ast" => %{"kind" => "trends"},
               "format" => "csv"
             })

    for f <- ["png", "pdf"] do
      assert {:error, %Error{code: :unavailable}} =
               export(c, c.member, %{"sql" => %{"query" => @sql}, "format" => f})
    end

    assert {:error,
            %Error{code: :invalid_input, message: "width × height × scale² is over 40 megapixels"}} =
             export(c, c.member, %{
               "sql" => %{"query" => @sql},
               "format" => "svg",
               "width" => 4096,
               "height" => 4096,
               "scale" => 3
             })

    assert {:error, %Error{code: :invalid_input}} =
             export(c, c.member, %{
               "sql" => %{"query" => @sql},
               "format" => "csv",
               "timezone" => "Mars/Base"
             })

    # nothing failed was exported, so nothing is audited
    assert audits(c) == []
  end

  test "the row limit truncates with a marker; async exports run in the ad-hoc job", c do
    Application.put_env(:ket, Export, max_rows: 1)

    assert {:ok, %{rows: 1, truncated: true} = out} =
             export(c, c.member, %{
               "sql" => %{"query" => @sql},
               "format" => "json",
               "inline" => true
             })

    assert %{"rows" => [["=cmd", 1]], "truncated" => true} = Jason.decode!(file(out))

    Application.delete_env(:ket, Export)

    assert {:ok, %{status: "running", export_id: id, name: "query.csv"}} =
             export(c, c.member, %{
               "sql" => %{"query" => @sql},
               "format" => "csv",
               "async" => true
             })

    assert {:ok, %{status: :pending}} =
             Ops.run("exports.get_adhoc", c.member, %{env_id: c.env.id, id: id})

    Ket.Pipelines.perform_adhoc(id, 1, 1)

    assert {:ok, %{status: :succeeded, rows: 2, format: :csv}} =
             Ops.run("exports.get_adhoc", c.member, %{env_id: c.env.id, id: id})

    assert {:ok, %{url: url}} = Ops.run("exports.download", c.member, %{env_id: c.env.id, id: id})
    assert url =~ "/api/v1/objects/"

    assert [%{"outcome" => [nil, "done"]}, %{"outcome" => [nil, "running"]}] =
             Enum.sort_by(audits(c), & &1["outcome"])
  end

  test "sql_table types numbers and zoned times; long shape keeps the keys" do
    t =
      Export.sql_table(%{
        columns: [
          %{name: "d", type: "Nullable(DateTime64(3, 'Europe/Rome'))"},
          %{name: "n", type: "UInt64"},
          %{name: "f", type: "Float64"},
          %{name: "s", type: "LowCardinality(String)"}
        ],
        rows: [
          ["2026-03-01 10:00:00.000", "18446744073709551615", 1.5, "x"],
          [nil, 2, "0.25", nil]
        ]
      })

    assert t["columns"] |> Enum.map(& &1["type"]) == ["time", "number", "number", "text"]

    assert t["rows"] == [
             [1_772_355_600, 18_446_744_073_709_551_615, 1.5, "x"],
             [nil, 2, 0.25, nil]
           ]

    wide = %{
      "columns" => [
        %{"name" => "Time", "type" => "time"},
        %{"name" => "a", "type" => "number"},
        %{"name" => "b", "type" => "number"}
      ],
      "rows" => [[1, 10, 20]]
    }

    assert Export.long(wide) == %{
             "columns" => [
               %{"name" => "Time", "type" => "time"},
               %{"name" => "Series", "type" => "text"},
               %{"name" => "Value", "type" => "number"}
             ],
             "rows" => [[1, "a", 10], [1, "b", 20]]
           }
  end

  test "store: false returns the file inline only: no exr_ row, no link; it needs inline", c do
    q = %{"sql" => %{"query" => @sql}, "format" => "json", "store" => false}

    assert {:error, %Error{code: :invalid_input}} = export(c, c.member, q)
    assert {:ok, out} = export(c, c.member, Map.put(q, "inline", true))
    assert %{status: "done", rows: 2, name: "query.json"} = out
    refute Map.has_key?(out, :export_id) or Map.has_key?(out, :url)
    assert %{"rows" => [["=cmd", 1], ["op_event", 2]]} = Jason.decode!(file(out))
    assert Repo.aggregate(Ket.Pipelines.AdhocExport, :count) == 0
    assert [_] = audits(c)
  end

  test "the inline sql source takes the doris dialect" do
    assert "doris" in Export.Input.schema().properties.sql.properties.dialect.enum
  end

  test "an unmasked insight file needs pii:read to download, even with data:export", c do
    assert {:ok, out} = export(c, c.member, %{"sql" => %{"query" => @sql}, "format" => "csv"})
    no_pii = %{c.member | scopes: ["data:export", "insights:read"]}

    assert {:error, %Error{code: :forbidden}} =
             Ops.run("exports.download", no_pii, %{env_id: c.env.id, id: out.export_id})

    assert {:ok, %{url: _}} =
             Ops.run("exports.download", c.member, %{env_id: c.env.id, id: out.export_id})
  end

  test "masking covers correlation rows of PII-tagged properties, not only breakdowns" do
    spec = %{
      "mask" => ["email"],
      "source" => %{"type" => "ast", "query" => %{"kind" => "funnel_correlation"}}
    }

    result = %{
      kind: "funnel_correlation",
      results: [
        %{scope: "user", prop: "email", value: "a@x.io", breakdown: nil},
        %{scope: "user", prop: "plan", value: "pro", breakdown: nil},
        %{scope: "user", prop: "email", value: "b@x.io", breakdown: nil},
        %{scope: "user", prop: "email", value: "a@x.io", breakdown: nil},
        %{event: "signup", breakdown: nil}
      ]
    }

    assert Enum.map(Export.mask(result, spec).results, &(&1[:value] || &1[:event])) ==
             ["[pii 1]", "pro", "[pii 2]", "[pii 1]", "signup"]

    # a breakdown on a PII-tagged property is masked too; on another property it is not
    bd = %{results: [%{prop: "plan", value: "pro", breakdown: "a@x.io"}]}
    on = put_in(spec, ["source", "query", "breakdown"], %{"prop" => "email"})
    off = put_in(spec, ["source", "query", "breakdown"], %{"prop" => "plan"})
    assert [%{breakdown: "[pii 1]", value: "pro"}] = Export.mask(bd, on).results
    assert [%{breakdown: "a@x.io"}] = Export.mask(bd, off).results
  end

  test "sql_table types DuckDB names and DST-ambiguous times; Doris and Interval stay text" do
    t =
      Export.sql_table(%{
        columns: [
          %{name: "a", type: "BIGINT"},
          %{name: "b", type: "DOUBLE"},
          %{name: "c", type: "DECIMAL(18,3)"},
          %{name: "d", type: "TIMESTAMP WITH TIME ZONE"},
          %{name: "e", type: "DATE"},
          %{name: "f", type: "UHUGEINT"},
          %{name: "g", type: "IntervalDay"},
          %{name: "h", type: "TIME"},
          %{name: "i", type: ""}
        ],
        rows: [
          ["1", "1.5", "2.250", "2026-01-01 00:00:00", "2026-01-01", "3", "1", "10:00:00", "x"]
        ]
      })

    assert Enum.map(t["columns"], & &1["type"]) ==
             ~w(number number number time time number text text text)

    assert t["rows"] == [
             [1, 1.5, 2.25, 1_767_225_600, 1_767_225_600, 3, "1", "10:00:00", "x"]
           ]

    # Europe/Rome falls back at 03:00 CEST on 2026-10-25: the two 02:00 buckets are an hour apart; the skipped
    # 02:30 of 2026-03-29 is the instant after the gap
    z = %{name: "t", type: "DateTime('Europe/Rome')"}

    assert Export.sql_table(%{
             columns: [z],
             rows: [["2026-10-25 02:00:00"], ["2026-10-25 02:00:00"], ["2026-03-29 02:30:00"]]
           })["rows"] == [[1_792_886_400], [1_792_890_000], [1_774_746_000]]
  end

  describe "insight sources (render worker)" do
    @describetag :workerd

    setup do
      dir = Path.join(System.tmp_dir!(), "ket-export-e2e-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf(dir) end)

      env =
        Map.merge(
          %{
            "KET_WORKERD_PROCS" => "1",
            "KET_SCRIPTS_SANDBOX_PROCS" => "1",
            "KET_WORKERD_MODE" => "nocgroup"
          },
          Map.take(System.get_env(), ["KET_WORKERD_BIN"])
        )

      me = self()
      id = make_ref()

      :telemetry.attach(
        id,
        [:ket, :scripts, :proc, :ready],
        fn _, _, _, _ -> send(me, :proc_ready) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      {:ok, boot} = Ket.Config.from_env(env)
      start_supervised!({Runtime, Keyword.put(boot, :runtime_dir, dir)})
      # the default and the sandbox process
      for _ <- 1..2, do: assert_receive(:proc_ready, 10_000)
      :ok
    end

    @ast %{
      "kind" => "trends",
      "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-01"},
      "interval" => "day",
      "series" => [%{"event" => "op_event"}],
      "breakdown" => %{"scope" => "event", "prop" => "email"}
    }

    test "a breakdown on a PII-tagged property is masked without pii:read, in CSV and SVG", c do
      {:ok, _, _} = Ket.Events.update_property(c.prj.id, "email", %{pii: "hash"})

      {:ok, saved} =
        Ops.run("insights.create", c.member, %{
          "project_id" => c.prj.id,
          "name" => "By email",
          "query" => Map.put(@ast, "viz", %{"type" => "bar"})
        })

      input = %{
        "insight_id" => saved.id,
        "format" => "csv",
        "inline" => true,
        "timezone" => "UTC"
      }

      assert {:ok, raw} = export(c, c.member, input)
      assert file(raw) =~ "a@x.io"
      assert raw.name == "By email.csv"

      assert {:ok, masked} = export(c, c.viewer, input)
      csv = file(masked)
      refute csv =~ "@x.io"
      assert csv =~ "[pii 1]" and csv =~ "[pii 2]"

      assert {:ok, %{content_type: "image/svg+xml"} = svg} =
               export(c, c.viewer, Map.merge(input, %{"format" => "svg", "theme" => "dark"}))

      assert file(svg) =~ ~r/\A<svg/
      refute file(svg) =~ "@x.io"

      # long shape: one row per (bucket, series)
      assert {:ok, long} =
               export(c, c.member, Map.merge(input, %{"format" => "json", "shape" => "long"}))

      assert %{"columns" => [_, %{"name" => "Series"}, %{"name" => "Value"}], "rows" => [_, _]} =
               Jason.decode!(file(long))

      # the viewer has no data:export but reads its own file's row
      assert {:ok, %{status: :succeeded}} =
               Ops.run("exports.get_adhoc", c.viewer, %{env_id: c.env.id, id: masked.export_id})

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("exports.get_adhoc", c.viewer, %{env_id: c.env.id, id: raw.export_id})

      assert [%{"insight_id" => _}] =
               audits(c) |> Enum.map(&List.last(&1["source"])) |> Enum.uniq()
    end

    test "an AST source with variables; a table viz draws no SVG", c do
      ast = Map.delete(@ast, "breakdown")

      assert {:ok, %{rows: 2} = out} =
               export(c, c.viewer, %{
                 "ast" => ast,
                 "variables" => %{"date_from" => "2026-03-01", "date_to" => "2026-03-02"},
                 "format" => "json",
                 "inline" => true
               })

      # two days: the variables widened the saved range
      assert %{"rows" => [[_, 2], [_, 0]]} = Jason.decode!(file(out))

      assert {:error, %Error{code: :invalid_input}} =
               export(c, c.viewer, %{
                 "ast" => ast,
                 "viz" => %{"type" => "table"},
                 "format" => "svg"
               })
    end
  end
end
