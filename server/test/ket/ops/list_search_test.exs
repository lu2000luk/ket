defmodule Ket.Ops.ListSearchTest do
  # Server-side search and counts of the list Ops (owner item 3f): `q` narrows before paging, `total` counts every
  # match, pages keep their cursor; shipped catalog rows carry no plan markers.
  use Ket.RepoCase, async: true

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.AI.{Catalog, Presets}
  alias Ket.Repo.Page
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    mem = Repo.insert!(%Member{email: "owner@b.c", name: "Olga"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "owner"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    %{org: org, p: p, actor: actor}
  end

  defp run(c, op, params), do: Ops.run(op, c.actor, Map.put(params, "project_id", c.p.id))

  defp dashboard(c, name, description \\ nil) do
    params = if description, do: %{"description" => description}, else: %{}
    {:ok, d} = run(c, "dashboards.create", Map.put(params, "name", name))
    d.id
  end

  test "matches?/2 ignores case and blanks, and skips nils" do
    assert Page.matches?(nil, ["a"])
    assert Page.matches?("  ", [nil])
    assert Page.matches?("GROW", [nil, "Growth"])
    refute Page.matches?("x", [nil, "Growth"])
  end

  test "total/2 is null for an actor whose grants narrow the rows after paging" do
    assert Ket.Ops.Page.total(%Actor{kind: :member, grants: :all}, 7) == 7
    assert Ket.Ops.Page.total(%Actor{kind: :key, grants: %{"dashboards" => ["a"]}}, 7) == nil
  end

  test "dashboards.list: q searches name and description before paging; total counts the matches",
       c do
    for i <- 1..3, do: dashboard(c, "Growth #{i}")
    dashboard(c, "Revenue", "growth by plan")
    dashboard(c, "Ops")

    assert {:ok, %{dashboards: page1, next: next, total: 4}} =
             run(c, "dashboards.list", %{"q" => "GROWTH", "limit" => 3})

    assert length(page1) == 3

    assert {:ok, %{dashboards: [last], next: nil, total: 4}} =
             run(c, "dashboards.list", %{"q" => "growth", "limit" => 3, "after" => next})

    refute last.id in Enum.map(page1, & &1.id)
    assert {:ok, %{total: 5}} = run(c, "dashboards.list", %{})
    assert {:ok, %{dashboards: [], total: 0}} = run(c, "dashboards.list", %{"q" => "nothing"})
  end

  test "LIKE wildcards in q match themselves", c do
    dashboard(c, "100% done")
    dashboard(c, "1000 done")
    dashboard(c, "a_b")
    dashboard(c, "axb")

    assert {:ok, %{dashboards: [%{name: "100% done"}], total: 1}} =
             run(c, "dashboards.list", %{"q" => "0%"})

    assert {:ok, %{dashboards: [%{name: "a_b"}], total: 1}} =
             run(c, "dashboards.list", %{"q" => "a_b"})
  end

  test "insights.list: every match without limit, keyset pages with it", c do
    for n <- ~w(Orders Revenue Signups Churn) do
      {:ok, _} =
        run(c, "insights.create", %{
          "name" => n,
          "query" => %{"kind" => "sql", "query" => "SELECT 1"}
        })
    end

    assert {:ok, %{insights: all, next: nil, total: 4}} = run(c, "insights.list", %{})
    assert length(all) == 4

    assert {:ok, %{insights: [a, b], next: next, total: 4}} =
             run(c, "insights.list", %{"limit" => 2})

    assert {:ok, %{insights: [d, e], next: nil}} =
             run(c, "insights.list", %{"limit" => 2, "after" => next})

    assert Enum.map([a, b, d, e], & &1.id) == Enum.map(all, & &1.id)

    assert {:ok, %{insights: [%{name: "Revenue"}], total: 1}} =
             run(c, "insights.list", %{"q" => "venu"})
  end

  test "members.list: q searches name and email, role narrows; total counts", c do
    for {email, role} <- [{"ada@x.io", "admin"}, {"bob@y.io", "member"}, {"cy@x.io", "member"}] do
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: role})
    end

    org = %{"org_id" => c.org.id}

    assert {:ok, %{members: [%{email: "ada@x.io"}, %{email: "cy@x.io"}], total: 2}} =
             Ops.run("members.list", c.actor, Map.put(org, "q", "X.IO"))

    assert {:ok, %{members: [%{email: "cy@x.io"}], total: 1}} =
             Ops.run(
               "members.list",
               c.actor,
               Map.merge(org, %{"q" => "x.io", "role" => "member"})
             )

    assert {:ok, %{members: [%{name: "Olga"}]}} =
             Ops.run("members.list", c.actor, Map.put(org, "q", "olg"))

    assert {:ok, %{total: 4}} = Ops.run("members.list", c.actor, org)
  end

  test "ai_aliases.list: q and kind narrow the reserved and stored aliases; total counts", c do
    assert {:ok, %{aliases: all, total: total}} = run(c, "ai_aliases.list", %{})
    assert total == length(all) and total >= 2

    assert {:ok, %{aliases: [%{slug: "ket.decider"}], total: 1}} =
             run(c, "ai_aliases.list", %{"q" => "DECIDER"})

    assert {:ok, %{aliases: [], total: 0}} =
             run(c, "ai_aliases.list", %{"q" => "decider", "kind" => "embedding"})
  end

  test "shipped catalog names and preset notes carry no plan markers" do
    for {_src, models} <- Catalog.base(), {_m, e} <- models do
      refute String.contains?(e.data["name"] || "", "["), e.data["name"]
      refute Map.has_key?(e.data, "verify")
    end

    for p <- Presets.all() do
      refute String.contains?(p["note"] || "", "[verify"), p["id"]
      refute Map.has_key?(p, "verify")
    end
  end
end
