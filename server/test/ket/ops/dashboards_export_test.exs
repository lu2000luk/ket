defmodule Ket.Ops.DashboardsExportTest do
  # `dashboards.export` (15 §6.1, §6.6, §6.7; #289): a 20-tile fixture dashboard of SQL query tiles (real
  # ClickHouse, no render worker: their charts fall back to tables in the SVG), text and widget tiles, as XLSX and
  # SVG; hidden tiles, the background job, audit and the checks. Node-global state (boot ch_url, storage, Oban).
  use Ket.AnalyticsCase, repo: true, backends: [:clickhouse]

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Analytics.CH.Editor, as: Users
  alias Ket.Audit.Entry
  alias Ket.Insights.Dashboards
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}

  @moduletag :tmp_dir
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @secret String.duplicate("k", 64)
  @sql "SELECT event, count() AS n FROM events GROUP BY event ORDER BY event"
  @long "Signups by event over the last thirty days"

  # xmerl (OTP) checks the SVG is well-formed; Mix keeps undeclared OTP apps off the code path
  setup_all do
    Mix.ensure_application!(:xmerl)
    :ok
  end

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
      {"x1", 1, "op_event", "2026-03-01 10:00:00", env: uuid},
      {"x2", 2, "op_event", "2026-03-01 11:00:00", env: uuid},
      {"x3", 2, "=cmd", "2026-03-01 12:00:00", env: uuid}
    ])

    on_exit(fn ->
      {:ok, c} = Ch.start_link(F.conn())
      Users.drop(uuid, database: fx.db, conn: c)
    end)

    member = Repo.insert!(%Member{email: "m@b.c"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})

    # project_admin: sql:read and pii:read, no audit:read (org level); viewer: no pii:read, so no raw SQL tiles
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
    end)

    # 20 tiles: 17 SQL query tiles (two long titles that meet at 31 characters), text, the projects widget and the
    # audit widget (org-level audit:read: hidden from both members)
    sql =
      for i <- 1..17 do
        title =
          case i do
            1 -> @long <> " A"
            2 -> @long <> " B"
            _ -> "Tile #{i}"
          end

        %{
          "type" => "query",
          "title" => title,
          "query" => %{"kind" => "sql", "query" => @sql},
          "w" => 6,
          "h" => 3
        }
      end

    tiles =
      sql ++
        [
          %{
            "type" => "text",
            "title" => "Notes",
            "text" => "# Weekly\nAll <good> & green",
            "w" => 12,
            "h" => 1
          },
          %{
            "type" => "widget",
            "widget" => "onboarding.checklist",
            "title" => "Setup",
            "w" => 6,
            "h" => 2
          },
          %{
            "type" => "widget",
            "widget" => "audit.recent",
            "title" => "Recent changes",
            "w" => 6,
            "h" => 2
          }
        ]

    {:ok, d} = Dashboards.create(p.id, %{name: "Growth", tiles: tiles}, member.id)

    %{env: env, prj: p, d: d, member: actor.(member), viewer: actor.(viewer)}
  end

  defp export(c, actor, input),
    do:
      Ops.run(
        "dashboards.export",
        actor,
        Map.merge(%{"env_id" => c.env.id, "id" => c.d.id}, input)
      )

  defp parts(b64) do
    {:ok, parts} = :zip.unzip(Base.decode64!(b64), [:memory])
    Map.new(parts, fn {name, body} -> {to_string(name), body} end)
  end

  defp sheets(parts),
    do:
      Regex.scan(~r/<sheet name="([^"]+)"/, parts["xl/workbook.xml"], capture: :all_but_first)
      |> List.flatten()

  defp audits(c),
    do:
      Repo.all(
        from(a in Entry,
          where: a.op == "read:dashboards.export" and a.env_id == ^c.env.id,
          select: a.changes
        )
      )

  test "registered as the plan says: insights:read, env scope, REST route, read audit" do
    assert {:ok, op} = Ops.fetch("dashboards.export")

    assert {op.permission, op.scope, op.risk, op.http, op.audit_read} ==
             {"insights:read", :environment, :read,
              {:post, "/api/v1/environments/:env_id/dashboards/:id/export"}, true}
  end

  test "XLSX: a sheet per tile with data, named by title, plus Query; unreadable tiles are left out",
       c do
    assert {:ok,
            %{status: "done", tiles: 19, hidden: ["Recent changes"], name: "Growth.xlsx"} = out} =
             export(c, c.member, %{"format" => "xlsx", "wait" => true, "inline" => true})

    p = parts(out.content_base64)
    names = sheets(p)

    # 17 SQL tiles and the widget have data; the text tile has none; Query last
    assert length(names) == 19
    assert List.last(names) == "Query"
    assert "Setup" in names and "Tile 3" in names and "Tile 17" in names
    refute "Notes" in names or "Recent changes" in names
    assert Enum.all?(names, &(String.length(&1) <= 31))
    assert length(Enum.uniq_by(names, &String.downcase/1)) == length(names)
    assert Enum.at(names, 0) == String.slice(@long, 0, 31)
    refute Enum.at(names, 1) == Enum.at(names, 0)

    # the data: typed numbers, a formula-looking event stays text
    assert p["xl/worksheets/sheet3.xml"] =~ "op_event"
    assert p["xl/worksheets/sheet3.xml"] =~ ~s(<is><t xml:space="preserve">=cmd)
    query = p["xl/worksheets/sheet19.xml"]
    assert query =~ "Growth" and query =~ "Recent changes"

    # one sensitive-read audit row: format, the dashboard, counts, never data
    assert [a] = audits(c)
    assert a["format"] == [nil, "xlsx"]
    assert a["source"] == [nil, %{"dashboard_id" => c.d.id, "view_key" => nil}]
    assert a["hidden"] == [nil, 1]
    assert a["outcome"] == [nil, "done"]
    refute Jason.encode!(a) =~ "op_event"

    # the caller's file is an exr_ row of kind dashboard_file
    assert {:ok, %{status: :succeeded, source_kind: "dashboard_file", rows: rows}} =
             Ops.run("exports.get_adhoc", c.member, %{env_id: c.env.id, id: out.export_id})

    assert rows == 17 * 2 + 1
  end

  test "a viewer without pii:read gets no raw SQL tiles: they are listed as hidden", c do
    assert {:ok, %{status: "done", tiles: 2, hidden: hidden} = out} =
             export(c, c.viewer, %{"format" => "svg", "wait" => true, "inline" => true})

    assert length(hidden) == 18
    assert "Recent changes" in hidden and "Tile 9" in hidden

    svg = Base.decode64!(out.content_base64)
    assert svg =~ "<svg"
    assert svg =~ ">Growth<"
    assert svg =~ "Hidden: "
    assert svg =~ "All &lt;good&gt; &amp; green"
    refute svg =~ "op_event"
    assert {_doc, []} = :xmerl_scan.string(:binary.bin_to_list(svg), quiet: true)
  end

  test "SVG: the whole grid as one image, tables where no chart is drawn", c do
    assert {:ok, %{status: "done", content_type: "image/svg+xml"} = out} =
             export(c, c.member, %{
               "format" => "svg",
               "theme" => "dark",
               "variables" => %{"range" => "30d"},
               "wait" => true,
               "inline" => true
             })

    svg = Base.decode64!(out.content_base64)
    assert svg =~ ">op_event<"
    assert svg =~ "30d"
    assert svg =~ "#0c0a09"

    # written in the call, no job queued: a racing job would delete the file the row points at
    assert adhoc_jobs(out.export_id) == []

    assert {:ok, %{url: _}} =
             Ops.run("exports.download", c.member, %{env_id: c.env.id, id: out.export_id})
  end

  test "always in the background: queued, then written by the ad-hoc job", c do
    assert {:ok, %{status: "running", export_id: id, tiles: 19}} =
             export(c, c.member, %{"format" => "xlsx"})

    assert {:ok, %{status: :pending}} =
             Ops.run("exports.get_adhoc", c.member, %{env_id: c.env.id, id: id})

    assert [_] = adhoc_jobs(id)
    Ket.Pipelines.perform_adhoc(id, 1, 1)

    assert {:ok, %{status: :succeeded, format: :xlsx}} =
             Ops.run("exports.get_adhoc", c.member, %{env_id: c.env.id, id: id})

    assert {:ok, %{url: url}} = Ops.run("exports.download", c.member, %{env_id: c.env.id, id: id})
    assert url =~ "/api/v1/objects/"
    assert [%{"outcome" => [nil, "running"]}] = audits(c)
  end

  test "pdf and png wait for the image step; an image over 16 384 px, a bad zone and inline alone are refused",
       c do
    for f <- ["pdf", "png"] do
      assert {:error, %Error{code: :unavailable}} = export(c, c.member, %{"format" => f})
    end

    tall = for _ <- 1..50, do: %{"type" => "text", "text" => "x", "w" => 12, "h" => 8}
    {:ok, big} = Dashboards.create(c.prj.id, %{name: "Tall", tiles: tall}, c.member.id)

    assert {:error, %Error{code: :invalid_input, message: m}} =
             export(c, c.member, %{"id" => big.id, "format" => "svg"})

    assert m =~ "16384 px"
    # the same dashboard is fine as a workbook
    assert {:ok, %{status: "running"}} =
             export(c, c.member, %{"id" => big.id, "format" => "xlsx"})

    assert {:error, %Error{code: :invalid_input}} =
             export(c, c.member, %{"format" => "xlsx", "timezone" => "Mars/Base"})

    assert {:error, %Error{code: :invalid_input}} =
             export(c, c.member, %{"format" => "xlsx", "inline" => true})

    assert {:error, %Error{code: :not_found}} =
             export(c, c.member, %{"id" => "dsh_01h455vb4pex5vsknk084sn02q", "format" => "xlsx"})
  end

  test "a view exports by its key, as the caller's layout", c do
    assert {:ok, %{status: "running", name: "Overview.xlsx", tiles: n}} =
             export(c, c.member, %{"id" => "overview", "format" => "xlsx"})

    assert n > 0
    assert [%{"source" => [nil, %{"view_key" => "overview"}]}] = audits(c)
  end

  test "widget results become tables: the first list of rows, else the object as one row" do
    alias Ket.Ops.Dashboards.Export

    assert {:table,
            [%{"name" => "count", "type" => "number"}, %{"name" => "event", "type" => "text"}],
            [[2, "a"], [nil, "b"]], false} =
             Export.table(%{
               "meta" => %{"x" => 1},
               "rows" => [%{"event" => "a", "count" => 2}, %{"event" => "b"}]
             })

    assert {:table, [%{"name" => "id"}, %{"name" => "name"}], [["prj_1", "App"]], false} =
             Export.table(%{"id" => "prj_1", "name" => "App", "settings" => %{}})

    # a dashboard file keeps at most 10 000 rows per tile (memory bound over up to 50 tiles)
    assert {:table, _, rows, true} = Export.table(for(i <- 1..10_001, do: %{"n" => i}))
    assert length(rows) == 10_000
  end

  defp adhoc_jobs(id),
    do: Enum.filter(Ket.Repo.all(Oban.Job), &(&1.worker =~ "Jobs.Adhoc" and &1.args["id"] == id))
end
