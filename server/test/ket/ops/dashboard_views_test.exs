defmodule Ket.Ops.DashboardViewsTest do
  # 15 §5 views as built for the Overview (owner item 3o): resolution personal → project → default, insights:admin
  # for the shared layout, hidden tiles left out and kept on save, reset, "Use as Overview", the widget catalog
  use Ket.RepoCase, async: true

  alias Ket.{Actor, Authz, Error, Ops, Tenancy}
  alias Ket.Insights.{Dashboards, Views, Widgets}
  alias Ket.Insights.Views.Defaults
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    actor = fn role, level ->
      mem = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c"})

      if level == :org,
        do: Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: role}),
        else: Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: role})

      %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    end

    %{
      p: p,
      owner: actor.("owner", :org),
      padmin: actor.("project_admin", :project),
      dev: actor.("developer", :project),
      analyst: actor.("analyst", :project),
      viewer: actor.("viewer", :project)
    }
  end

  defp run(c, who, op, params),
    do: Ops.run(op, Map.fetch!(c, who), Map.put(params, "project_id", c.p.id))

  defp ids(%{tiles: tiles}), do: Enum.map(tiles, & &1["id"])

  test "the default layout, with tiles the caller may not read left out", c do
    assert {:ok, %{source: "default", id: nil, version: 1, hidden_tiles: 0} = v} =
             run(c, :owner, "dashboards.view", %{"view_key" => "overview"})

    assert ids(v) == ~w(kpis top_events top_issues activity)

    # audit:read is org-level: a project admin does not get the activity tile
    assert {:ok, %{hidden_tiles: 1} = v} =
             run(c, :padmin, "dashboards.view", %{"view_key" => "overview"})

    assert ids(v) == ~w(kpis top_events top_issues)

    assert {:error, %Error{code: :not_found}} =
             run(c, :owner, "dashboards.view", %{"view_key" => "nope"})

    assert {:ok, %{views: views}} = run(c, :viewer, "dashboards.views", %{})
    assert Enum.map(views, & &1.view_key) == Defaults.keys()
    assert %{source: "default", shape: "page"} = Enum.find(views, &(&1.view_key == "overview"))
    assert %{shape: "band"} = Enum.find(views, &(&1.view_key == "flags"))
  end

  test "the default web layout has the Cap block only where a cap integration is installed", c do
    {:ok, env} =
      Tenancy.create_environment(%{project_id: c.p.id, slug: "p", name: "P", kind: :production})

    view = fn ->
      {:ok, v} =
        run(c, :owner, "dashboards.view", %{"view_key" => "web", "include_default" => true})

      assert v.hidden_tiles == 0
      assert Enum.map(v.default.tiles, & &1["id"]) == ids(v)
      ids(v)
    end

    tiles = fn ->
      {:ok, out} =
        Ops.run(
          "dashboards.run",
          c.owner,
          %{"env_id" => env.id, "id" => "web", "wait_ms" => 0},
          call: fn _op, _actor, _input -> {:ok, %{}} end
        )

      Enum.map(out.tiles, & &1.id)
    end

    refute "cap" in view.()
    refute "cap" in tiles.()

    {:ok, _, _} =
      Ket.Integrations.create(
        %{org_id: c.p.org_id, project_id: c.p.id},
        %{
          kind: "cap",
          name: "cap",
          credentials: %{
            "share_link" => "https://cap.example.com/share/#{String.duplicate("a", 32)}"
          }
        },
        "test"
      )

    assert "cap" in view.()
    assert "cap" in tiles.()
  end

  test "personal → project → default; the shared layout needs insights:admin", c do
    shared = [%{"id" => "kpis", "type" => "widget", "widget" => "kpi_strip", "w" => 12, "h" => 4}]

    assert {:error, %Error{code: :forbidden}} =
             run(c, :viewer, "dashboards.view_save", %{
               "view_key" => "overview",
               "scope" => "project",
               "tiles" => shared
             })

    assert {:ok, %{source: "project", project_customized: true} = v} =
             run(c, :owner, "dashboards.view_save", %{
               "view_key" => "overview",
               "scope" => "project",
               "tiles" => shared
             })

    assert ids(v) == ["kpis"]

    assert {:ok, %{source: "project"}} =
             run(c, :viewer, "dashboards.view", %{"view_key" => "overview"})

    note = %{"id" => "note", "type" => "text", "text" => "mine"}

    assert {:ok, %{source: "personal", tiles: [%{"id" => "note", "w" => 6}]}} =
             run(c, :viewer, "dashboards.view_save", %{
               "view_key" => "overview",
               "scope" => "personal",
               "tiles" => [note]
             })

    # the others keep the shared layout
    assert {:ok, %{source: "project"}} =
             run(c, :padmin, "dashboards.view", %{"view_key" => "overview"})

    assert {:ok, %{source: "project"} = v} =
             run(c, :viewer, "dashboards.view_reset", %{
               "view_key" => "overview",
               "scope" => "personal"
             })

    assert ids(v) == ["kpis"]

    assert {:error, %Error{code: :forbidden}} =
             run(c, :viewer, "dashboards.view_reset", %{
               "view_key" => "overview",
               "scope" => "project"
             })

    assert {:ok, %{source: "default", project_customized: false}} =
             run(c, :owner, "dashboards.view_reset", %{
               "view_key" => "overview",
               "scope" => "project"
             })

    # view rows are not dashboards
    assert {:ok, %{dashboards: []}} = run(c, :owner, "dashboards.list", %{})
  end

  test "saving for everyone drops the saver's own layout", c do
    tiles = [%{"id" => "kpis", "type" => "widget", "widget" => "kpi_strip"}]
    save = &run(c, :owner, "dashboards.view_save", Map.merge(%{"view_key" => "overview"}, &1))

    assert {:ok, %{source: "personal"}} = save.(%{"scope" => "personal", "tiles" => tiles})
    assert {:ok, %{source: "project"}} = save.(%{"scope" => "project", "tiles" => tiles})
    assert Dashboards.view_row(c.p.id, "overview", c.owner.id) == nil
  end

  test "tiles the saver cannot see stay where they were", c do
    # the project admin sees kpis, top_events, top_issues (not activity) and keeps only top_issues
    assert {:ok, %{tiles: [%{"id" => "top_issues"}], hidden_tiles: 1}} =
             run(c, :padmin, "dashboards.view_save", %{
               "view_key" => "overview",
               "scope" => "project",
               "tiles" => [
                 %{"id" => "top_issues", "type" => "widget", "widget" => "issues.top_unresolved"}
               ]
             })

    assert {:ok, v} = run(c, :owner, "dashboards.view", %{"view_key" => "overview"})
    assert ids(v) == ~w(top_issues activity)

    assert Views.merge_hidden(
             [%{"id" => "a"}],
             [%{"id" => "x"}, %{"id" => "a"}, %{"id" => "y"}],
             &(&1["id"] == "a")
           ) ==
             [%{"id" => "x"}, %{"id" => "a"}, %{"id" => "y"}]
  end

  test "restore_id puts back a reset layout whole, with the tiles the restorer cannot see", c do
    tiles = [
      %{"id" => "activity", "type" => "widget", "widget" => "audit.recent"},
      %{"id" => "kpis", "type" => "widget", "widget" => "kpi_strip"}
    ]

    {:ok, %{id: id}} =
      run(c, :owner, "dashboards.view_save", %{
        "view_key" => "overview",
        "scope" => "project",
        "tiles" => tiles
      })

    restore = fn scope ->
      run(c, :padmin, "dashboards.view_save", %{
        "view_key" => "overview",
        "scope" => scope,
        "restore_id" => id
      })
    end

    assert {:error, %Error{code: :not_found}} = restore.("project")

    assert {:ok, %{source: "default"}} =
             run(c, :padmin, "dashboards.view_reset", %{
               "view_key" => "overview",
               "scope" => "project"
             })

    assert {:error, %Error{code: :not_found}} = restore.("personal")
    assert {:ok, %{source: "project", hidden_tiles: 1}} = restore.("project")
    assert {:ok, v} = run(c, :owner, "dashboards.view", %{"view_key" => "overview"})
    assert ids(v) == ~w(activity kpis)

    assert {:error, %Error{code: :invalid_input}} =
             run(c, :owner, "dashboards.view_save", %{
               "view_key" => "overview",
               "scope" => "project",
               "tiles" => [],
               "restore_id" => id
             })
  end

  test "dashboards leave out the tiles the caller cannot see, and writes keep them", c do
    {:ok, d} =
      run(c, :owner, "dashboards.create", %{
        "name" => "D",
        "tiles" => [
          %{"id" => "activity", "type" => "widget", "widget" => "audit.recent"},
          %{"id" => "note", "type" => "text", "text" => "hi"}
        ]
      })

    get = &run(c, &1, "dashboards.get", %{"id" => d.id})
    assert {:ok, %{hidden_tiles: 1} = seen} = get.(:padmin)
    assert ids(seen) == ["note"]

    assert {:ok, %{hidden_tiles: 1}} =
             run(c, :padmin, "dashboards.layout_update", %{
               "id" => d.id,
               "layout" => [%{"id" => "note", "w" => 12}]
             })

    assert {:ok, %{hidden_tiles: 0, tiles: [%{"id" => "activity"}, %{"id" => "note", "w" => 12}]}} =
             get.(:owner)

    assert {:ok, _} =
             run(c, :padmin, "dashboards.update", %{
               "id" => d.id,
               "tiles" => [%{"id" => "n2", "type" => "text", "text" => "new"}]
             })

    assert {:ok, seen} = get.(:owner)
    assert ids(seen) == ~w(activity n2)
    assert {:ok, %{dashboards: [%{hidden_tiles: 1}]}} = run(c, :padmin, "dashboards.list", %{})
  end

  test "Use as Overview copies a dashboard; conflicts on expected_updated_at", c do
    {:ok, d} =
      run(c, :owner, "dashboards.create", %{
        "name" => "Mine",
        "tiles" => [%{"id" => "n1", "type" => "text", "text" => "hi"}],
        "variables" => %{"range" => "30d"}
      })

    assert {:ok, %{variables: %{"range" => "30d"}, updated_at: at} = v} =
             run(c, :owner, "dashboards.view_save", %{
               "view_key" => "overview",
               "scope" => "project",
               "from_dashboard_id" => d.id
             })

    assert ids(v) == ["n1"]

    assert {:ok, _} =
             run(c, :owner, "dashboards.view_save", %{
               "view_key" => "overview",
               "scope" => "project",
               "tiles" => [],
               "expected_updated_at" => DateTime.to_iso8601(at)
             })

    assert {:error, %Error{code: :conflict}} =
             run(c, :owner, "dashboards.view_save", %{
               "view_key" => "overview",
               "scope" => "project",
               "tiles" => [],
               "expected_updated_at" => DateTime.to_iso8601(at)
             })

    assert {:error, %Error{code: :invalid_input}} =
             run(c, :owner, "dashboards.view_save", %{
               "view_key" => "overview",
               "scope" => "personal"
             })
  end

  test "widget and query tiles are checked on any dashboard", c do
    create = &run(c, :owner, "dashboards.create", %{"name" => "D", "tiles" => [&1]})

    assert {:ok, %{tiles: [%{"type" => "widget", "w" => 12}]}} =
             create.(%{"type" => "widget", "widget" => "events.top", "config" => %{"limit" => 5}})

    assert {:ok, _} =
             create.(%{
               "type" => "query",
               "query" => %{
                 "kind" => "trends",
                 "date_range" => %{"from" => "-28d"},
                 "series" => [%{"event" => "$pageview"}]
               },
               "lock" => %{"range" => "28d"}
             })

    for bad <- [
          %{"type" => "widget", "widget" => "nope"},
          %{"type" => "widget", "widget" => "events.top", "config" => %{"limit" => 500}},
          %{"type" => "widget", "widget" => "kpi"},
          %{"type" => "widget", "widget" => "kpi_strip", "config" => %{"metrics" => ["nope"]}},
          %{"type" => "widget", "widget" => "ai.spend_by"},
          %{"type" => "query", "query" => %{"kind" => "sql", "query" => ""}},
          %{"type" => "widget", "widget" => "events.top", "insight_id" => "ins_x"},
          %{"type" => "query", "query" => %{"kind" => "nope"}},
          %{"type" => "query", "query" => %{"kind" => "trends"}, "lock" => %{"range" => 7}}
        ] do
      assert {:error, %Error{code: :invalid_input}} = create.(bad), inspect(bad)
    end
  end

  test "the widget catalog says what the caller may read", c do
    assert {:ok, %{widgets: ws}} = run(c, :padmin, "dashboards.widgets", %{})
    by = Map.new(ws, &{&1.key, &1})
    assert %{available: true, permissions: ["events:read"]} = by["events.top"]
    assert %{available: false} = by["audit.recent"]
    assert Widgets.permissions("kpi", %{"metric" => "ai_spend"}) == ["ai:read"]
  end

  test "every default tile is a valid tile with known permissions", c do
    assert Defaults.keys() ==
             ~w(ai ai_spend experiments feedback flags overview releases reliability revenue web)

    for key <- Defaults.keys() do
      {:ok, d} = Defaults.fetch(key)
      assert d.shape in ["page", "band"]
      if d.shape == "band", do: assert(Views.rows(d.tiles) <= 2, key)

      assert {:ok, row} =
               Dashboards.put_view(c.p.id, key, nil, %{name: d.name, tiles: d.tiles}, nil)

      assert length(row.tiles) == length(d.tiles)
      assert length(Enum.uniq_by(d.tiles, & &1["id"])) == length(d.tiles)

      for %{"type" => "widget"} = t <- d.tiles do
        perms = Widgets.permissions(t["widget"], t["config"] || %{})
        assert perms != []
        assert Enum.all?(perms, &Authz.valid?/1), inspect(perms)
      end
    end
  end

  test "a band holds at most two rows; a member's area layout resolves like the Overview's", c do
    wide = for i <- 1..3, do: %{"id" => "n#{i}", "type" => "text", "text" => "x", "w" => 12}
    save = &run(c, :viewer, "dashboards.view_save", Map.put(&1, "scope", "personal"))

    assert {:error, %Error{code: :invalid_input}} =
             save.(%{"view_key" => "flags", "tiles" => wide})

    assert {:ok, %{source: "personal", shape: "band"}} =
             save.(%{"view_key" => "flags", "tiles" => Enum.take(wide, 2)})

    assert {:ok, %{source: "default"}} =
             run(c, :padmin, "dashboards.view", %{"view_key" => "flags"})

    # a page has no row limit
    assert {:ok, %{source: "personal"}} = save.(%{"view_key" => "web", "tiles" => wide})
    assert Views.rows([%{"w" => 6}, %{"w" => 6}, %{"w" => 7}, %{"w" => 5}, %{"w" => 1}]) == 3
  end

  test "SQL tiles need sql:read and pii:read to be seen", c do
    {:ok, %{id: ins}} =
      run(c, :owner, "insights.create", %{
        "name" => "Orders",
        "query" => %{"kind" => "sql", "query" => "SELECT count() AS orders FROM events"}
      })

    {:ok, d} =
      run(c, :owner, "dashboards.create", %{
        "name" => "D",
        "tiles" => [
          %{
            "id" => "inline",
            "type" => "query",
            "query" => %{"kind" => "sql", "query" => "SELECT count() AS n FROM events"}
          },
          %{"id" => "saved", "type" => "insight", "insight_id" => ins},
          %{"id" => "note", "type" => "text", "text" => "hi"}
        ]
      })

    assert {:ok, %{hidden_tiles: 0}} = run(c, :owner, "dashboards.get", %{"id" => d.id})

    # an analyst reads SQL but not unmasked PII
    assert {:ok, %{hidden_tiles: 2} = seen} = run(c, :analyst, "dashboards.get", %{"id" => d.id})
    assert ids(seen) == ["note"]
  end

  test "private dashboards are their owner's alone", c do
    {:ok, %{id: id, private: true}} =
      run(c, :dev, "dashboards.create", %{"name" => "Mine", "private" => true})

    {:ok, %{id: shared}} = run(c, :padmin, "dashboards.create", %{"name" => "Team"})

    names = fn who ->
      {:ok, %{dashboards: ds, total: total}} = run(c, who, "dashboards.list", %{})
      {Enum.map(ds, & &1.name) |> Enum.sort(), total}
    end

    assert names.(:dev) == {["Mine", "Team"], 2}
    assert names.(:padmin) == {["Team"], 1}

    for {op, extra} <- [
          {"dashboards.get", %{}},
          {"dashboards.update", %{"name" => "X"}},
          {"dashboards.delete", %{}},
          {"dashboards.add_tile", %{"tile" => %{"type" => "text", "text" => "x"}}},
          {"dashboards.variables_update", %{"variables" => %{"range" => "7d"}}}
        ] do
      assert {:error, %Error{code: :not_found}} =
               run(c, :padmin, op, Map.put(extra, "id", id)),
             op
    end

    assert {:error, %Error{code: :not_found}} =
             run(c, :padmin, "dashboards.view_save", %{
               "view_key" => "overview",
               "scope" => "personal",
               "from_dashboard_id" => id
             })

    # a shared dashboard turns private only by its creator or with insights:admin
    assert {:error, %Error{code: :forbidden}} =
             run(c, :dev, "dashboards.update", %{"id" => shared, "private" => true})

    assert {:ok, %{private: true}} =
             run(c, :padmin, "dashboards.update", %{"id" => shared, "private" => true})

    assert {:ok, %{private: false}} =
             run(c, :dev, "dashboards.update", %{"id" => id, "private" => false})

    assert names.(:padmin) == {["Mine", "Team"], 2}
    assert names.(:dev) == {["Mine"], 1}

    # a caller without a member cannot own one
    sys = %Actor{kind: :system, id: "sys", request_id: "r"}

    assert {:error, %Error{code: :invalid_input}} =
             Ops.run("dashboards.create", sys, %{
               "project_id" => c.p.id,
               "name" => "K",
               "private" => true
             })
  end

  test "pins for everyone need insights:admin; private dashboards are not pinned", c do
    {:ok, %{id: a}} = run(c, :dev, "dashboards.create", %{"name" => "A"})
    {:ok, %{id: b}} = run(c, :dev, "dashboards.create", %{"name" => "B"})
    pin = &%{"id" => &1, "sidebar" => %{"pinned" => true, "position" => &2}}

    assert {:error, %Error{code: :forbidden}} = run(c, :dev, "dashboards.update", pin.(a, 2))

    assert {:ok, %{sidebar: %{"pinned" => true}}} =
             run(c, :padmin, "dashboards.update", pin.(a, 2))

    assert {:ok, _} = run(c, :padmin, "dashboards.update", pin.(b, 1))

    # editing other fields keeps the pin and needs no admin
    assert {:ok, %{sidebar: %{"position" => 2}}} =
             run(c, :dev, "dashboards.update", %{"id" => a, "name" => "A2"})

    assert {:ok, %{dashboards: [%{id: ^b}, %{id: ^a}], next: nil}} =
             run(c, :viewer, "dashboards.list", %{"pinned" => true})

    assert {:error, %Error{code: :invalid_input}} =
             run(c, :padmin, "dashboards.update", %{"id" => a, "private" => true})

    assert {:error, %Error{code: :invalid_input}} =
             run(c, :padmin, "dashboards.update", %{"id" => a, "sidebar" => %{"pinned" => "yes"}})

    assert {:ok, %{sidebar: nil}} =
             run(c, :padmin, "dashboards.update", %{"id" => b, "sidebar" => nil})

    # unpinning with pinned: false stores nil too, so pinned/1 never scans unpinned rows
    assert {:ok, %{sidebar: nil}} =
             run(c, :padmin, "dashboards.update", %{"id" => a, "sidebar" => %{"pinned" => false}})

    assert {:ok, %{sidebar: %{"pinned" => true}}} =
             run(c, :padmin, "dashboards.update", pin.(a, 2))

    assert {:ok, %{dashboards: [%{id: ^a}]}} =
             run(c, :viewer, "dashboards.list", %{"pinned" => true})
  end
end
