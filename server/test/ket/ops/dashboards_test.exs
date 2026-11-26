defmodule Ket.Ops.DashboardsTest do
  use Ket.RepoCase, async: true

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Tenancy.{Member, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    mem = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}

    {:ok, ins} =
      Ops.run("insights.create", actor, %{
        "project_id" => p.id,
        "name" => "Orders",
        "query" => %{"kind" => "sql", "query" => "SELECT count() AS orders FROM events"}
      })

    %{p: p, actor: actor, ins: ins.id}
  end

  defp run(c, op, params), do: Ops.run(op, c.actor, Map.put(params, "project_id", c.p.id))

  test "create with tiles, get, list, update, delete", c do
    assert {:ok, %{id: "dsh_" <> _ = id, tiles: [t1, t2], variables: %{"range" => "7d"}}} =
             run(c, "dashboards.create", %{
               "name" => "Growth",
               "tiles" => [
                 %{"type" => "insight", "insight_id" => c.ins},
                 %{"type" => "text", "text" => "## Notes", "w" => 12}
               ],
               "variables" => %{"range" => "7d"}
             })

    assert %{"type" => "insight", "w" => 6, "h" => 3, "id" => "t" <> _} = t1
    assert %{"type" => "text", "w" => 12, "h" => 2} = t2
    assert {:ok, %{name: "Growth"}} = run(c, "dashboards.get", %{"id" => id})
    assert {:ok, %{dashboards: [%{id: ^id}], next: nil}} = run(c, "dashboards.list", %{})

    assert {:ok, %{name: "Growth 2", tiles: [_, _]}} =
             run(c, "dashboards.update", %{"id" => id, "name" => "Growth 2"})

    assert {:ok, _} = run(c, "dashboards.delete", %{"id" => id})
    assert {:error, %Error{code: :not_found}} = run(c, "dashboards.get", %{"id" => id})
    assert {:ok, %{dashboards: []}} = run(c, "dashboards.list", %{})
  end

  test "add, remove and reorder tiles; variables", c do
    {:ok, %{id: id}} = run(c, "dashboards.create", %{"name" => "D"})

    assert {:ok, %{tiles: [%{"id" => a, "type" => "stat", "w" => 3, "h" => 1}]}} =
             run(c, "dashboards.add_tile", %{
               "id" => id,
               "tile" => %{"type" => "stat", "insight_id" => c.ins}
             })

    assert {:ok, %{tiles: [%{"id" => "notes"}, %{"id" => ^a}]}} =
             run(c, "dashboards.add_tile", %{
               "id" => id,
               "index" => 0,
               "tile" => %{"id" => "notes", "type" => "text", "text" => "hi"}
             })

    assert {:ok, %{tiles: [%{"id" => ^a, "w" => 4}, %{"id" => "notes", "w" => 6}]}} =
             run(c, "dashboards.layout_update", %{
               "id" => id,
               "layout" => [%{"id" => a, "w" => 4}, %{"id" => "notes"}]
             })

    assert {:error, %Error{code: :invalid_input}} =
             run(c, "dashboards.layout_update", %{"id" => id, "layout" => [%{"id" => a}]})

    assert {:ok, %{tiles: [%{"id" => "notes"}]}} =
             run(c, "dashboards.remove_tile", %{"id" => id, "tile_id" => a})

    assert {:error, %Error{code: :not_found}} =
             run(c, "dashboards.remove_tile", %{"id" => id, "tile_id" => a})

    assert {:ok, %{variables: %{"interval" => "week", "params" => %{"plan" => "pro"}}}} =
             run(c, "dashboards.variables_update", %{
               "id" => id,
               "variables" => %{"interval" => "week", "params" => %{"plan" => "pro"}}
             })

    assert {:error, %Error{code: :invalid_input}} =
             run(c, "dashboards.variables_update", %{
               "id" => id,
               "variables" => %{"interval" => "fortnight"}
             })
  end

  test "tiles are checked", c do
    {:ok, %{id: id}} = run(c, "dashboards.create", %{"name" => "D"})
    add = &run(c, "dashboards.add_tile", %{"id" => id, "tile" => &1})

    for tile <- [
          %{"type" => "insight", "insight_id" => "ins_01h455vb4pex5vsknk084sn02q"},
          %{"type" => "insight"},
          %{"type" => "text"},
          %{"type" => "chart", "insight_id" => c.ins},
          %{"type" => "insight", "insight_id" => c.ins, "w" => 13},
          %{"type" => "insight", "insight_id" => c.ins, "script" => "x"}
        ] do
      assert {:error, %Error{code: :invalid_input}} = add.(tile), inspect(tile)
    end

    assert {:ok, _} = add.(%{"id" => "x", "type" => "view", "insight_id" => c.ins})

    assert {:error, %Error{code: :invalid_input}} =
             add.(%{"id" => "x", "type" => "text", "text" => "dup"})
  end

  test "a tile whose insight was deleted does not block other edits", c do
    {:ok, %{id: id}} =
      run(c, "dashboards.create", %{
        "name" => "D",
        "tiles" => [
          %{"id" => "a", "insight_id" => c.ins},
          %{"id" => "b", "text" => "x", "type" => "text"}
        ]
      })

    {:ok, _} = run(c, "insights.delete", %{"id" => c.ins})

    assert {:ok, %{tiles: [%{"id" => "b"}, %{"id" => "a"}]}} =
             run(c, "dashboards.layout_update", %{
               "id" => id,
               "layout" => [%{"id" => "b"}, %{"id" => "a"}]
             })
  end
end
